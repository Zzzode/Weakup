import Foundation
import Testing
@testable import WeakupCore

@Suite("Closed-Lid Sleep Manager Tests", .serialized)
@MainActor
struct ClosedLidSleepManagerTests {

    // MARK: Fixtures

    private struct Fixture {
        let manager: ClosedLidSleepManager
        let fake: FakeClosedLidSystem
        let executor: ClosedLidTestExecutor
        let defaults: UserDefaults
        let suiteName: String
    }

    private func makeFixture() -> Fixture {
        let suiteName = "WeakupClosedLidTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let fake = FakeClosedLidSystem()
        let executor = ClosedLidTestExecutor(fake: fake)
        let manager = makeManager(executor: executor, defaults: defaults)
        return Fixture(manager: manager, fake: fake, executor: executor, defaults: defaults, suiteName: suiteName)
    }

    private func makeManager(executor: ClosedLidTestExecutor, defaults: UserDefaults) -> ClosedLidSleepManager {
        ClosedLidSleepManager(executor: executor, defaults: defaults) { executor.hasManagedRule }
    }

    private func clean(_ fixture: Fixture) {
        fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
    }

    @discardableResult
    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: Rule and script safety

    @Test("Process executor captures standard output and the exit status")
    func processExecutorCapturesOutput() throws {
        let executor = ProcessShellCommandExecutor()
        let success = try executor.run(executablePath: "/bin/echo", arguments: ["hello"])
        #expect(success.exitCode == 0)
        #expect(success.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(success.stderr.isEmpty)

        let failure = try executor.run(executablePath: "/usr/bin/false", arguments: [])
        #expect(failure.exitCode != 0)
    }

    @Test("AppleScript literals escape quotes, backslashes, and newlines")
    func appleScriptLiteralEscaping() {
        let literal = ProcessShellCommandExecutor.appleScriptLiteral("a\"b\\c\nd")
        #expect(literal == "\"a\\\"b\\\\c d\"")
    }

    @Test("Sudoers rule permits only the two exact pmset commands")
    func sudoersRuleIsNarrow() {
        let rule = ClosedLidSleepManager.sudoersRule(userID: 501)
        #expect(rule.contains(
            "#501 ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        ))
        let nonCommentLines = rule.split(separator: "\n").filter { !$0.hasPrefix("# ") }
        #expect(nonCommentLines.count == 1)
        #expect(!rule.contains("*"))
        #expect(!rule.contains("/bin/sh"))
        #expect(!rule.contains("ALL=(ALL)"))
    }

    @Test("Sudoers rule is accepted by visudo")
    func sudoersRuleValidatesWithVisudo() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("weakup-sudoers-\(UUID().uuidString)")
        try ClosedLidSleepManager.sudoersRule(userID: 501).write(
            to: url,
            atomically: true,
            encoding: .utf8
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/visudo")
        process.arguments = ["-c", "-f", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(
            decoding: pipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        #expect(process.terminationStatus == 0, "visudo rejected the rule: \(output)")
    }

    @Test("Installation script validates the rule before installing it")
    func installationScriptIsHardened() async {
        let fixture = makeFixture()
        defer { clean(fixture) }

        #expect(await fixture.manager.authorize())
        let script = fixture.fake.adminScripts.first ?? ""
        let encodedRule = Data(
            ClosedLidSleepManager.sudoersRule(userID: getuid()).utf8
        ).base64EncodedString()

        #expect(script.contains(encodedRule))
        #expect(script.contains("/usr/sbin/visudo -c -f"))
        #expect(script.contains("/usr/sbin/chown root:wheel"))
        #expect(script.contains("/bin/chmod 0440"))
        #expect(script.contains("/bin/ln -h"))
        #expect(script.contains("/etc/sudoers.d/weakup-disablesleep-\(getuid())"))
        #expect(!fixture.fake.adminPrompts.isEmpty)
        #expect(!(fixture.fake.adminPrompts.first ?? "").isEmpty)
    }

    // MARK: Authorization flow

    @Test("Authorizing once enables later toggles without another admin dialog")
    func appliesAndRestoresWithOneAuthorization() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake
        let defaults = fixture.defaults

        manager.setEnabled(true)
        #expect(manager.isEnabled)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        #expect(fake.isAuthorized)
        #expect(!fake.isSleepDisabled)
        #expect(fake.adminScripts.count == 1)

        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied && fake.isSleepDisabled })
        #expect(defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))

        manager.setSleepPreventionActive(false)
        #expect(await waitUntil { !manager.isApplied && !fake.isSleepDisabled })
        #expect(!defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(manager.lastError == nil)

