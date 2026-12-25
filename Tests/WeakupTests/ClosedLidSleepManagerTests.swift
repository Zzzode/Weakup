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
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("Could not create isolated test defaults")
        }
        defaults.removePersistentDomain(forName: suiteName)
        let fake = FakeClosedLidSystem()
        let executor = ClosedLidTestExecutor(fake: fake)
        let manager = makeManager(executor: executor, defaults: defaults)
        return Fixture(manager: manager, fake: fake, executor: executor, defaults: defaults, suiteName: suiteName)
    }

    private func makeManager(executor: ClosedLidTestExecutor, defaults: UserDefaults) -> ClosedLidSleepManager {
        ClosedLidSleepManager(executor: executor, defaults: defaults)
    }

    private func clean(_ fixture: Fixture) {
        fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
    }

    @discardableResult
    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @MainActor () -> Bool
    ) async
        -> Bool
    {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: Rule and script safety

    @Test
    func `Process executor captures standard output and the exit status`() throws {
        let executor = ProcessShellCommandExecutor()
        let success = try executor.run(executablePath: "/bin/echo", arguments: ["hello"])
        #expect(success.exitCode == 0)
        #expect(success.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(success.stderr.isEmpty)

        let failure = try executor.run(executablePath: "/usr/bin/false", arguments: [])
        #expect(failure.exitCode != 0)
    }

    @Test
    func `AppleScript literals escape quotes, backslashes, and newlines`() {
        let literal = ProcessShellCommandExecutor.appleScriptLiteral("a\"b\\c\nd")
        #expect(literal == "\"a\\\"b\\\\c d\"")
    }

    @Test
    func `Sudoers rule permits only the five exact helper commands`() {
        let rule = ClosedLidSleepManager.sudoersRule(userID: 501)
        let helper = ClosedLidPrivilegedHelper.helperPath(forUser: 501)
        #expect(rule.contains(
            "#501 ALL=(root) NOPASSWD: \(helper) begin 501, "
                + "\(helper) acquire 501, "
                + "\(helper) release 501, "
                + "\(helper) register 501, "
                + "\(helper) probe 501"
        ))
        let nonCommentLines = rule.split(separator: "\n").filter { !$0.hasPrefix("# ") }
        #expect(nonCommentLines.count == 1)
        #expect(!rule.contains("*"))
        #expect(!rule.contains("/bin/sh"))
        #expect(!rule.contains("ALL=(ALL)"))
        #expect(!rule.contains("/usr/bin/pmset"))
    }

    @Test
    func `Sudoers rule is accepted by visudo`() throws {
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

    @Test
    func `Installation script validates the rule before installing it`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }

        #expect(await fixture.manager.authorize())
        let script = fixture.fake.adminScripts.first ?? ""
        let encodedRule = Data(
            ClosedLidSleepManager.sudoersRule(userID: getuid()).utf8
        ).base64EncodedString()

        #expect(script.contains(encodedRule))
        #expect(script.contains("/usr/sbin/visudo -c -f"))
        #expect(script.contains("/usr/sbin/chown \"$OWNER\""))
        #expect(script.contains("/bin/chmod 0440"))
        #expect(script.contains("HELPER_BACKUP"))
        #expect(script.contains("/usr/bin/base64 -D > \"$HELPER_FILE\""))
        #expect(script.contains("/bin/sh -n \"$HELPER_FILE\""))
        #expect(!script.contains("HELPER_SOURCE"))
        #expect(script.contains("/usr/sbin/visudo -c >/dev/null"))
        #expect(script.contains("case \"$FIRST_LINE\" in \"# Managed by Weakup.\"*)"))
        #expect(!script.contains("/usr/bin/cmp"))
        #expect(!script.contains("/bin/ln -h"))
        #expect(script.contains("/etc/sudoers.d/weakup-disablesleep-\(getuid())"))
        #expect(script.contains(ClosedLidPrivilegedHelper.helperPath(forUser: getuid())))
        #expect(!fixture.fake.adminPrompts.isEmpty)
        #expect(!(fixture.fake.adminPrompts.first ?? "").isEmpty)
    }

    // MARK: Authorization flow

    @Test
    func `Authorizing once enables later toggles without another admin dialog`() async {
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

    @Test
    func `Cancelling administrator authorization turns the setting back off`() async {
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

    @Test
    func `Failed authorization reports the failure and turns the setting back off`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.installFailureExitCode = 1

        fixture.manager.setEnabled(true)
        #expect(await waitUntil { !fixture.manager.isEnabled })
        if case let .authorizationFailed(.commandOutput(detail)) = fixture.manager.lastError {
            #expect(detail.contains("visudo"))
        } else {
            Issue.record("Expected authorizationFailed, got \(String(describing: fixture.manager.lastError))")
        }
        #expect(!fixture.manager.isAuthorized)
    }

    @Test
    func `An installed but unverified grant still keeps Remove Authorization available`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.installDoesNotGrantAuthorization = true

        #expect(await fixture.manager.authorize() == false)
        #expect(!fixture.manager.isAuthorized)
        #expect(fixture.manager.hasManagedAuthorization)
        #expect(fixture.manager.lastError == .authorizationFailed(.ruleNotVerified))
        #expect(fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidAuthorizationInstalled))

        await fixture.manager.removeAuthorization()
        #expect(!fixture.manager.hasManagedAuthorization)
        #expect(fixture.fake.adminScripts.count == 2, "Removal must remain reachable after failed preflight")
    }

    @Test
    func `Removing authorization turns the setting off and deletes the rule`() async {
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

    @Test
    func `A partial removal failure rechecks authorization and keeps removal available`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        #expect(await fixture.manager.authorize())
        fixture.fake.removeScriptFailsAfterPartialRemoval = true

        await fixture.manager.removeAuthorization()
        #expect(!fixture.manager.isAuthorized)
        #expect(fixture.manager.hasManagedAuthorization)
        #expect(fixture.fake.adminScripts.count == 2)
        if case .authorizationFailed = fixture.manager.lastError {
            // expected
        } else {
            Issue.record("Expected authorizationFailed, got \(String(describing: fixture.manager.lastError))")
        }
    }

    @Test
    func `Unrelated sudo permissions do not make a removed grant appear managed`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.removeScriptLeavesUnrelatedSudoPermissions = true
        #expect(await fixture.manager.authorize())

        await fixture.manager.removeAuthorization()
        #expect(!fixture.manager.isAuthorized)
        #expect(!fixture.manager.hasManagedAuthorization)
        #expect(fixture.manager.lastError == nil)
    }

    @Test
    func `Removing authorization is refused while the sleep flag cannot be restored`() async {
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

    @Test
    func `A pre-existing SleepDisabled flag is never restored by Weakup`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake

        fake.setInitial(sleepDisabled: true, authorized: false)
        fake.acquireReportsNotOwned = true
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
        #expect(fake.helperOperations == ["begin", "acquire"])
    }

    @Test
    func `A failed apply leaves the ownership marker clear`() async {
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
        #expect(fake.helperOperations == ["begin", "acquire", "release"])
    }

    @Test
    func `Running with revoked sudo permission reports notAuthorized`() async {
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
        #expect(!manager.hasPendingRestore)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
    }

    @Test
    func `Startup recovery re-reads a journal created before registration`() async throws {
        let suiteName = "WeakupClosedLidTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupStartupTokenTests.\(UUID().uuidString)", isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("state/sessions/501")
        let oldToken = "old-session-token-0001"
        let newToken = "new-session-token-0002"
        let executor = TokenAwareClosedLidExecutor(journal: journal)
        let manager = ClosedLidSleepManager(
            executor: executor,
            defaults: defaults,
            recoveryJournal: journal,
            sessionToken: newToken
        )
        try FileManager.default.createDirectory(
            at: journal.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        // A delayed old-generation begin creates its journal after the new
        // manager initialized (when the file was absent) but before register.
        try Data("active\n\(oldToken)\n".utf8).write(to: journal)
        executor.setSleepDisabled(true)

        manager.bootstrap()
        #expect(await waitUntil { !manager.hasPendingRestore })
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(!executor.sleepDisabled)
        #expect(executor.releasedTokens == [oldToken])
        #expect(manager.lastError == nil)
    }

    @Test
    func `A failed live-token write is reported and retried before recovery`() async throws {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupLiveTokenWriteTests.\(UUID().uuidString)", isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let liveToken = root.appendingPathComponent("blocker/instance-token")
        fixture.defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        fixture.fake.setInitial(sleepDisabled: true, authorized: true)
        let manager = ClosedLidSleepManager(
            executor: fixture.executor,
            defaults: fixture.defaults,
            recoveryJournal: nil,
            sessionToken: "new-session-token-0002",
            liveTokenPath: liveToken.path
        )

        await manager.retryRestore()
        #expect(manager.hasPendingRestore)
        #expect(fixture.fake.isSleepDisabled)
        #expect(fixture.fake.adminScripts.isEmpty)
        if case .commandFailed(.liveTokenWriteFailed) = manager.lastError {
            // expected
        } else {
            Issue.record("Expected commandFailed, got \(String(describing: manager.lastError))")
        }

        try FileManager.default.removeItem(at: blocker)
        await manager.retryRestore()
        #expect(!manager.hasPendingRestore)
        #expect(!fixture.fake.isSleepDisabled)
        #expect(manager.lastError == nil)
        #expect(try String(contentsOf: liveToken, encoding: .utf8) == "new-session-token-0002\n")
    }

    @Test
    func `A failed begin does not leave a spurious pending restore`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.failBegin = true
        #expect(await fixture.manager.authorize())
        fixture.manager.setEnabled(true)
        fixture.manager.setSleepPreventionActive(true)
        #expect(await waitUntil {
            if case .commandFailed = fixture.manager.lastError { return true }
            return false
        })
        #expect(!fixture.manager.hasPendingRestore)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(fixture.fake.helperOperations == ["begin"])
    }

    @Test
    func `A failed restore keeps the marker and the next launch restores the flag`() async {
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

    @Test
    func `Bootstrap clears a stale marker when a reboot already cleared the flag`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let defaults = fixture.defaults
        let fake = fixture.fake

        defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepEnabled)
        fake.setInitial(sleepDisabled: false, authorized: true)
        let manager = makeManager(executor: fixture.executor, defaults: defaults)
        #expect(manager.hasPendingRestore)
        #expect(!manager.isApplied, "A pending journal is not evidence of live state")

        manager.bootstrap()
        #expect(await waitUntil {
            !defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        })
        #expect(!manager.isApplied)
        #expect(!fake.isSleepDisabled)
        #expect(fake.helperOperations == ["release"])
    }

    // MARK: Termination

    @Test
    func `Termination restores the flag and blocks later applies`() async {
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

    @Test
    func `A failed termination restore keeps the marker for the next launch`() async {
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

    @Test
    func `Termination waits for an in-flight enable and clears the flag and journal`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let fake = fixture.fake
        let completion = CompletionFlag()

        #expect(await manager.authorize())
        manager.setEnabled(true)
        fixture.executor.holdEnableAndFailNextRead(failRead: false)
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.executor.isEnableWaiting })

        let termination = Task { @MainActor in
            await manager.restoreForTermination()
            completion.finish()
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!completion.isFinished, "Quit must wait for the active enable transaction")
        #expect(manager.hasPendingRestore)
        #expect(!fake.isSleepDisabled, "The held command has not written the flag yet")

        fixture.executor.resumeEnable()
        await termination.value
        #expect(completion.isFinished)
        #expect(!fake.isSleepDisabled)
        #expect(!manager.hasPendingRestore)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        let operations = fake.helperOperations

        manager.setSleepPreventionActive(true)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fake.helperOperations == operations, "No apply may run after termination began")
        #expect(!fake.isSleepDisabled)
        #expect(!manager.hasPendingRestore)
    }

    @Test
    func `Termination waits for a pending administrator dialog and its queued work`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        let completion = CompletionFlag()
        #expect(await manager.authorize())
        fixture.executor.holdNextAdministratorWork()
        let removal = Task { @MainActor in await manager.removeAuthorization() }
        #expect(await waitUntil { fixture.executor.isAdministratorWorkWaiting })
        #expect(manager.requiresRestoreOnTermination)

        let termination = Task { @MainActor in
            await manager.restoreForTermination()
            completion.finish()
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!completion.isFinished, "Quit must wait for the pending removal dialog and its queued work")

        fixture.executor.resumeAdministratorWork()
        await removal.value
        await termination.value
        #expect(completion.isFinished)
        #expect(!manager.isEnabled)
        #expect(!manager.hasManagedAuthorization)
        #expect(!fixture.fake.isAuthorized)
    }

    @Test
    func `An unconfirmed acquire is reported and its pending intent is released`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let manager = fixture.manager
        fixture.fake.acquireNotConfirmed = true
        #expect(await manager.authorize())
        manager.setEnabled(true)
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil {
            if case .verificationFailed = manager.lastError { return true }
            return false
        })
        #expect(fixture.fake.helperOperations == ["begin", "acquire", "release"])
        #expect(!fixture.fake.isSleepDisabled)
        #expect(!manager.hasPendingRestore)
        #expect(!manager.isApplied)
    }

    @Test
    func `The on-disk journal is written before sudo and picked up by a fresh manager`() async throws {
        let fixture = makeFixture()
        defer { clean(fixture) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = directory.appendingPathComponent("recovery")
        fixture.executor.journalToClear = journal
        let manager = ClosedLidSleepManager(
            executor: fixture.executor, defaults: fixture.defaults, recoveryJournal: journal
        )
        #expect(await manager.authorize())
        manager.setEnabled(true)
        fixture.executor.holdEnableAndFailNextRead(failRead: false)
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.executor.isEnableWaiting })
        #expect(FileManager.default.fileExists(atPath: journal.path))
        #expect(fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        fixture.executor.resumeEnable()
        #expect(await waitUntil { manager.isApplied })

        let nextLaunch = ClosedLidSleepManager(
            executor: fixture.executor, defaults: fixture.defaults, recoveryJournal: journal
        )
        #expect(nextLaunch.hasPendingRestore)
        nextLaunch.bootstrap()
        #expect(await waitUntil { !nextLaunch.hasPendingRestore })
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(!fixture.fake.isSleepDisabled)
    }

    @Test
    func `Startup restores the prior transaction before applying current intent`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepOwnsFlag)
        fixture.defaults.set(true, forKey: UserDefaultsKeys.closedLidSleepEnabled)
        fixture.fake.setInitial(sleepDisabled: true, authorized: true)
        let manager = makeManager(executor: fixture.executor, defaults: fixture.defaults)
        manager.bootstrap()
        manager.setSleepPreventionActive(true)
        #expect(await waitUntil { manager.isApplied })
        #expect(fixture.fake.helperOperations == ["release", "begin", "acquire"])
        await manager.restoreForTermination()
        #expect(!manager.hasPendingRestore)
    }

    @Test
    func `Relaunch recovery waits for an older enable command holding the transaction lock`() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupClosedLidRelaunch.\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = directory.appendingPathComponent("recovery")
        let suiteName = "WeakupClosedLidRelaunch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let executor = RelaunchLockedExecutor(journal: journal)
        let firstLaunch = ClosedLidSleepManager(
            executor: executor, defaults: defaults, recoveryJournal: journal
        )
        await firstLaunch.refreshAuthorization()
        firstLaunch.setEnabled(true)
        firstLaunch.setSleepPreventionActive(true)
        #expect(await waitUntil { executor.isHoldingApply })
        #expect(FileManager.default.fileExists(atPath: journal.path))

        // This instance stands in for a new process after the first one died.
        // Its recovery must acquire the same transaction lock before deciding
        // that the flag is clear or deleting the journal.
        let relaunch = ClosedLidSleepManager(
            executor: executor, defaults: defaults, recoveryJournal: journal
        )
        relaunch.bootstrap()
        #expect(await waitUntil { executor.isRestoreWaiting })
        #expect(relaunch.hasPendingRestore)
        #expect(!executor.sleepDisabled)
        #expect(FileManager.default.fileExists(atPath: journal.path))

        executor.releaseHeldApply()
        #expect(await waitUntil { !relaunch.hasPendingRestore })
        #expect(!executor.sleepDisabled)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(!relaunch.isApplied)
        #expect(relaunch.lastError == nil)
        #expect(executor.applyCount == 1)
        #expect(executor.restoreCount == 1)
    }

    @Test
    func `Authorization preflight requires both directions and keeps removal available after failure`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.setInitial(sleepDisabled: false, authorized: true)
        fixture.defaults.set(true, forKey: UserDefaultsKeys.closedLidAuthorizationInstalled)
        fixture.executor.rejectRestoreProbe()
        await fixture.manager.refreshAuthorization()
        #expect(fixture.manager.hasManagedAuthorization)
        #expect(!fixture.manager.isAuthorized)
        #expect(fixture.executor.probedOperations.contains("release"))
        await fixture.manager.removeAuthorization()
        #expect(!fixture.manager.hasManagedAuthorization)
    }

    @Test
    func `A failing read-only helper probe does not trust a listing-only grant`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.setInitial(sleepDisabled: false, authorized: true)
        fixture.fake.probeFails = true
        await fixture.manager.refreshAuthorization()
        #expect(!fixture.manager.isAuthorized)
        #expect(!fixture.manager.hasManagedAuthorization)

        #expect(await fixture.manager.authorize())
        #expect(fixture.fake.adminScripts.count == 1)
        #expect(fixture.manager.isAuthorized)
    }

    @Test
    func `A successful listing does not allow applying when the real acquire command requires a password`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.setInitial(sleepDisabled: false, authorized: true)
        fixture.executor.rejectAcquireWrite()
        #expect(await fixture.manager.authorize())
        fixture.manager.setEnabled(true)
        fixture.manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.manager.lastError == .notAuthorized })
        #expect(!fixture.manager.hasPendingRestore)
        #expect(!fixture.fake.helperOperations.contains("acquire"))
    }

    @Test
    func `An externally owned flag is reported without claiming or releasing it`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        fixture.fake.setInitial(sleepDisabled: true, authorized: true)
        fixture.fake.acquireReportsNotOwned = true
        #expect(await fixture.manager.authorize())
        fixture.manager.setEnabled(true)
        fixture.manager.setSleepPreventionActive(true)

        #expect(await waitUntil { fixture.manager.isApplied })
        #expect(fixture.manager.lastError == nil)
        #expect(fixture.fake.isSleepDisabled)
        #expect(!fixture.manager.hasPendingRestore)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.closedLidSleepOwnsFlag))
        #expect(fixture.fake.helperOperations == ["begin", "acquire"])

        fixture.manager.setSleepPreventionActive(false)
        #expect(await waitUntil { !fixture.manager.isApplied })
        #expect(fixture.fake.isSleepDisabled, "Stopping must not clear a flag Weakup did not acquire")
        #expect(fixture.fake.helperOperations == ["begin", "acquire"])
    }

    @Test
    func `Cancellation while begin is pending releases the intent without acquiring`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        #expect(await fixture.manager.authorize())
        fixture.manager.setEnabled(true)
        fixture.executor.holdNextBegin()
        fixture.manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.executor.isBeginWaiting })

        fixture.manager.setSleepPreventionActive(false)
        fixture.executor.resumeBegin()
        #expect(await waitUntil { !fixture.manager.hasPendingRestore && !fixture.manager.isApplying })
        #expect(fixture.fake.helperOperations == ["begin", "release"])
        #expect(!fixture.fake.isSleepDisabled)
        #expect(!fixture.manager.isApplied)
    }

    @Test
    func `Interactive recovery can restore after the grant was removed externally`() async {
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

    @Test
    func `A helper rejection before sleep restoration is not reported as restored sleep`() async {
        let fixture = makeFixture()
        defer { clean(fixture) }
        #expect(await fixture.manager.authorize())
        fixture.manager.setEnabled(true)
        fixture.manager.setSleepPreventionActive(true)
        #expect(await waitUntil { fixture.manager.isApplied })

        fixture.executor.failNextRelease(with: ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        fixture.manager.setSleepPreventionActive(false)
        #expect(await waitUntil {
            fixture.manager.lastError == .restoreFailed(.helperRejectedRequest)
        })
        #expect(fixture.manager.hasPendingRestore)
        #expect(fixture.fake.isSleepDisabled)
    }

    @Test
    func `Malformed, missing and conflicting SleepDisabled reads are distinguished`() {
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled 1\n") == .enabled)
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled\t0\n") == .disabled)
        #expect(ClosedLidSleepManager.parseSleepDisabled(
            "Currently in use:\n sleep 10 (sleep prevented by foo)"
        ) == .disabled)
        #expect(ClosedLidSleepManager.parseSleepDisabled("") == .unknown)
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled 10\n") == .unknown)
        #expect(ClosedLidSleepManager.parseSleepDisabled("SleepDisabled 1\nSleepDisabled 0\n") == .unknown)
    }
}

