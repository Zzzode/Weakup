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
            message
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

    /// Runs an executable with optional standard input.
    func run(executablePath: String, arguments: [String], standardInput: String?) throws -> ShellCommandResult

    /// Runs a shell script as an administrator using the system authorization dialog.
    func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult
}

extension ShellCommandExecuting {
    public func run(executablePath: String, arguments: [String], standardInput: String?) throws -> ShellCommandResult {
        try run(executablePath: executablePath, arguments: arguments)
    }
}

/// Runs commands with `Process`, capturing stdout and stderr in temporary files.
///
/// Using files instead of pipes avoids a deadlock when a command writes more
/// than the pipe buffer before exiting.
public struct ProcessShellCommandExecutor: ShellCommandExecuting {
    /// Exit status reported when a command process could not be started.
    public static let failureExitCode: Int32 = 125

    public init() {}

    public func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        try Self.execute(executablePath: executablePath, arguments: arguments)
    }

    public func run(executablePath: String, arguments: [String], standardInput: String?) throws -> ShellCommandResult {
        try Self.execute(executablePath: executablePath, arguments: arguments, standardInput: standardInput)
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

    private static func execute(
        executablePath: String,
        arguments: [String],
        standardInput: String? = nil
    ) throws
        -> ShellCommandResult
    {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("weakup-command-\(UUID().uuidString)", isDirectory: true)
        let stdoutURL = directory.appendingPathComponent("stdout")
        let stderrURL = directory.appendingPathComponent("stderr")
        let stdinURL = directory.appendingPathComponent("stdin")

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: stdoutURL)
            try Data().write(to: stderrURL)
            if let standardInput {
                try Data(standardInput.utf8).write(to: stdinURL)
            }
        } catch {
            throw ShellCommandExecutionError.failedToLaunch(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
            let stderrHandle = try FileHandle(forWritingTo: stderrURL)
            let inputHandle = try standardInput.map { _ in try FileHandle(forReadingFrom: stdinURL) }
            defer {
                try? stdoutHandle.close()
                try? stderrHandle.close()
                try? inputHandle?.close()
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.standardInput = inputHandle ?? FileHandle.nullDevice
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
    case authorizationFailed(ClosedLidFailureDetail)
    /// No administrator authorization has been granted yet.
    case notAuthorized
    /// `pmset` could not be run or returned a non-zero status.
    case commandFailed(ClosedLidFailureDetail)
    /// `pmset` ran but the requested state could not be read back.
    case verificationFailed(ClosedLidFailureDetail)
    /// The system sleep setting could not be restored.
    case restoreFailed(ClosedLidFailureDetail)
}

/// A failure reason plus, where available, raw diagnostic output from a
/// command. Reasons authored by Weakup are localized in the view; output from
/// an external command stays as diagnostic text.
public enum ClosedLidFailureDetail: Equatable, Sendable {
    case missingSleepSetting
    case sleepSettingNotConfirmed
    case sleepSettingStillDisabled
    case ruleNotVerified
    case ruleNotRemoved
    case operationNoLongerPending
    case recoveryMarkerNotRemoved
    case lockUnavailable
    case helperRejectedRequest
    case commandOutput(String)
    case launchFailed(String)
    case exitStatus(Int32)
}

/// Manages the "keep awake with the lid closed" setting.
///
/// macOS ignores ordinary idle-sleep assertions when a laptop's lid closes.
/// This feature uses the undocumented, system-wide `pmset -a disablesleep`
/// flag, which requires root.
///
/// To avoid prompting for a password on every toggle, this manager installs a
/// fixed, root-owned shell helper and a tightly scoped sudoers rule with a
/// single native administrator dialog:
///
/// ```
/// #501 ALL=(root) NOPASSWD: <helper> begin 501, <helper> acquire 501,
///     <helper> release 501, <helper> register 501, <helper> probe 501
/// ```
///
/// The helper is `/Library/PrivilegedHelperTools/com.weakup.closed-lid-helper-<uid>`;
/// the rule is `/etc/sudoers.d/weakup-disablesleep-<uid>`, owned by
/// `root:wheel` with mode `0440` and validated with `visudo` before
/// installation. Weakup invokes `sudo` with a literal argument array, and the
/// helper validates its embedded UID, session token and operation before
/// running `pmset` under a shared lock. The rule never grants direct `pmset`
/// access. Effective permission is verified with a read-only helper probe.
///
/// The setting only affects the machine while sleep prevention is active. The
/// helper records Weakup ownership and per-UID sessions under root-owned state
/// and does not claim a flag already enabled by another tool. Pending sessions
/// are recovered on startup. Other tools can write the same system flag; the
/// helper only clears the flag when Weakup owns it and the last session ends.
@MainActor
public final class ClosedLidSleepManager: ObservableObject {
    /// The shared manager used by the app.
    public static let shared = ClosedLidSleepManager()

    // MARK: Published State

    /// Whether the user enabled "keep awake with the lid closed".
    @Published public private(set) var isEnabled: Bool
    /// Whether both sudo listings passed preflight.
    @Published public private(set) var isAuthorized = false
    /// Whether Weakup installed a rule or can currently use one. This does not
    /// rely on unprivileged access to `/etc/sudoers.d`.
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
    private let sessionToken: String
    private let liveTokenPath: String?
    private var activeSessionToken: String?
    private var needsStartupRecovery: Bool
    private var operationTail: Task<Void, Never>?
    private var operationCount = 0
    private var synchronizationTask: Task<Void, Never>?
    private var needsSynchronization = false
    private var authorizationTask: Task<Bool, Never>?
    private var isSessionTokenRegistered = false
    private var isTerminating = false
    private var isShowingAdministratorPrompt = false

    private static let sudoPath = "/usr/bin/sudo"
    private static let pmsetPath = "/usr/bin/pmset"
    nonisolated private static var sudoersPath: String { "/etc/sudoers.d/weakup-disablesleep-\(getuid())" }
    nonisolated private static let sudoersDirectory = "/etc/sudoers.d"

    /// Creates a manager.
    ///
    /// - Parameters:
    ///   - executor: Command runner. Tests can pass a fake implementation.
    ///   - defaults: The defaults store used for the preference and crash marker.
    public convenience init(
        executor: ShellCommandExecuting = ProcessShellCommandExecutor(),
        defaults: UserDefaults? = nil
    ) {
        let recoveryJournal = defaults == nil ? Optional(ClosedLidPrivilegedHelper.recoveryJournal(forUser: getuid())) :
            nil
        let liveTokenPath = defaults == nil
            ? Optional(ClosedLidPrivilegedHelper.instanceTokenPath(forUser: getuid())) : nil
        self.init(
            executor: executor,
            defaults: defaults ?? UserDefaultsStore.shared,
            recoveryJournal: recoveryJournal,
            liveTokenPath: liveTokenPath
        )
    }

    init(
        executor: ShellCommandExecuting,
        defaults: UserDefaults,
        recoveryJournal: URL? = nil,
        sessionToken: String = UUID().uuidString.lowercased(),
        liveTokenPath: String? = nil
    ) {
        self.executor = executor
        self.defaults = defaults
        self.recoveryJournal = recoveryJournal
        self.sessionToken = sessionToken
        self.liveTokenPath = liveTokenPath
        if let liveTokenPath {
            _ = Self.writeLiveToken(sessionToken, to: liveTokenPath)
        }
        self.isEnabled = defaults.bool(forKey: UserDefaultsKeys.closedLidSleepEnabled)
        let pending = defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
            || (recoveryJournal.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        let existingToken = recoveryJournal.flatMap { Self.readSessionToken(from: $0) }
        self.activeSessionToken = pending ? (existingToken ?? sessionToken) : nil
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
        // Listing is a preflight, not proof of NOPASSWD. Actual writes also
        // ignore credential caches and handle authorization failure explicitly.
        for operation in ClosedLidPrivilegedHelper.Operation.allCases {
            let result = try? await run(Self.sudoPath, arguments: [
                "-n", "-k", "-l", "-u", "root"
            ] + Self.helperArguments(for: operation))
            guard result?.exitCode == 0 else {
                isAuthorized = false
                hasManagedAuthorization = Self.managedAuthorizationArtifactExists()
                    || defaults.bool(forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
                return
            }
        }
        // Listing alone can succeed under listpw policy or when the helper
        // file has disappeared. Execute a read-only helper probe under the
        // same non-interactive rules before declaring the grant usable.
        let probe = try? await run(Self.sudoPath, arguments: [
            "-n", "-k", "-u", "root"
        ] + Self.helperArguments(for: .probe))
        guard probe?.exitCode == 0 else {
            isAuthorized = false
            hasManagedAuthorization = Self.managedAuthorizationArtifactExists()
                || defaults.bool(forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
            return
        }
        isAuthorized = true
        hasManagedAuthorization = true
    }

    nonisolated static func helperArguments(
        for operation: ClosedLidPrivilegedHelper.Operation,
        userID: uid_t = getuid()
    )
        -> [String]
    {
        [
            ClosedLidPrivilegedHelper.helperPath(forUser: userID),
            operation.rawValue,
            String(userID)
        ]
    }

    nonisolated private static func managedAuthorizationArtifactExists(userID: uid_t = getuid()) -> Bool {
        var isDirectory: ObjCBool = false
        let helperPath = ClosedLidPrivilegedHelper.helperPath(forUser: userID)
        let markerPath = ClosedLidPrivilegedHelper.managedRuleMarker(forUser: userID)
        return (FileManager.default.fileExists(atPath: helperPath, isDirectory: &isDirectory) && !isDirectory.boolValue)
            || FileManager.default.fileExists(atPath: markerPath)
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
                    guard let self, isEnabled else { return }
                    let granted = await authorize()
                    guard isEnabled else { return }
                    if granted {
                        requestSynchronization()
                    } else {
                        isEnabled = false
                        defaults.set(false, forKey: UserDefaultsKeys.closedLidSleepEnabled)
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
                Self.installAuthorizationScript(),
                prompt: L10n.shared.closedLidAuthorizationPrompt
            )
            guard result.exitCode == 0 else {
                lastError = Self.looksLikeUserCancellation(result)
                    ? .authorizationCancelled
                    : .authorizationFailed(Self.detail(from: result))
                await checkAuthorization()
                return false
            }
            defaults.set(true, forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
        } catch {
            lastError = .authorizationFailed(.launchFailed(error.localizedDescription))
            await checkAuthorization()
            return false
        }

        await checkAuthorization()
        if isAuthorized {
            lastError = nil
            requestSynchronization()
            return true
        }
        lastError = .authorizationFailed(.ruleNotVerified)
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
        guard await restoreOwnedSleepFlag(), !isTerminating else { return }

        isAuthorizing = true
        defer { isAuthorizing = false }

        do {
            let result = try await runAsAdministrator(
                Self.removeAuthorizationScript(),
                prompt: L10n.shared.closedLidRemoveAuthorizationPrompt
            )
            guard result.exitCode == 0 else {
                let failure: ClosedLidSleepError = Self.looksLikeUserCancellation(result)
                    ? .authorizationCancelled
                    : .authorizationFailed(Self.detail(from: result))
                await checkAuthorization()
                lastError = failure
                return
            }
        } catch {
            lastError = .authorizationFailed(.launchFailed(error.localizedDescription))
            return
        }

        defaults.set(false, forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
        await checkAuthorization()
        if hasManagedAuthorization {
            lastError = .authorizationFailed(.ruleNotRemoved)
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
        hasPendingRestore
            || synchronizationTask != nil
            || operationCount > 0
            || authorizationTask != nil
            || isAuthorizing
            || isRemovingAuthorization
            || isShowingAdministratorPrompt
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

        // A displayed system dialog can wait indefinitely, and an older
        // privileged command must not outlive this process while a relaunch
        // could already hold the instance lock. Wait for all queued work,
        // including administrator prompts, before the final restore.
        if let operationTail { await operationTail.value }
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
    )
        -> Task<T, Never>
    {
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
            if await !restoreOwnedSleepFlag() { needsStartupRecovery = true }
        }
    }

    private func applyStrongSleepIfNeeded() async {
        guard wantsStrongSleep else { return }

        isApplying = true
        defer { isApplying = false }

        // First record this user's intent. The helper's acquire operation
        // checks the live flag, claims ownership and writes the flag in one
        // locked transaction; there is no mutable preflight outside the lock.
        guard await recordPendingRestore() else {
            isApplied = false
            return
        }
        guard wantsStrongSleep else {
            // Cancellation (stop, setting off, or termination) can arrive
            // while begin is awaiting the helper lock. Drop the intent before
            // launching acquire so a cancelled session cannot enable sleep.
            isApplied = false
            _ = await restoreOwnedSleepFlag()
            return
        }

        let failure: ClosedLidSleepError
        do {
            let result = try await runPrivilegedHelper(.acquire)
            if result.exitCode == 0 {
                isApplied = true
                lastError = nil
                Logger.info("Closed-lid sleep prevention enabled", category: .power)
                return
            }
            if result.exitCode == ClosedLidPrivilegedHelper.ExitCode.flagNotOwned.rawValue {
                // Another tool enabled the flag; it is active but not ours.
                // acquire removed our intent without creating a session.
                defaults.set(false, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
                hasPendingRestore = false
                needsStartupRecovery = false
                activeSessionToken = nil
                isApplied = true
                lastError = nil
                Logger.info("SleepDisabled is already enabled outside Weakup; ownership not claimed", category: .power)
                return
            } else if Self.looksLikeAuthorizationFailure(result) {
                isAuthorized = false
                failure = .notAuthorized
            } else if result.exitCode == ClosedLidPrivilegedHelper.ExitCode.enableNotConfirmed.rawValue {
                failure = .verificationFailed(.sleepSettingNotConfirmed)
            } else {
                failure = .commandFailed(Self.helperDetail(from: result))
            }
        } catch {
            failure = .commandFailed(.launchFailed(error.localizedDescription))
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
        if interactive {
            guard publishLiveTokenIfNeeded() else {
                lastError = .commandFailed(.launchFailed("The live session token file could not be written"))
                return false
            }
        } else {
            guard await ensureSessionTokenRegistered() else { return false }
        }
        if let recoveryJournal, let existingToken = Self.readSessionToken(from: recoveryJournal) {
            activeSessionToken = existingToken
        }

        // Always acquire the helper lock before deciding the flag is already
        // normal. Reading it without the lock could clear the journal while a
        // surviving enable command is still about to write the flag.
        let result: ShellCommandResult
        do {
            if interactive {
                result = try await runAsAdministrator(
                    Self.interactiveRestoreScript(
                        sessionToken: sessionToken,
                        activeSessionToken: activeSessionToken
                    ),
                    prompt: L10n.shared.closedLidRetryRestore
                )
            } else {
                result = try await runPrivilegedHelper(.release)
            }
        } catch {
            lastError = .restoreFailed(.launchFailed(error.localizedDescription))
            return false
        }

        guard result.exitCode == 0 else {
            let wasAuthorized = isAuthorized
            if Self.looksLikeAuthorizationFailure(result) {
                isAuthorized = false
                hasManagedAuthorization = Self.managedAuthorizationArtifactExists()
                    || defaults.bool(forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
            }
            lastError = .restoreFailed(Self.helperDetail(from: result))
            if wasAuthorized {
                Logger.warning("Failed to restore SleepDisabled", category: .power)
            }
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

    private func recordPendingRestore() async -> Bool {
        let wasPending = hasPendingRestore
        guard await ensureSessionTokenRegistered() else { return false }
        if
            let recoveryJournal, let existingToken = Self.readSessionToken(from: recoveryJournal),
            existingToken != sessionToken
        {
            defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
            hasPendingRestore = true
            needsStartupRecovery = true
            activeSessionToken = existingToken
            guard await restoreOwnedSleepFlag() else { return false }
        }
        activeSessionToken = sessionToken
        defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        hasPendingRestore = true
        do {
            let result = try await runPrivilegedHelper(.begin)
            guard result.exitCode == 0 else {
                if Self.looksLikeAuthorizationFailure(result) {
                    isAuthorized = false
                    hasManagedAuthorization = Self.managedAuthorizationArtifactExists()
                        || defaults.bool(forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
                    lastError = .notAuthorized
                } else {
                    lastError = .commandFailed(Self.helperDetail(from: result))
                }
                clearFailedBeginIfNoIntent(wasPending: wasPending)
                return false
            }
            return true
        } catch {
            lastError = .commandFailed(.launchFailed(error.localizedDescription))
            clearFailedBeginIfNoIntent(wasPending: wasPending)
            return false
        }
    }

    private func clearFailedBeginIfNoIntent(wasPending: Bool) {
        guard !wasPending else { return }
        let journalExists = recoveryJournal.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        guard !journalExists else { return }
        defaults.set(false, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        hasPendingRestore = false
        needsStartupRecovery = false
        activeSessionToken = nil
    }

    private func ensureSessionTokenRegistered() async -> Bool {
        if isSessionTokenRegistered { return true }
        guard publishLiveTokenIfNeeded() else {
            lastError = .commandFailed(.launchFailed("The live session token file could not be written"))
            return false
        }
        do {
            let result = try await runPrivilegedHelper(.register, sessionToken: sessionToken)
            guard result.exitCode == 0 else {
                if Self.looksLikeAuthorizationFailure(result) {
                    isAuthorized = false
                    hasManagedAuthorization = Self.managedAuthorizationArtifactExists()
                        || defaults.bool(forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
                    lastError = .notAuthorized
                } else {
                    lastError = .commandFailed(Self.helperDetail(from: result))
                }
                return false
            }
            isSessionTokenRegistered = true
            return true
        } catch {
            lastError = .commandFailed(.launchFailed(error.localizedDescription))
            return false
        }
    }

    private func publishLiveTokenIfNeeded() -> Bool {
        guard let liveTokenPath else { return true }
        if
            let existing = try? String(contentsOfFile: liveTokenPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), existing == sessionToken
        {
            return true
        }
        return Self.writeLiveToken(sessionToken, to: liveTokenPath)
    }

    nonisolated private static func writeLiveToken(_ token: String, to path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data((token + "\n").utf8).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func finishRestore() -> Bool {
        // The helper removes the on-disk journal while it still holds the
        // transaction lock. Removing a newly arrived request here would race
        // with another helper, so only verify that it is gone.
        if let recoveryJournal, FileManager.default.fileExists(atPath: recoveryJournal.path) {
            lastError = .restoreFailed(.recoveryMarkerNotRemoved)
            return false
        }
        defaults.set(false, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        hasPendingRestore = false
        needsStartupRecovery = false
        activeSessionToken = nil
        isApplied = false
        lastError = nil
        Logger.info("Closed-lid sleep prevention restored normal sleep", category: .power)
        return true
    }

    // MARK: Commands

    private func run(
        _ executable: String,
        arguments: [String],
        standardInput: String? = nil
    ) async throws
        -> ShellCommandResult
    {
        let executor = executor
        return try await Task.detached(priority: .userInitiated) {
            try executor.run(executablePath: executable, arguments: arguments, standardInput: standardInput)
        }.value
    }

    private func runAsAdministrator(_ script: String, prompt: String) async throws -> ShellCommandResult {
        isShowingAdministratorPrompt = true
        defer { isShowingAdministratorPrompt = false }
        let executor = executor
        return try await Task.detached(priority: .userInitiated) {
            try executor.runAsAdministrator(shellScript: script, prompt: prompt)
        }.value
    }

    private func runPrivilegedHelper(
        _ operation: ClosedLidPrivilegedHelper
            .Operation,
        sessionToken explicitToken: String? = nil
    ) async throws
        -> ShellCommandResult
    {
        let input = operation == .probe ? nil : (explicitToken ?? activeSessionToken ?? sessionToken) + "\n"
        return try await run(
            Self.sudoPath,
            arguments: ["-n", "-k", "-u", "root"] + Self.helperArguments(for: operation),
            standardInput: input
        )
    }

    private func readSleepDisabled() async -> SleepDisabledState {
        guard let result = try? await run(Self.pmsetPath, arguments: ["-g"]), result.exitCode == 0 else {
            return .unknown
        }
        return Self.parseSleepDisabled(result.stdout)
    }

    nonisolated static func parseSleepDisabled(_ output: String) -> SleepDisabledState {
        var value: SleepDisabledState?
        for rawLine in output.split(separator: "\n") {
            let fields = rawLine.split(whereSeparator: \.isWhitespace)
            guard fields.first == "SleepDisabled" else { continue }
            guard value == nil, fields.count == 2 else { return .unknown }
            switch fields[1] {
            case "1": value = .enabled
            case "0": value = .disabled
            default: return .unknown
            }
        }
        if let value { return value }
        // pmset omits SleepDisabled on a fresh system; accept only recognizable
        // output with the live settings header and a numeric sleep timer.
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = lines.firstIndex(of: "Currently in use:") else { return .unknown }
        let hasLiveSettings = lines.dropFirst(header + 1).contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count >= 2 && fields[0] == "sleep" && Int(fields[1]) != nil
        }
        return hasLiveSettings ? .disabled : .unknown
    }

    // MARK: Scripts

    /// The exact sudoers rule installed by Weakup. Exposed internally for tests.
    nonisolated static func sudoersRule(userID: uid_t, helperPath: String? = nil) -> String {
        let resolvedHelperPath = helperPath ?? ClosedLidPrivilegedHelper.helperPath(forUser: userID)
        return """
        # Managed by Weakup. Permits only the five exact helper commands below.
        #\(userID) ALL=(root) NOPASSWD: \(helperCommand(operation: .begin, userID: userID, helperPath: resolvedHelperPath)), \(helperCommand(operation: .acquire, userID: userID, helperPath: resolvedHelperPath)), \(helperCommand(operation: .release, userID: userID, helperPath: resolvedHelperPath)), \(helperCommand(operation: .register, userID: userID, helperPath: resolvedHelperPath)), \(helperCommand(operation: .probe, userID: userID, helperPath: resolvedHelperPath))

        """
    }

    nonisolated private static func helperCommand(
        operation: ClosedLidPrivilegedHelper.Operation,
        userID: uid_t,
        helperPath: String
    )
        -> String
    {
        [helperPath, operation.rawValue, String(userID)].joined(separator: " ")
    }

    nonisolated private static func shellLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds the root authorization script. The owner and validation
    /// parameters are internal test seams; production calls use the system
    /// `root:wheel` account and the real full `visudo` check. The helper is
    /// embedded as text rather than read from the user-writable app bundle.
    nonisolated static func installAuthorizationScript(
        userID: uid_t = getuid(),
        journalPath: String? = nil,
        sudoersPath: String = sudoersPath,
        sudoersDirectory: String = sudoersDirectory,
        helperPath: String? = nil,
        helperOwner: String = "root:wheel",
        validateFullConfig: String = "/usr/sbin/visudo -c >/dev/null"
    )
        -> String
    {
        let resolvedHelperPath = helperPath ?? ClosedLidPrivilegedHelper.helperPath(forUser: userID)
        let encodedRule = Data(
            Self.sudoersRule(userID: userID, helperPath: resolvedHelperPath).utf8
        ).base64EncodedString()
        let helperSource = ClosedLidPrivilegedHelper.scriptSource(
            userID: userID,
            journalPath: journalPath ?? ClosedLidPrivilegedHelper.recoveryJournal(forUser: userID).path,
            helperPath: resolvedHelperPath
        )
        let encodedHelper = Data(helperSource.utf8).base64EncodedString()
        let helperDirectory = URL(fileURLWithPath: resolvedHelperPath).deletingLastPathComponent().path
        let markerPath = URL(fileURLWithPath: resolvedHelperPath).deletingLastPathComponent()
            .appendingPathComponent(".weakup-closed-lid-managed-\(userID)", isDirectory: false).path
        return """
        set -e
        umask 077
        DEST=\(shellLiteral(sudoersPath))
        SUDOERS_DIR=\(shellLiteral(sudoersDirectory))
        HELPER=\(shellLiteral(resolvedHelperPath))
        HELPER_DIR=\(shellLiteral(helperDirectory))
        MARKER=\(shellLiteral(markerPath))
        OWNER=\(shellLiteral(helperOwner))
        if [ -L "$HELPER_DIR" ]; then exit 1; fi
        if [ -L "$MARKER" ] || { [ -e "$MARKER" ] && [ ! -f "$MARKER" ]; }; then exit 1; fi
        if [ ! -d "$HELPER_DIR" ]; then
            /bin/mkdir -m 0755 "$HELPER_DIR"
            /usr/sbin/chown "$OWNER" "$HELPER_DIR"
        fi
        RULE_FILE="$(/usr/bin/mktemp "$SUDOERS_DIR/.weakup-sudoers.XXXXXX")"
        HELPER_FILE="$(/usr/bin/mktemp "$HELPER_DIR/.weakup-helper.XXXXXX")"
        MARKER_FILE="$(/usr/bin/mktemp "$HELPER_DIR/.weakup-managed.XXXXXX")"
        RULE_BACKUP=''
        HELPER_BACKUP=''
        INSTALLED_RULE=0
        INSTALLED_HELPER=0
        SUCCESS=0
        rollback() {
            if [ "$INSTALLED_RULE" -eq 1 ]; then
                if [ -n "$RULE_BACKUP" ]; then
                    /bin/mv -f "$RULE_BACKUP" "$DEST" && RULE_BACKUP=''
                else
                    /bin/rm -f "$DEST"
                fi
                INSTALLED_RULE=0
            fi
            if [ "$INSTALLED_HELPER" -eq 1 ]; then
                if [ -n "$HELPER_BACKUP" ]; then
                    /bin/mv -f "$HELPER_BACKUP" "$HELPER" && HELPER_BACKUP=''
                else
                    /bin/rm -f "$HELPER"
                fi
                INSTALLED_HELPER=0
            fi
        }
        cleanup() {
            set +e
            if [ "$SUCCESS" -ne 1 ]; then rollback; fi
            for FILE in "$RULE_FILE" "$HELPER_FILE" "$MARKER_FILE" "$RULE_BACKUP" "$HELPER_BACKUP"; do
                if [ -n "$FILE" ]; then /bin/rm -f "$FILE"; fi
            done
        }
        trap cleanup EXIT
        /usr/bin/printf '%s' '\(encodedRule)' | /usr/bin/base64 -D > "$RULE_FILE"
        /usr/sbin/visudo -c -f "$RULE_FILE" >/dev/null
        /usr/sbin/chown "$OWNER" "$RULE_FILE"
        /bin/chmod 0440 "$RULE_FILE"
        /usr/bin/printf '%s' '\(encodedHelper)' | /usr/bin/base64 -D > "$HELPER_FILE"
        /bin/sh -n "$HELPER_FILE"
        /usr/sbin/chown "$OWNER" "$HELPER_FILE"
        /bin/chmod 0755 "$HELPER_FILE"
        if [ -L "$DEST" ]; then exit 1; fi
        if [ -e "$DEST" ]; then
            [ -f "$DEST" ] || exit 1
            FIRST_LINE=''
            IFS= read -r FIRST_LINE < "$DEST" || true
            case "$FIRST_LINE" in "# Managed by Weakup."*) ;; *) exit 1 ;; esac
            /usr/bin/grep -Eq '^#\(userID)[[:space:]]+ALL=\\(root\\)[[:space:]]+NOPASSWD:' "$DEST" || exit 1
            RULE_BACKUP="$(/usr/bin/mktemp "$SUDOERS_DIR/.weakup-backup.XXXXXX")"
            /bin/cp -p "$DEST" "$RULE_BACKUP"
        fi
        if [ -L "$HELPER" ]; then exit 1; fi
        if [ -e "$HELPER" ]; then
            [ -f "$HELPER" ] || exit 1
            HELPER_BACKUP="$(/usr/bin/mktemp "$HELPER_DIR/.weakup-backup.XXXXXX")"
            /bin/cp -p "$HELPER" "$HELPER_BACKUP"
        fi
        /bin/mv -f "$HELPER_FILE" "$HELPER"
        INSTALLED_HELPER=1
        /bin/mv -f "$RULE_FILE" "$DEST"
        INSTALLED_RULE=1
        if ! \(validateFullConfig); then exit 1; fi
        /bin/mv -f "$MARKER_FILE" "$MARKER"
        SUCCESS=1
        """
    }

    nonisolated static func removeAuthorizationScript(
        userID: uid_t = getuid(),
        sudoersPath: String = sudoersPath,
        helperPath: String? = nil
    )
        -> String
    {
        let resolvedHelperPath = helperPath ?? ClosedLidPrivilegedHelper.helperPath(forUser: userID)
        let markerPath = URL(fileURLWithPath: resolvedHelperPath).deletingLastPathComponent()
            .appendingPathComponent(".weakup-closed-lid-managed-\(userID)", isDirectory: false).path
        return """
        set -e
        DEST=\(shellLiteral(sudoersPath))
        HELPER=\(shellLiteral(resolvedHelperPath))
        MARKER=\(shellLiteral(markerPath))
        if [ -L "$DEST" ]; then exit 1; fi
        if [ -e "$DEST" ]; then
            [ -f "$DEST" ] || exit 1
            FIRST_LINE=''
            IFS= read -r FIRST_LINE < "$DEST" || true
            case "$FIRST_LINE" in "# Managed by Weakup."*) ;; *) exit 1 ;; esac
            /usr/bin/grep -Eq '^#\(userID)[[:space:]]+ALL=\\(root\\)[[:space:]]+NOPASSWD:' "$DEST" || exit 1
        fi
        if [ -L "$HELPER" ]; then exit 1; fi
        if [ -e "$HELPER" ] && [ ! -f "$HELPER" ]; then exit 1; fi
        if [ -L "$MARKER" ]; then exit 1; fi
        if [ -e "$MARKER" ] && [ ! -f "$MARKER" ]; then exit 1; fi
        if [ -e "$HELPER" ]; then /bin/rm -f "$HELPER"; fi
        if [ -e "$DEST" ]; then /bin/rm -f "$DEST"; fi
        if [ -e "$MARKER" ]; then /bin/rm -f "$MARKER"; fi
        """
    }

    /// Builds the one-time administrator recovery script. It refreshes the
    /// embedded helper so recovery still works after the sudoers grant was
    /// removed. Removal targets only this user's helper path.
    nonisolated static func interactiveRestoreScript(
        userID: uid_t = getuid(),
        journalPath: String? = nil,
        helperPath: String? = nil,
        helperOwner: String = "root:wheel",
        sessionToken: String = "0000000000000000",
        activeSessionToken: String? = nil
    )
        -> String
    {
        let resolvedHelperPath = helperPath ?? ClosedLidPrivilegedHelper.helperPath(forUser: userID)
        let resolvedJournalPath = journalPath ?? ClosedLidPrivilegedHelper.recoveryJournal(forUser: userID).path
        let helperSource = ClosedLidPrivilegedHelper.scriptSource(
            userID: userID,
            journalPath: resolvedJournalPath,
            helperPath: resolvedHelperPath
        )
        let encodedHelper = Data(helperSource.utf8).base64EncodedString()
        let helperDirectory = URL(fileURLWithPath: resolvedHelperPath).deletingLastPathComponent().path
        let previousToken = activeSessionToken ?? sessionToken
        return """
        set -e
        umask 077
        HELPER=\(shellLiteral(resolvedHelperPath))
        HELPER_DIR=\(shellLiteral(helperDirectory))
        JOURNAL=\(shellLiteral(resolvedJournalPath))
        OWNER=\(shellLiteral(helperOwner))
        if [ -L "$HELPER_DIR" ]; then exit 1; fi
        if [ ! -d "$HELPER_DIR" ]; then
            /bin/mkdir -m 0755 "$HELPER_DIR"
            /usr/sbin/chown "$OWNER" "$HELPER_DIR"
        fi
        if [ -L "$HELPER" ]; then exit 1; fi
        if [ -e "$HELPER" ] && [ ! -f "$HELPER" ]; then exit 1; fi
        HELPER_FILE="$(/usr/bin/mktemp "$HELPER_DIR/.weakup-helper.XXXXXX")"
        trap '/bin/rm -f "$HELPER_FILE"' EXIT
        /usr/bin/printf '%s' '\(encodedHelper)' | /usr/bin/base64 -D > "$HELPER_FILE"
        /bin/sh -n "$HELPER_FILE"
        /usr/sbin/chown "$OWNER" "$HELPER_FILE"
        /bin/chmod 0755 "$HELPER_FILE"
        /bin/mv -f "$HELPER_FILE" "$HELPER"
        /usr/bin/printf '%s\n' \(shellLiteral(sessionToken)) | "$HELPER" register \(userID)
        RELEASE_TOKEN=\(shellLiteral(previousToken))
        if [ -f "$JOURNAL" ]; then
            if ! JOURNAL_TOKEN=$(/usr/bin/sed -n '2p' "$JOURNAL"); then exit 1; fi
            if [ -n "$JOURNAL_TOKEN" ]; then RELEASE_TOKEN="$JOURNAL_TOKEN"; fi
        fi
        /usr/bin/printf '%s\n' "$RELEASE_TOKEN" | "$HELPER" release \(userID)
        """
    }

    // MARK: Helpers

    private static func detail(from result: ShellCommandResult) -> ClosedLidFailureDetail {
        let text = clipped(result.errorOrOutput)
        return text.isEmpty ? .exitStatus(result.exitCode) : .commandOutput(text)
    }

    nonisolated private static func readSessionToken(from url: URL) -> String? {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2 else { return nil }
        let token = String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        guard token.count >= 16, token.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return token
    }

    private static func helperDetail(from result: ShellCommandResult) -> ClosedLidFailureDetail {
        switch result.exitCode {
        case ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue:
            .operationNoLongerPending
        case ClosedLidPrivilegedHelper.ExitCode.sleepStateUnreadable.rawValue:
            .missingSleepSetting
        case ClosedLidPrivilegedHelper.ExitCode.restoreNotConfirmed.rawValue:
            .sleepSettingStillDisabled
        case ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue:
            .helperRejectedRequest
        case ClosedLidPrivilegedHelper.ExitCode.invalidInvocation.rawValue:
            .helperRejectedRequest
        default:
            detail(from: result)
        }
    }

    private static func clipped(_ text: String) -> String {
        text.count > 240 ? String(text.prefix(240)) + "…" : text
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
