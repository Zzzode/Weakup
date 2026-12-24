import Combine
import Foundation

// MARK: - Command Execution

/// The result of running a command-line tool.
public struct ShellCommandResult: Equatable, Sendable {
    /// The process termination status.
    public let exitCode: Int32
    /// Everything written to standard output.
    public let stdout: String
    /// Everything written to standard error.
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    /// Standard error when present, otherwise standard output.
    public var errorOrOutput: String {
        let error = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? output : error
    }
}

/// An error raised when a command could not be launched.
public enum ShellCommandExecutionError: Error, Equatable, Sendable, LocalizedError {
    case failedToLaunch(String)

    public var errorDescription: String? {
        switch self {
        case let .failedToLaunch(message):
            return message
        }
    }
}

/// Abstracts running command-line tools so authorization logic can be tested.
///
/// Implementations must be safe to call from a background task because the
/// sleep manager never blocks the main actor while a command runs.
public protocol ShellCommandExecuting: Sendable {
    /// Runs an executable directly (never through a shell).
    func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult

    /// Runs a shell script as an administrator using the system authorization dialog.
    func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult
}

/// Runs commands with `Process`, capturing stdout and stderr in temporary files.
///
/// Using files instead of pipes avoids a deadlock when a command writes more
/// than the pipe buffer before exiting.
public struct ProcessShellCommandExecutor: ShellCommandExecuting {
    public init() {}

    public func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        try Self.execute(executablePath: executablePath, arguments: arguments)
    }

    /// Runs a shell script as root via `osascript`'s native authorization dialog.
    ///
    /// The script is passed base64-encoded so no user-controlled text is
    /// interpolated into the shell command. `osascript` handles the password
    /// prompt itself; Weakup never reads or stores the password.
    public func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult {
        let encodedScript = Data(shellScript.utf8).base64EncodedString()
        let command = "/bin/bash -c 'echo \(encodedScript) | /usr/bin/base64 -D | /bin/bash'"
        let appleScript = "do shell script \(Self.appleScriptLiteral(command)) "
            + "with prompt \(Self.appleScriptLiteral(prompt)) with administrator privileges"
        return try Self.execute(executablePath: "/usr/bin/osascript", arguments: ["-e", appleScript])
    }

    /// Returns an AppleScript string literal for arbitrary text.
    static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return "\"\(escaped)\""
    }

    private static func execute(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("weakup-command-\(UUID().uuidString)", isDirectory: true)
        let stdoutURL = directory.appendingPathComponent("stdout")
        let stderrURL = directory.appendingPathComponent("stderr")

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: stdoutURL)
            try Data().write(to: stderrURL)
        } catch {
            throw ShellCommandExecutionError.failedToLaunch(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
            let stderrHandle = try FileHandle(forWritingTo: stderrURL)
            defer {
                try? stdoutHandle.close()
                try? stderrHandle.close()
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdoutHandle
            process.standardError = stderrHandle

            do {
                try process.run()
            } catch {
                throw ShellCommandExecutionError.failedToLaunch(error.localizedDescription)
            }
            process.waitUntilExit()

            let stdoutData = (try? Data(contentsOf: stdoutURL)) ?? Data()
            let stderrData = (try? Data(contentsOf: stderrURL)) ?? Data()
            return ShellCommandResult(
                exitCode: process.terminationStatus,
                stdout: String(decoding: stdoutData, as: UTF8.self),
                stderr: String(decoding: stderrData, as: UTF8.self)
            )
        } catch let error as ShellCommandExecutionError {
            throw error
        } catch {
            throw ShellCommandExecutionError.failedToLaunch(error.localizedDescription)
        }
    }
}

// MARK: - Closed-Lid Sleep Manager