        let adminScriptsBefore = fake.adminScripts.count
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied })
        #expect(fake.adminScripts.count == adminScriptsBefore)

        manager.setSleepPreventionActive(false)
        #expect(await waitUntil { !fake.isSleepDisabled })
    }

    @Test("Cancelling administrator authorization turns the setting back off")
    func cancellationRevertsSetting() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.cancelAdministratorDialog = true

        fixture.manager.setEnabled(true)
        #expect(await waitUntil { !fixture.manager.isEnabled })
        #expect(fixture.manager.lastError == .authorizationCancelled)
        #expect(!fixture.manager.isAuthorized)
        #expect(!fixture.fake.isAuthorized)
        #expect(fixture.manager.lastError == .authorizationCancelled)
    }

    @Test("Failed authorization reports the failure and turns the setting back off")
    func installFailureRevertsSetting() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.installFailureExitCode = 1

        fixture.manager.setEnabled(true)
        #expect(await waitUntil { !fixture.manager.isEnabled })
        if case let .authorizationFailed(detail) = fixture.manager.lastError {
            #expect(detail.contains("visudo"))
        } else {
            Issue.record("Expected authorizationFailed, got \(String(describing: fixture.manager.lastError))")
        }
        #expect(!fixture.manager.isAuthorized)
    }

    @Test("Removing authorization turns the setting off and deletes the rule")
    func removeAuthorizationRevokesGrant() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake

        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        #expect(!fake.isSleepDisabled)

        await manager.removeAuthorization()
        #expect(!manager.isEnabled)
        #expect(!manager.isAuthorized)
        #expect(!fake.isAuthorized)
        #expect(fake.adminScripts.count == 2)
        #expect(manager.lastError == nil)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepEnabled))
    }

    @Test("Removing authorization is refused while the sleep flag cannot be restored")
    func removeAuthorizationWaitsForRestore() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake

        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied && fake.isSleepDisabled })

        fake.failRestore = true
        await manager.removeAuthorization()

        #expect(fake.isSleepDisabled)
        #expect(fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(manager.isAuthorized, "The grant must stay so a later attempt can restore the flag")
        #expect(fake.isAuthorized)
        #expect(fake.adminScripts.count == 1, "The removal script must not run")
        #expect(!manager.isEnabled)
        if case .restoreFailed = manager.lastError {
            // expected
        } else {
            Issue.record("Expected restoreFailed, got \(String(describing: manager.lastError))")
        }
    }

    // MARK: State ownership

    @Test("A pre-existing SleepDisabled flag is never restored by Weakup")
    func preexistingFlagIsNotCleared() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake

        fake.setInitial(sleepDisabled: true, authorized: false)
        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })

        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied })
        #expect(fake.isSleepDisabled)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))

        manager.setSleepPreventionActive(false)
        #expect(await waitUntil { !manager.isApplied })
        #expect(fake.isSleepDisabled, "Weakup must not turn off a flag it did not set")
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(fake.sudoPmsetCommands.isEmpty)
    }

    @Test("A failed apply leaves the ownership marker clear")
    func failedApplyLeavesNoOwnership() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake
        fake.failApply = true

        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil {
            if case .commandFailed = manager.lastError { return true }
            return false
        })
        #expect(!manager.isApplied)
        #expect(!fake.isSleepDisabled)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(fake.sudoPmsetCommands == ["0", "1"])
    }

    @Test("Running with revoked sudo permission reports notAuthorized")
    func revokedPermissionReportsNotAuthorized() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake

        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        fake.revokeAuthorizationExternally()

        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.lastError == .notAuthorized })
        #expect(!manager.isApplied)
        #expect(!manager.isAuthorized)
        #expect(!fake.isSleepDisabled)
    }

    @Test("A failed restore keeps the marker and the next launch restores the flag")
    func failedRestoreRecoversOnNextLaunch() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake
        let defaults = fixture.defaults

        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied && fake.isSleepDisabled })

        fake.failRestore = true
        manager.setSleepPreventionActive(false)
        #expect(await waitUntil {
            if case .restoreFailed = manager.lastError { return true }
            return false
        })
        #expect(fake.isSleepDisabled)
        #expect(defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))

        fake.failRestore = false
        let nextLaunch = makeManager(executor: fixture.executor, defaults: defaults)
        nextLaunch.bootstrap()
        #expect(await waitUntil { !fake.isSleepDisabled && !nextLaunch.hasPendingRestore })
        #expect(!defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(!nextLaunch.isApplied)
        #expect(nextLaunch.lastError == nil)
    }

    @Test("Bootstrap clears a stale marker when a reboot already cleared the flag")
    func bootstrapClearsMarkerWhenFlagAlreadyClear() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let defaults = fixture.defaults
        let fake = fixture.fake

        defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepEnabled)
        let manager = makeManager(executor: fixture.executor, defaults: defaults)
        #expect(manager.hasPendingRestore)
        #expect(!manager.isApplied, "A pending journal is not evidence of live state")

        manager.bootstrap()
        #expect(await waitUntil {
            !defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        })
        #expect(!manager.isApplied)
        #expect(!fake.isSleepDisabled)
        #expect(fake.sudoPmsetCommands.isEmpty)
    }

    // MARK: Termination

    @Test("Termination restores the flag and blocks later applies")
    func terminationRestoresFlag() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake

        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied && fake.isSleepDisabled })

        await manager.restoreForTermination()
        #expect(!fake.isSleepDisabled)
        #expect(!manager.isApplied)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))

        manager.setSleepPreventionActive(true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(!fake.isSleepDisabled, "No apply may run after termination began")
    }

    @Test("A failed termination restore keeps the marker for the next launch")
    func terminationRestoreFailureKeepsMarker() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake
        let defaults = fixture.defaults

        manager.setEnabled(true)
        #expect(await waitUntil { manager.isAuthorized && !manager.isAuthorizing })
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied && fake.isSleepDisabled })

        fake.failRestore = true
        await manager.restoreForTermination()
        #expect(fake.isSleepDisabled)
        #expect(defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(manager.isApplied)
        if case .restoreFailed = manager.lastError {
            // expected
        } else {
            Issue.record("Expected restoreFailed, got \(String(describing: manager.lastError))")
        }

        fake.failRestore = false
        let nextLaunch = makeManager(executor: fixture.executor, defaults: defaults)
        nextLaunch.bootstrap()
        #expect(await waitUntil { !fake.isSleepDisabled && !nextLaunch.hasPendingRestore })
        #expect(!defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
    }

    @Test("Ownership is journaled before the system write; failed read-back is compensated")
    func failedVerificationCompensates() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        #expect(await manager.authorize())
        manager.setEnabled(true)
        fixture.executor.holdEnableAndFailNextRead()
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.executor.isEnableWaiting })
        #expect(manager.hasPendingRestore)
        #expect(fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        fixture.executor.resumeEnable()
        #expect(await waitUntil {
            if case .verificationFailed = manager.lastError { return true }
            return false
        })
        #expect(fixture.fake.sudoPmsetCommands == ["0", "1", "0"])
        #expect(!fixture.fake.isSleepDisabled)
        #expect(!manager.hasPendingRestore)
        #expect(!manager.isApplied)
    }

    @Test("The on-disk journal is written before sudo and picked up by a fresh manager")
    func diskJournalSurvivesNewManager() async throws {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = directory.appendingPathComponent("recovery")
        let manager = ClosedLidSleepManager(
            executor: fixture.executor, defaults: fixture.defaults, recoveryJournal: journal
        ) { fixture.executor.hasManagedRule }
        #expect(await manager.authorize())
        manager.setEnabled(true)
        fixture.executor.holdEnableAndFailNextRead(failRead: false)
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.executor.isEnableWaiting })
        #expect(FileManager.default.fileExists(atPath: journal.path))
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        fixture.executor.resumeEnable()
        #expect(await waitUntil { manager.isApplied })

        let nextLaunch = ClosedLidSleepManager(
            executor: fixture.executor, defaults: fixture.defaults, recoveryJournal: journal
        ) { fixture.executor.hasManagedRule }
        #expect(nextLaunch.hasPendingRestore)
        nextLaunch.bootstrap()
        #expect(await waitUntil { !nextLaunch.hasPendingRestore })
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(!fixture.fake.isSleepDisabled)
    }

    @Test("Startup restores the prior transaction before applying current intent")
    func startupOrdersRecoveryBeforeActiveSession() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        fixture.defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepEnabled)
        fixture.fake.setInitial(sleepDisabled: true, authorized: true)
        let manager = makeManager(executor: fixture.executor, defaults: fixture.defaults)
        manager.bootstrap()
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied })
        #expect(fixture.fake.sudoPmsetCommands == ["0", "0", "1"])
        await manager.restoreForTermination()
        #expect(!manager.hasPendingRestore)
    }

    @Test("Authorization preflight requires both directions and managed rule presence")
    func authorizationPreflightChecksRestore() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.setInitial(sleepDisabled: false, authorized: true)
        fixture.executor.rejectRestoreProbe()
        await fixture.manager.refreshAuthorization()
        #expect(fixture.manager.hasManagedAuthorization)
        #expect(!fixture.manager.isAuthorized)
        #expect(fixture.executor.probedDirections.contains("0"))
        await fixture.manager.removeAuthorization()
        #expect(!fixture.manager.hasManagedAuthorization)
    }

    @Test("A successful listing does not allow applying when the real restore command requires a password")
    func listPermissionDoesNotBypassRestorePreflight() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.setInitial(sleepDisabled: false, authorized: true)
        fixture.executor.rejectRestoreWrite()
        #expect(await fixture.manager.authorize())
        fixture.manager.setEnabled(true)
        fixture.manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.manager.lastError == .notAuthorized })
        #expect(!fixture.manager.hasPendingRestore)
        #expect(!fixture.fake.sudoPmsetCommands.contains("1"))
    }

    @Test("Interactive recovery can restore after the grant was removed externally")
    func manualRecoveryWithoutGrant() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        #expect(await fixture.manager.authorize())
        fixture.manager.setEnabled(true)
        fixture.manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.manager.isApplied })
        fixture.fake.revokeAuthorizationExternally()
        await fixture.manager.retryRestore()
        #expect(!fixture.manager.isEnabled)
        #expect(!fixture.manager.hasPendingRestore)
        #expect(!fixture.fake.isSleepDisabled)
        #expect(!fixture.fake.isAuthorized)
    }

    @Test("Malformed, missing and conflicting SleepDisabled reads are distinguished")
    func parsesSleepDisabledStrictly() {
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled 1\n") == true)
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled\t0\n") == false)
        #expect(ClosedLidSleepManager.parseSleepDisabled("Currently in use:\n sleep 10 (sleep prevented by foo)") == false)
        #expect(ClosedLidSleepManager.parseSleepDisabled("") == nil)
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled 10\n") == nil)
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled 1\nSleepDisabled 0\n") == nil)
    }
}