/// Adds command-boundary controls around the shared fake without real sudo.
private final class ClosedLidTestExecutor: ShellCommandExecuting, @unchecked Sendable {
    private let fake: FakeClosedLidSystem
    private let lock = NSLock()
    private let enableGate = DispatchSemaphore(value: 0)
    private let beginGate = DispatchSemaphore(value: 0)
    private let administratorGate = DispatchSemaphore(value: 0)
    private var holdEnable = false
    private var waitingOnEnable = false
    private var holdBegin = false
    private var waitingOnBegin = false
    private var holdAdministratorWork = false
    private var waitingOnAdministratorWork = false
    private var failNextRead = false
    private var failReadAfterHeldEnable = false
    private var rejectClear = false
    private var rejectAcquireWriteEnabled = false
    private var probes: [String] = []
    private var releaseFailureExitCode: Int32?
    var journalToClear: URL?

    init(fake: FakeClosedLidSystem) { self.fake = fake }

    var isEnableWaiting: Bool { lock.withLock { waitingOnEnable } }
    var isBeginWaiting: Bool { lock.withLock { waitingOnBegin } }
    var isAdministratorWorkWaiting: Bool { lock.withLock { waitingOnAdministratorWork } }
    var probedOperations: [String] { lock.withLock { probes } }