/// Errors surfaced by the closed-lid sleep manager.
public enum ClosedLidSleepError: Error, Equatable, Sendable {
    /// The user dismissed the native authorization dialog.
    case authorizationCancelled
    /// Installing or removing the authorization failed.
    case authorizationFailed(String)
    /// No administrator authorization has been granted yet.
    case notAuthorized
    /// `pmset` could not be run or returned a non-zero status.
    case commandFailed(String)
    /// `pmset` ran but the requested state could not be read back.
    case verificationFailed(String)
    /// The system sleep setting could not be restored.
    case restoreFailed(String)
}

/// Manages the "keep awake with the lid closed" setting.
///
/// macOS ignores ordinary idle-sleep assertions when a laptop's lid closes.
/// This feature uses the undocumented, system-wide `pmset -a disablesleep`
/// flag, which requires root.
///
/// To avoid prompting for a password on every toggle, this manager installs a
/// tightly scoped sudoers rule with a single native administrator dialog:
///
/// ```
/// #501 ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
/// ```
///
/// The rule is written to `/etc/sudoers.d/weakup-disablesleep-<uid>` owned by
/// `root:wheel` with mode `0440`, and is validated with `visudo` before
/// installation. Effective permission is verified afterwards. Weakup invokes
/// `sudo` with a literal argument array, so no shell is involved and no other
/// `pmset` arguments can match the rule.
///
/// The setting only affects the machine while sleep prevention is active. The
/// manager journals its own attempts to change the flag and does not claim a
/// flag already set when applying. A pending journal is recovered on startup.
/// Other tools can write the same system flag; it carries no owner identity.
@MainActor
public final class ClosedLidSleepManager: ObservableObject {
    /// The shared manager used by the app.
    public static let shared = ClosedLidSleepManager()

    // MARK: Published State

    /// Whether the user enabled "keep awake with the lid closed".
    @Published public private(set) var isEnabled: Bool
    /// Whether the managed rule is present and both sudo listings passed preflight.
    @Published public private(set) var isAuthorized = false
    /// Whether a managed per-user rule is present, even if sudo cannot use it.
    @Published public private(set) var hasManagedAuthorization = false
    /// Whether normal sleep still needs to be confirmed or restored.
    @Published public private(set) var hasPendingRestore = false
    /// Whether a manual recovery or removal operation is queued or running.
    @Published public private(set) var isRemovingAuthorization = false
    /// Whether the native administrator dialog is currently showing.
    @Published public private(set) var isAuthorizing = false
    /// Whether the manager is applying an enable transaction.
    @Published public private(set) var isApplying = false
    /// Whether the system-wide sleep flag is currently in the requested state.
    @Published public private(set) var isApplied = false
    /// Whether ordinary sleep prevention is currently active.
    @Published public private(set) var isSleepPreventionActive = false
    /// The most recent error, if any.
    @Published public private(set) var lastError: ClosedLidSleepError?

    // MARK: Private State

    private let executor: ShellCommandExecuting
    private let defaults: UserDefaults
    private let recoveryJournal: URL?
    private let managedAuthorizationExists: () -> Bool
    private var needsStartupRecovery: Bool
    private var operationTail: Task<Void, Never>?
    private var operationCount = 0
    private var synchronizationTask: Task<Void, Never>?
    private var needsSynchronization = false
    private var authorizationTask: Task<Bool, Never>?
    private var isTerminating = false
    private var isShowingAdministratorPrompt = false

    private static let sudoPath = "/usr/bin/sudo"
    private static let pmsetPath = "/usr/bin/pmset"
    private static var sudoersPath: String { "/etc/sudoers.d/weakup-disablesleep-\(getuid())" }