/// Adds command-boundary controls around the shared fake without real sudo.
private final class ClosedLidTestExecutor: ShellCommandExecuting, @unchecked Sendable {
    private let fake: FakeClosedLidSystem
    private let lock = NSLock()
    private let enableGate = DispatchSemaphore(value: 0)
    private var holdEnable = false
    private var waitingOnEnable = false
    private var failNextRead = false
    private var failReadAfterHeldEnable = false
    private var rejectClear = false
    private var rejectClearWrite = false
    private var probes: [String] = []

    init(fake: FakeClosedLidSystem) { self.fake = fake }

    var hasManagedRule: Bool { fake.isAuthorized }
    var isEnableWaiting: Bool { lock.withLock { waitingOnEnable } }
    var probedDirections: [String] { lock.withLock { probes } }

    func rejectRestoreProbe() { lock.withLock { rejectClear = true } }
    func rejectRestoreWrite() { lock.withLock { rejectClearWrite = true } }
    func holdEnableAndFailNextRead(failRead: Bool = true) {
        lock.withLock {
            holdEnable = true
            failReadAfterHeldEnable = failRead
        }
    }
    func resumeEnable() { enableGate.signal() }

    func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        if executablePath == "/usr/bin/sudo" {
            if let direction = arguments.last, arguments.contains("-l") {
                let rejected = lock.withLock {
                    probes.append(direction)
                    return rejectClear && direction == "0"
                }
                if rejected { return ShellCommandResult(exitCode: 1, stdout: "", stderr: "denied") }
                return try fake.run(executablePath: executablePath, arguments: [
                    "-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"
                ])
            }
            if arguments.last == "0", lock.withLock({ rejectClearWrite }) {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")
            }
            if arguments.last == "1" {
                let shouldWait = lock.withLock {
                    guard holdEnable else { return false }
                    holdEnable = false
                    waitingOnEnable = true
                    return true
                }
                if shouldWait {
                    _ = enableGate.wait(timeout: .now() + 5)
                    lock.withLock {
                        waitingOnEnable = false
                        failNextRead = failReadAfterHeldEnable
                    }
                }
            }
            return try fake.run(executablePath: executablePath, arguments: ["-n"] + Array(arguments.dropFirst(4)))
        }
        let failRead = lock.withLock {
            let fail = failNextRead
            failNextRead = false
            return fail
        }
        if failRead { return ShellCommandResult(exitCode: 0, stdout: "SleepDisabled unknown\n", stderr: "") }
        return try fake.run(executablePath: executablePath, arguments: arguments)
    }

    func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult {
        if shellScript.contains("/usr/bin/pmset -a disablesleep 0") {
            fake.setInitial(sleepDisabled: false, authorized: fake.isAuthorized)
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        // Bridge the shared fake's original install sentinel; assertions above
        // check the real authorization script's staging and validation steps.
        let script = shellScript.contains("/bin/ln -h") ? shellScript + "\n# install -m 0440" : shellScript
        return try fake.runAsAdministrator(shellScript: script, prompt: prompt)
    }
}