    func rejectRestoreProbe() { lock.withLock { rejectClear = true } }
    func failNextRelease(with exitCode: Int32) {
        lock.withLock { releaseFailureExitCode = exitCode }
    }

    func rejectAcquireWrite() { lock.withLock { rejectAcquireWriteEnabled = true } }

    func holdEnableAndFailNextRead(failRead: Bool = true) {
        lock.withLock {
            holdEnable = true
            failReadAfterHeldEnable = failRead
        }
    }

    func resumeEnable() { enableGate.signal() }

    func holdNextBegin() { lock.withLock { holdBegin = true } }
    func resumeBegin() { beginGate.signal() }
    func holdNextAdministratorWork() { lock.withLock { holdAdministratorWork = true } }
    func resumeAdministratorWork() { administratorGate.signal() }

    func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        if executablePath == "/usr/bin/sudo" {
            guard
                let index = arguments.firstIndex(
                    of: ClosedLidPrivilegedHelper.helperPath(forUser: getuid())
                ),
                arguments.indices.contains(index + 1),
                let operation = ClosedLidPrivilegedHelper.Operation(rawValue: arguments[index + 1]) else
            {
                return try fake.run(executablePath: executablePath, arguments: arguments)
            }
            if arguments.contains("-l") {
                let rejected = lock.withLock {
                    probes.append(operation.rawValue)
                    return rejectClear && operation == .release
                }
                if rejected { return ShellCommandResult(exitCode: 1, stdout: "", stderr: "denied") }
                return try fake.run(executablePath: executablePath, arguments: arguments)
            }
            if operation == .acquire, lock.withLock({ rejectAcquireWriteEnabled }) {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")
            }
            let releaseFailure = lock.withLock { () -> Int32? in
                defer { releaseFailureExitCode = nil }
                return releaseFailureExitCode
            }
            if operation == .release, let code = releaseFailure {
                return ShellCommandResult(exitCode: code, stdout: "", stderr: "")
            }
            if operation == .begin {
                let shouldWait = lock.withLock {
                    guard holdBegin else { return false }
                    holdBegin = false
                    waitingOnBegin = true
                    return true
                }
                if shouldWait {
                    _ = beginGate.wait(timeout: .now() + 5)
                    lock.withLock { waitingOnBegin = false }
                }
            }
            if operation == .acquire {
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
            let result = try fake.run(executablePath: executablePath, arguments: arguments)
            if operation == .begin, result.exitCode == 0, let journalToClear {
                try? FileManager.default.createDirectory(
                    at: journalToClear.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try? Data("intent\n".utf8).write(to: journalToClear)
            }
            if operation == .release, result.exitCode == 0, let journalToClear {
                try? FileManager.default.removeItem(at: journalToClear)
            }
            return result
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
        let shouldWait = lock.withLock {
            guard holdAdministratorWork else { return false }
            holdAdministratorWork = false
            waitingOnAdministratorWork = true
            return true
        }
        if shouldWait {
            _ = administratorGate.wait(timeout: .now() + 5)
            lock.withLock { waitingOnAdministratorWork = false }
        }
        return try fake.runAsAdministrator(shellScript: shellScript, prompt: prompt)
    }
}

/// Minimal token-aware helper model for the startup journal-ordering test.
private final class TokenAwareClosedLidExecutor: ShellCommandExecuting, @unchecked Sendable {
    private let journal: URL
    private let lock = NSLock()
    private var _sleepDisabled = false
    private var _releasedTokens: [String] = []

    init(journal: URL) { self.journal = journal }

    var sleepDisabled: Bool { lock.withLock { _sleepDisabled } }
    var releasedTokens: [String] { lock.withLock { _releasedTokens } }

    func setSleepDisabled(_ value: Bool) {
        lock.withLock { _sleepDisabled = value }
    }

    func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        try run(executablePath: executablePath, arguments: arguments, standardInput: nil)
    }

    func run(
        executablePath: String,
        arguments: [String],
        standardInput: String?
    ) throws
        -> ShellCommandResult
    {
        if executablePath == "/usr/bin/pmset" {
            let output = "System-wide power settings:\n SleepDisabled\t\t\(sleepDisabled ? 1 : 0)\n"
            return ShellCommandResult(exitCode: 0, stdout: output, stderr: "")
        }
        guard
            executablePath == "/usr/bin/sudo",
            let index = arguments.firstIndex(of: ClosedLidPrivilegedHelper.helperPath(forUser: getuid())),
            arguments.indices.contains(index + 1),
            let operation = ClosedLidPrivilegedHelper.Operation(rawValue: arguments[index + 1]) else
        {
            return ShellCommandResult(exitCode: 127, stdout: "", stderr: "unexpected command")
        }
        if arguments.contains("-l") || operation == .probe || operation == .register {
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        guard operation == .release else {
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let token = standardInput?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lock.lock()
        defer { lock.unlock() }
        _releasedTokens.append(token)
        guard let contents = try? String(contentsOf: journal, encoding: .utf8) else {
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false)
        let fileToken = lines.count >= 2 ? String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard token == fileToken else {
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        try? FileManager.default.removeItem(at: journal)
        _sleepDisabled = false
        return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
    }

    func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult {
        ShellCommandResult(exitCode: 1, stdout: "", stderr: "not used")
    }
}

@MainActor
private final class CompletionFlag {
    private(set) var isFinished = false

    func finish() { isFinished = true }
}

/// Models the cross-process lock in the helper. The helper tests exercise the
/// real file lock and pmset protocol; this model is for manager integration.
private final class RelaunchLockedExecutor: ShellCommandExecuting, @unchecked Sendable {
    private let condition = NSCondition()
    private let journal: URL
    private var _sleepDisabled = false
    private var _holdNextApply = false
    private var _isHoldingApply = false
    private var _isRestoreWaiting = false
    private var _release = false
    private var _applyCount = 0
    private var _restoreCount = 0

    init(journal: URL) { self.journal = journal }

    var sleepDisabled: Bool { condition.withLock { _sleepDisabled } }
    var isHoldingApply: Bool { condition.withLock { _isHoldingApply } }
    var isRestoreWaiting: Bool { condition.withLock { _isRestoreWaiting } }
    var applyCount: Int { condition.withLock { _applyCount } }
    var restoreCount: Int { condition.withLock { _restoreCount } }

    func releaseHeldApply() {
        condition.withLock {
            _release = true
            condition.broadcast()
        }
    }

    func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        if executablePath == "/usr/bin/pmset" {
            return condition.withLock {
                let output = "System-wide power settings:\n SleepDisabled\t\t\(_sleepDisabled ? 1 : 0)\n"
                return ShellCommandResult(exitCode: 0, stdout: output, stderr: "")
            }
        }
        guard
            executablePath == "/usr/bin/sudo",
            let marker = arguments.firstIndex(
                of: ClosedLidPrivilegedHelper.helperPath(forUser: getuid())
            ),
            arguments.indices.contains(marker + 1),
            let operation = ClosedLidPrivilegedHelper.Operation(rawValue: arguments[marker + 1]) else
        {
            return ShellCommandResult(exitCode: 127, stdout: "", stderr: "unexpected command")
        }
        if arguments.contains("-l") {
            return ShellCommandResult(exitCode: 0, stdout: "allowed", stderr: "")
        }
        if operation == .probe {
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        if operation == .register {
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
        condition.lock()
        defer { condition.unlock() }
        if operation == .begin {
            do {
                try FileManager.default.createDirectory(
                    at: journal.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try Data("intent\n".utf8).write(to: journal)
                return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
            } catch {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "begin failed")
            }
        }
        if operation == .acquire {
            _applyCount += 1
            if _applyCount == 1 {
                _holdNextApply = true
            }
            if _holdNextApply {
                _holdNextApply = false
                _isHoldingApply = true
                condition.broadcast()
                while !_release { condition.wait() }
            }
            guard FileManager.default.fileExists(atPath: journal.path) else {
                _isHoldingApply = false
                condition.broadcast()
                return ShellCommandResult(
                    exitCode: ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue,
                    stdout: "", stderr: "no pending request"
                )
            }
            _sleepDisabled = true
            _isHoldingApply = false
            condition.broadcast()
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        _restoreCount += 1
        if _isHoldingApply {
            _isRestoreWaiting = true
            condition.broadcast()
            while _isHoldingApply { condition.wait() }
            _isRestoreWaiting = false
        }
        try? FileManager.default.removeItem(at: journal)
        _sleepDisabled = false
        return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
    }

    func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult {
        ShellCommandResult(exitCode: 1, stdout: "", stderr: "not needed in this test")
    }
}