    /// Creates a manager.
    ///
    /// - Parameters:
    ///   - executor: Command runner. Tests can pass a fake implementation.
    ///   - defaults: The defaults store used for the preference and crash marker.
    public convenience init(executor: ShellCommandExecuting = ProcessShellCommandExecutor(), defaults: UserDefaults? = nil) {
        let recoveryJournal = defaults == nil
            ? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
                "Library/Application Support/Weakup/closed-lid-recovery", isDirectory: false
            )
            : nil
        self.init(executor: executor, defaults: defaults ?? UserDefaultsStore.shared, recoveryJournal: recoveryJournal) {
            FileManager.default.fileExists(atPath: Self.sudoersPath)
        }
    }

    init(
        executor: ShellCommandExecuting,
        defaults: UserDefaults,
        recoveryJournal: URL? = nil,
        managedAuthorizationExists: @escaping () -> Bool
    ) {
        self.executor = executor
        self.defaults = defaults
        self.recoveryJournal = recoveryJournal
        self.managedAuthorizationExists = managedAuthorizationExists
        self.isEnabled = defaults.bool(forKey: UserDefaultsKeys.closedLidSleepEnabled)
        let pending = defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
            || (recoveryJournal.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        self.needsStartupRecovery = pending
        self.hasPendingRestore = pending
    }

    // MARK: Public API

    /// Checks authorization and restores a stale sleep flag from a previous run.
    ///
    /// Call this once at app launch. The work is asynchronous and never blocks.
    public func bootstrap() {
        enqueue { manager in
            await manager.checkAuthorization()
            manager.requestSynchronization()
        }
    }

    /// Re-checks whether the scoped sudoers rule is installed.
    public func refreshAuthorization() async {
        await enqueue { manager in
            await manager.checkAuthorization()
            manager.requestSynchronization()
        }.value
    }

    private func checkAuthorization() async {
        hasManagedAuthorization = managedAuthorizationExists()
        guard hasManagedAuthorization else {
            isAuthorized = false
            return
        }
        // Listing is a preflight, not proof of NOPASSWD. Actual writes also
        // ignore credential caches and handle authorization failure explicitly.
        for value in ["0", "1"] {
            let result = try? await run(Self.sudoPath, arguments: [
                "-n", "-k", "-l", "-u", "root", Self.pmsetPath, "-a", "disablesleep", value
            ])
            guard result?.exitCode == 0 else {
                isAuthorized = false
                return
            }
        }
        isAuthorized = true
    }

    /// Enables or disables the setting.
    ///
    /// Enabling when no authorization exists presents the native administrator
    /// dialog. If the user cancels, the setting is returned to `false`.
    public func setEnabled(_ enabled: Bool) {
        guard !isTerminating, !isRemovingAuthorization, enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: UserDefaultsKeys.closedLidSleepEnabled)
        lastError = nil

        if enabled {
            if isAuthorized {
                requestSynchronization()
            } else {
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    let granted = await self.authorize()
                    guard self.isEnabled else { return }
                    if granted {
                        self.requestSynchronization()
                    } else {
                        self.isEnabled = false
                        self.defaults.set(false, forKey: UserDefaultsKeys.closedLidSleepEnabled)
                    }
                }
            }
        } else {
            requestSynchronization()
        }
    }

    /// Tells the manager whether ordinary sleep prevention is active.
    ///
    /// When it becomes active and the setting is enabled, the sleep flag is
    /// raised. When it stops, only a flag set by Weakup itself is lowered.
    public func setSleepPreventionActive(_ active: Bool) {
        guard active != isSleepPreventionActive else { return }
        isSleepPreventionActive = active
        requestSynchronization()
    }

    /// Installs the scoped sudoers rule, showing the native authorization dialog.
    ///
    /// - Returns: `true` when the rule is present and authorization preflight passes.
    @discardableResult
    public func authorize() async -> Bool {
        guard !isTerminating, !isRemovingAuthorization else { return false }
        if isAuthorized { return true }
        if let authorizationTask {
            return await authorizationTask.value
        }

        isAuthorizing = true
        let task = enqueue { manager -> Bool in
            defer {
                manager.isAuthorizing = false
                manager.authorizationTask = nil
            }
            guard !manager.isTerminating, !manager.isRemovingAuthorization else { return false }
            return await manager.installAuthorization()
        }
        authorizationTask = task
        return await task.value
    }

    private func installAuthorization() async -> Bool {
        await checkAuthorization()
        if isAuthorized { return true }
        guard !isTerminating, !isRemovingAuthorization else { return false }
        do {
            let result = try await runAsAdministrator(
                installAuthorizationScript(),
                prompt: L10n.shared.closedLidAuthorizationPrompt
            )
            guard result.exitCode == 0 else {
                lastError = Self.looksLikeUserCancellation(result)
                    ? .authorizationCancelled
                    : .authorizationFailed(Self.detail(from: result))
                await checkAuthorization()
                return false
            }
        } catch {
            lastError = .authorizationFailed(error.localizedDescription)
            await checkAuthorization()
            return false
        }

        await checkAuthorization()
        if isAuthorized {
            lastError = nil
            requestSynchronization()
            return true
        }
        lastError = .authorizationFailed("The administrator rule was installed but could not be verified.")
        return false
    }

    /// Turns the setting off, restores sleep if needed, then removes the sudoers rule.
    public func removeAuthorization() async {
        guard !isTerminating, !isRemovingAuthorization, hasManagedAuthorization else { return }
        isRemovingAuthorization = true
        disablePreference()
        await enqueue { manager in
            defer { manager.isRemovingAuthorization = false }
            guard !manager.isTerminating else { return }
            await manager.revokeAuthorization()
        }.value
    }

    private func revokeAuthorization() async {
        // Never remove the grant while the system flag may still be raised by us.
        guard await restoreOwnedSleepFlag() else { return }
        guard !isTerminating else { return }

        isAuthorizing = true
        defer { isAuthorizing = false }

        do {
            let result = try await runAsAdministrator(
                removeAuthorizationScript(),
                prompt: L10n.shared.closedLidRemoveAuthorizationPrompt
            )
            guard result.exitCode == 0 else {
                lastError = Self.looksLikeUserCancellation(result)
                    ? .authorizationCancelled
                    : .authorizationFailed(Self.detail(from: result))
                return
            }
        } catch {
            lastError = .authorizationFailed(error.localizedDescription)
            return
        }

        await checkAuthorization()
        if hasManagedAuthorization {
            lastError = .authorizationFailed("The administrator rule could not be removed.")
        } else {
            lastError = nil
        }
    }

    /// Turns the preference off and retries recovery, asking for one-time
    /// permission to restore normal sleep if the non-interactive write fails.
    public func retryRestore() async {
        guard !isTerminating, !isAuthorizing, !isRemovingAuthorization, hasPendingRestore else { return }
        isRemovingAuthorization = true
        disablePreference()
        await enqueue { manager in
            defer { manager.isRemovingAuthorization = false }
            guard !manager.isTerminating else { return }
            if await manager.restoreOwnedSleepFlag() { return }
            guard !manager.isTerminating else { return }
            manager.isAuthorizing = true
            defer { manager.isAuthorizing = false }
            _ = await manager.restoreOwnedSleepFlag(interactive: true)
        }.value
    }

    private func disablePreference() {
        isEnabled = false
        defaults.set(false, forKey: UserDefaultsKeys.closedLidSleepEnabled)
    }

    /// Whether quitting needs an asynchronous cleanup before the process exits.
    public var requiresRestoreOnTermination: Bool {
        hasPendingRestore || synchronizationTask != nil
    }

    /// Attempts to restore the normal sleep setting before the app terminates.
    ///
    /// Blocks further applies, waits for any in-flight synchronization, and
    /// then attempts to lower the flag if Weakup owns it. A failure leaves the
    /// crash marker in place so the next launch can try again.
    public func restoreForTermination() async {
        isTerminating = true
        isSleepPreventionActive = false
        needsSynchronization = false

        // A displayed system dialog can wait indefinitely. No pmset enable
        // command runs concurrently with it; the journal remains if necessary.
        guard !isShowingAdministratorPrompt else { return }
        await enqueue { manager in
            _ = await manager.restoreOwnedSleepFlag()
        }.value
    }

    // MARK: Synchronization

    /// One queue owns all stateful commands: actor isolation alone cannot order
    /// work across suspension points (including each Process invocation).
    @discardableResult
    private func enqueue<T: Sendable>(
        _ operation: @escaping @MainActor (ClosedLidSleepManager) async -> T
    ) -> Task<T, Never> {
        let previous = operationTail
        operationCount += 1
        let task = Task { @MainActor in
            await previous?.value
            defer {
                self.operationCount -= 1
                if self.operationCount == 0 { self.operationTail = nil }
            }
            return await operation(self)
        }
        operationTail = Task { _ = await task.value }
        return task
    }

    private func requestSynchronization() {
        guard !isTerminating else { return }
        needsSynchronization = true
        guard synchronizationTask == nil else { return }

        synchronizationTask = enqueue { manager in
            defer { manager.synchronizationTask = nil }
            while manager.needsSynchronization {
                manager.needsSynchronization = false
                await manager.performSynchronization()
            }
        }
    }

    private func performSynchronization() async {
        guard !isTerminating, !isRemovingAuthorization else { return }
        if needsStartupRecovery {
            await recoverIfNeeded()
            guard !needsStartupRecovery else { return }
        }

        if isEnabled, isSleepPreventionActive {
            guard isAuthorized else {
                lastError = .notAuthorized
                return
            }
            await applyStrongSleepIfNeeded()
        } else {
            guard hasPendingRestore else {
                isApplied = false
                return
            }
            if !(await restoreOwnedSleepFlag()) { needsStartupRecovery = true }
        }
    }

    private func applyStrongSleepIfNeeded() async {
        guard wantsStrongSleep else { return }

        isApplying = true
        defer { isApplying = false }

        guard let currentlyDisabled = await readSleepDisabled() else {
            lastError = .commandFailed("pmset -g did not report a sleep setting.")
            isApplied = false
            return
        }

        guard wantsStrongSleep else { return }
        if currentlyDisabled {
            // The flag is already up (possibly set by another tool). Do not
            // claim ownership, so stopping never turns somebody else's flag off.
            isApplied = true
            lastError = nil
            return
        }

        // sudo -l can succeed under listpw policy even when actually running
        // a command requires a password. Confirm the recovery direction while
        // the observed value is already 0, before risking the enable write.
        do {
            let result = try await runSudoPmset(disabled: false)
            guard result.exitCode == 0 else {
                if Self.looksLikeAuthorizationFailure(result) {
                    isAuthorized = false
                    lastError = .notAuthorized
                } else {
                    lastError = .restoreFailed(Self.detail(from: result))
                }
                isApplied = false
                return
            }
        } catch {
            lastError = .restoreFailed(error.localizedDescription)
            isApplied = false
            return
        }
        guard wantsStrongSleep else { return }

        // Arm recovery before spawning sudo. There must never be a crash
        // window in which the host setting was changed but no intent exists.
        do {
            try recordPendingRestore()
        } catch {
            lastError = .commandFailed(error.localizedDescription)
            isApplied = false
            return
        }

        let failure: ClosedLidSleepError
        do {
            let result = try await runSudoPmset(disabled: true)
            if result.exitCode == 0 {
                if await readSleepDisabled() == true {
                    isApplied = true
                    lastError = nil
                    Logger.info("Closed-lid sleep prevention enabled", category: .power)
                    return
                }
                failure = .verificationFailed("SleepDisabled could not be confirmed after changing it.")
            } else if Self.looksLikeAuthorizationFailure(result) {
                isAuthorized = false
                failure = .notAuthorized
            } else {
                failure = .commandFailed(Self.detail(from: result))
            }
        } catch {
            failure = .commandFailed(error.localizedDescription)
        }
        // A nonzero exit or inconclusive read-back is not proof of no side
        // effect. Restore under the same transaction and keep a failed recovery
        // visible instead of adopting the remaining flag on a later start.
        isApplied = false
        if await restoreOwnedSleepFlag() {
            lastError = failure
        } else {
            needsStartupRecovery = true
        }
    }

    private var wantsStrongSleep: Bool {
        isEnabled && isSleepPreventionActive && !isTerminating && !isRemovingAuthorization
    }

    /// Lowers the flag if Weakup owns it. Returns whether the flag is now clear.
    @discardableResult
    private func restoreOwnedSleepFlag(interactive: Bool = false) async -> Bool {
        guard hasPendingRestore else {
            isApplied = false
            return true
        }

        // If sleep is already confirmed normal, no privileged write is needed.
        if await readSleepDisabled() == false {
            return finishRestore()
        }

        let result: ShellCommandResult
        do {
            if interactive {
                result = try await runAsAdministrator(
                    "set -e\n/usr/bin/pmset -a disablesleep 0",
                    prompt: L10n.shared.closedLidRetryRestore
                )
            } else {
                result = try await runSudoPmset(disabled: false)
            }
        } catch {
            lastError = .restoreFailed(error.localizedDescription)
            return false
        }

        guard result.exitCode == 0 else {
            let wasAuthorized = isAuthorized
            if Self.looksLikeAuthorizationFailure(result) {
                isAuthorized = false
                hasManagedAuthorization = managedAuthorizationExists()
            }
            lastError = .restoreFailed(Self.detail(from: result))
            if wasAuthorized {
                Logger.warning("Failed to restore SleepDisabled", category: .power)
            }
            return false
        }
        guard await readSleepDisabled() == false else {
            lastError = .restoreFailed("SleepDisabled is still set after restoring normal sleep.")
            return false
        }

        return finishRestore()
    }

    private func recoverIfNeeded() async {
        let restored = await restoreOwnedSleepFlag()
        if !restored {
            Logger.warning("Could not restore SleepDisabled left over from a previous run", category: .power)
        }
    }

    private func recordPendingRestore() throws {
        if let recoveryJournal {
            try FileManager.default.createDirectory(
                at: recoveryJournal.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data("Weakup closed-lid restore pending\n".utf8).write(to: recoveryJournal, options: .atomic)
        } else {
            // Injected stores keep tests and embeddings isolated.
            defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        }
        hasPendingRestore = true
    }

    private func finishRestore() -> Bool {
        do {
            if let recoveryJournal, FileManager.default.fileExists(atPath: recoveryJournal.path) {
                try FileManager.default.removeItem(at: recoveryJournal)
            }
        } catch {
            lastError = .restoreFailed(error.localizedDescription)
            return false
        }
        defaults.set(false, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        hasPendingRestore = false
        needsStartupRecovery = false
        isApplied = false
        lastError = nil
        Logger.info("Closed-lid sleep prevention restored normal sleep", category: .power)
        return true
    }

    // MARK: Commands

    private func run(_ executable: String, arguments: [String]) async throws -> ShellCommandResult {
        let executor = self.executor
        return try await Task.detached(priority: .userInitiated) {
            try executor.run(executablePath: executable, arguments: arguments)
        }.value
    }

    private func runAsAdministrator(_ script: String, prompt: String) async throws -> ShellCommandResult {
        isShowingAdministratorPrompt = true
        defer { isShowingAdministratorPrompt = false }
        let executor = self.executor
        return try await Task.detached(priority: .userInitiated) {
            try executor.runAsAdministrator(shellScript: script, prompt: prompt)
        }.value
    }

    private func runSudoPmset(disabled: Bool) async throws -> ShellCommandResult {
        try await run(Self.sudoPath, arguments: [
            "-n", "-k", "-u", "root", Self.pmsetPath, "-a", "disablesleep", disabled ? "1" : "0"
        ])
    }

    private func readSleepDisabled() async -> Bool? {
        guard let result = try? await run(Self.pmsetPath, arguments: ["-g"]), result.exitCode == 0 else {
            return nil
        }
        return Self.parseSleepDisabled(result.stdout)
    }

    nonisolated static func parseSleepDisabled(_ output: String) -> Bool? {
        var value: Bool?
        for rawLine in output.split(separator: "\n") {
            let fields = rawLine.split(whereSeparator: \.isWhitespace)
            guard fields.first == "SleepDisabled" else { continue }
            guard value == nil, fields.count == 2 else { return nil }
            switch fields[1] {
            case "1": value = true
            case "0": value = false
            default: return nil
            }
        }
        if let value { return value }
        // pmset omits SleepDisabled on a fresh system; accept only recognizable
        // output with the live settings header and a numeric sleep timer.
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = lines.firstIndex(of: "Currently in use:") else { return nil }
        let hasLiveSettings = lines.dropFirst(header + 1).contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count >= 2 && fields[0] == "sleep" && Int(fields[1]) != nil
        }
        return hasLiveSettings ? false : nil
    }

    // MARK: Scripts

    /// The exact sudoers rule installed by Weakup. Exposed internally for tests.
    nonisolated static func sudoersRule(userID: uid_t) -> String {
        """
        # Managed by Weakup. Permits only the two exact pmset commands below.
        #\(userID) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1

        """
    }

    private func installAuthorizationScript() -> String {
        let encodedRule = Data(Self.sudoersRule(userID: getuid()).utf8).base64EncodedString()
        return """
        set -e
        umask 077
        DEST='\(Self.sudoersPath)'
        RULE_FILE="$(/usr/bin/mktemp /etc/sudoers.d/.weakup-sudoers.XXXXXX)"
        trap '/bin/rm -f "$RULE_FILE"' EXIT
        /usr/bin/printf '%s' '\(encodedRule)' | /usr/bin/base64 -D > "$RULE_FILE"
        /usr/sbin/visudo -c -f "$RULE_FILE" >/dev/null
        /usr/sbin/visudo -c >/dev/null
        /usr/sbin/chown root:wheel "$RULE_FILE"
        /bin/chmod 0440 "$RULE_FILE"
        if [ -L "$DEST" ]; then exit 1; fi
        if [ -e "$DEST" ]; then
            [ -f "$DEST" ] && /usr/bin/cmp -s "$RULE_FILE" "$DEST" || exit 1
        else
            /bin/ln -h "$RULE_FILE" "$DEST"
            if ! /usr/sbin/visudo -c >/dev/null; then
                /bin/rm -f "$DEST"
                exit 1
            fi
        fi
        """
    }

    private func removeAuthorizationScript() -> String {
        let encodedRule = Data(Self.sudoersRule(userID: getuid()).utf8).base64EncodedString()
        return """
        set -e
        DEST='\(Self.sudoersPath)'
        if [ -L "$DEST" ]; then exit 1; fi
        if [ ! -e "$DEST" ]; then exit 0; fi
        [ -f "$DEST" ] || exit 1
        /usr/bin/printf '%s' '\(encodedRule)' | /usr/bin/base64 -D | /usr/bin/cmp -s - "$DEST"
        /bin/rm -f "$DEST"
        """
    }

    // MARK: Helpers

    private static func detail(from result: ShellCommandResult) -> String {
        let text = result.errorOrOutput
        let clipped = text.count > 240 ? String(text.prefix(240)) + "…" : text
        return clipped.isEmpty ? "exit code \(result.exitCode)" : clipped
    }

    private static func looksLikeUserCancellation(_ result: ShellCommandResult) -> Bool {
        let text = (result.stderr + "\n" + result.stdout).lowercased()
        return text.contains("(-128)") || text.contains("user canceled") || text.contains("user cancelled")
    }

    private static func looksLikeAuthorizationFailure(_ result: ShellCommandResult) -> Bool {
        let text = (result.stderr + "\n" + result.stdout).lowercased()
        return text.contains("a password is required")
            || text.contains("not allowed to execute")
            || text.contains("may not run sudo")
    }
}
