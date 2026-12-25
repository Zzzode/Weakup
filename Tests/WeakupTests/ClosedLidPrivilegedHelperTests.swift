import Foundation
import Testing
@testable import WeakupCore

@Suite("Closed-Lid Privileged Helper Tests", .serialized)
struct ClosedLidPrivilegedHelperTests {
    private struct Harness {
        let root: URL
        let journal: URL
        let lock: URL
        let helper: URL
        let pmset: URL
        let stateFile: URL
        let logFile: URL
        let startedFile: URL
        let holdFile: URL
        let releaseFile: URL
        let failDisableFile: URL
        let ignoreDisableFile: URL
        let rawOutputFile: URL
    }

    private func makeHarness() throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupClosedLidHelperTests.\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let harness = Harness(
            root: root,
            journal: root.appendingPathComponent("state", isDirectory: true)
                .appendingPathComponent("recovery", isDirectory: false),
            lock: root.appendingPathComponent("lock"),
            helper: root.appendingPathComponent("closed-lid-helper"),
            pmset: root.appendingPathComponent("fake-pmset"),
            stateFile: root.appendingPathComponent("pmset-state"),
            logFile: root.appendingPathComponent("log"),
            startedFile: root.appendingPathComponent("started"),
            holdFile: root.appendingPathComponent("hold"),
            releaseFile: root.appendingPathComponent("release"),
            failDisableFile: root.appendingPathComponent("fail-disable"),
            ignoreDisableFile: root.appendingPathComponent("ignore-disable"),
            rawOutputFile: root.appendingPathComponent("raw-output")
        )
        let pmsetScript = #"""
        #!/bin/sh
        set -eu
        if [ "$1" = "-g" ] && [ "$#" -eq 1 ]; then
            if [ -f \#(quote(harness.rawOutputFile.path)) ]; then
                /bin/cat \#(quote(harness.rawOutputFile.path))
                exit 0
            fi
            VALUE=0
            if [ -f \#(quote(harness.stateFile.path)) ]; then VALUE=$(/bin/cat \#(quote(harness.stateFile.path))); fi
            /usr/bin/printf 'System-wide power settings:\n SleepDisabled\t\t%s\n' "$VALUE"
            exit 0
        fi
        if [ "$#" -ne 3 ] || [ "$1" != "-a" ] || [ "$2" != "disablesleep" ]; then exit 64; fi
        if [ "$3" = "1" ]; then
            /bin/echo apply >> \#(quote(harness.logFile.path))
            /usr/bin/printf '1' > \#(quote(harness.stateFile.path))
            if [ -f \#(quote(harness.holdFile.path)) ]; then
                : > \#(quote(harness.startedFile.path))
                while [ ! -f \#(quote(harness.releaseFile.path)) ]; do /bin/sleep 0.02; done
            fi
            exit 0
        fi
        if [ "$3" = "0" ]; then
            /bin/echo restore >> \#(quote(harness.logFile.path))
            if [ -f \#(quote(harness.failDisableFile.path)) ]; then
                /bin/echo 'pmset: failed to restore SleepDisabled' >&2
                exit 1
            fi
            if [ ! -f \#(quote(harness.ignoreDisableFile.path)) ]; then
                /usr/bin/printf '0' > \#(quote(harness.stateFile.path))
            fi
            exit 0
        fi
        exit 64
        """#
        try Data(pmsetScript.utf8).write(to: harness.pmset)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: harness.pmset.path)
        let helperScript = ClosedLidPrivilegedHelper.scriptSource(
            userID: 501,
            journalPath: harness.journal.path,
            lockPath: harness.lock.path,
            helperPath: harness.helper.path,
            pmsetPath: harness.pmset.path
        )
        try Data(helperScript.utf8).write(to: harness.helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: harness.helper.path)
        return harness
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func clean(_ harness: Harness) {
        try? FileManager.default.removeItem(at: harness.root)
    }

    private func writeJournal(_ harness: Harness) throws {
        let directory = harness.journal.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try Data("restore pending\n".utf8).write(to: harness.journal, options: .atomic)
    }

    private func setState(_ harness: Harness, _ disabled: Bool) throws {
        try Data((disabled ? "1" : "0").utf8).write(to: harness.stateFile, options: .atomic)
    }

    private var state: (Harness) throws -> Bool {
        { harness in
            guard FileManager.default.fileExists(atPath: harness.stateFile.path) else { return false }
            let value = try String(contentsOf: harness.stateFile, encoding: .utf8)
            return value.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        }
    }

    private var log: (Harness) throws -> [String] {
        { harness in
            guard FileManager.default.fileExists(atPath: harness.logFile.path) else { return [] }
            return try String(contentsOf: harness.logFile, encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }
    }

    private func makeHelperProcess(
        _ operation: ClosedLidPrivilegedHelper.Operation,
        on harness: Harness,
        userID: String = "501"
    )
        -> Process
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [harness.helper.path, operation.rawValue, userID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    private func run(
        _ operation: ClosedLidPrivilegedHelper.Operation,
        on harness: Harness,
        userID: String = "501"
    ) throws
        -> Int32
    {
        let process = makeHelperProcess(operation, on: harness, userID: userID)
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func waitForExit(_ process: Process, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return !process.isRunning
    }

    private func waitForFile(_ url: URL, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: url.path), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    @Test
    func `Apply refuses to write without a pending journal`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }

        #expect(try run(.apply, on: harness) == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try log(harness).isEmpty)
        #expect(try !state(harness))
    }

    @Test
    func `Journal-free restore probes never clear an existing sleep flag`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try setState(harness, false)

        #expect(try run(.restore, on: harness) == 0)
        #expect(try log(harness).isEmpty)

        try setState(harness, true)
        #expect(try run(.restore, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try log(harness).isEmpty, "A probe without a journal must not run pmset -a disablesleep 0")
        #expect(try state(harness), "The flag set by another tool must be left alone")
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))
    }

    @Test
    func `Apply and restore round-trip the flag and remove the journal under the lock`() async throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)

        let apply = makeHelperProcess(.apply, on: harness)
        try apply.run()
        #expect(await waitForExit(apply))
        #expect(apply.terminationStatus == 0)
        #expect(try state(harness))
        #expect(try log(harness) == ["apply"])
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))

        #expect(try run(.restore, on: harness) == 0)
        #expect(try !state(harness))
        #expect(try log(harness) == ["apply", "restore"])
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))

        #expect(try run(.restore, on: harness) == 0)
        #expect(try log(harness) == ["apply", "restore"])
    }

    @Test
    func `Failed or unconfirmed restores keep the journal`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)
        try setState(harness, true)
        try Data().write(to: harness.failDisableFile)

        #expect(try run(.restore, on: harness) != 0)
        #expect(try state(harness))
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))

        try FileManager.default.removeItem(at: harness.failDisableFile)
        try Data().write(to: harness.ignoreDisableFile)
        #expect(try run(.restore, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.restoreNotConfirmed.rawValue)
        #expect(try state(harness))
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))
    }

    @Test
    func `Unknown pmset output is refused; missing SleepDisabled in a fresh report means disabled`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)
        try Data("SleepDisabled maybe\n".utf8).write(to: harness.rawOutputFile)

        #expect(try run(.restore, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.sleepStateUnreadable.rawValue)
        #expect(try log(harness).isEmpty)
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))

        try Data("Currently in use:\n sleep 10 (prevented)\n".utf8).write(to: harness.rawOutputFile)
        #expect(try run(.restore, on: harness) == 0)
        #expect(try log(harness).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))
    }

    @Test
    func `Recovery waits for an in-flight helper holding the shared lock`() async throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)
        try Data().write(to: harness.holdFile)
        let apply = makeHelperProcess(.apply, on: harness)
        try apply.run()
        defer { if apply.isRunning { apply.terminate() } }
        try #require(await waitForFile(harness.startedFile), "The applying helper did not reach pmset")

        let restore = makeHelperProcess(.restore, on: harness)
        try restore.run()
        defer { if restore.isRunning { restore.terminate() } }
        try await Task.sleep(for: .milliseconds(180))
        #expect(restore.isRunning, "Recovery must wait for the lock held by the applying helper")
        #expect(try log(harness) == ["apply"])
        #expect(try state(harness))
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))

        try Data().write(to: harness.releaseFile)
        #expect(await waitForExit(apply))
        #expect(await waitForExit(restore))
        #expect(apply.terminationStatus == 0)
        #expect(restore.terminationStatus == 0)
        #expect(try !state(harness))
        #expect(try log(harness) == ["apply", "restore"])
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))
    }

    @Test
    func `An apply that starts after the journal is gone leaves sleep untouched`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)
        try setState(harness, true)
        #expect(try run(.restore, on: harness) == 0)
        #expect(try !state(harness))
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))

        #expect(try run(.apply, on: harness) == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try !state(harness))
        #expect(try log(harness) == ["restore"])
    }

    @Test
    func `Begin creates the root-side state directory and journal before apply`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))

        #expect(try run(.begin, on: harness) == 0)
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))
        let attributes = try FileManager.default.attributesOfItem(
            atPath: harness.journal.deletingLastPathComponent().path
        )
        #expect(attributes[.posixPermissions] as? Int == 0o755)
        #expect(try run(.apply, on: harness) == 0)
        #expect(try state(harness))
        #expect(try log(harness) == ["apply"])
    }

    @Test
    func `A helper only accepts the UID embedded in that user's script`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }

        #expect(try run(.begin, on: harness, userID: "502")
            == ClosedLidPrivilegedHelper.ExitCode.invalidInvocation.rawValue)
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))
        #expect(try run(.apply, on: harness, userID: "502")
            == ClosedLidPrivilegedHelper.ExitCode.invalidInvocation.rawValue)
        #expect(try log(harness).isEmpty)
        #expect(try !state(harness))
    }

    @Test
    func `A symlinked state parent cannot redirect helper journal creation or deletion`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let victim = harness.root.appendingPathComponent("unrelated", isDirectory: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        let victimFile = victim.appendingPathComponent("recovery")
        try Data("unrelated file".utf8).write(to: victimFile)
        try FileManager.default.createSymbolicLink(
            at: harness.journal.deletingLastPathComponent(), withDestinationURL: victim
        )
        try setState(harness, false)

        #expect(try run(.restore, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try String(contentsOf: victimFile, encoding: .utf8) == "unrelated file")
        #expect(try run(.begin, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try String(contentsOf: victimFile, encoding: .utf8) == "unrelated file")
    }

    @Test
    func `Helper, rule and state paths are distinct per UID and outside the user's home`() {
        let firstHelper = ClosedLidPrivilegedHelper.helperPath(forUser: 501)
        let secondHelper = ClosedLidPrivilegedHelper.helperPath(forUser: 502)
        #expect(firstHelper != secondHelper)
        #expect(firstHelper.hasSuffix("-501"))
        #expect(secondHelper.hasSuffix("-502"))
        #expect(ClosedLidPrivilegedHelper.stateDirectory(forUser: 501)
            != ClosedLidPrivilegedHelper.stateDirectory(forUser: 502))
        #expect(ClosedLidPrivilegedHelper.recoveryJournal(forUser: 501).path
            .hasPrefix("/Library/PrivilegedHelperTools/"))
        #expect(!ClosedLidPrivilegedHelper.recoveryJournal(forUser: 501).path.contains(NSHomeDirectory()))

        let firstRule = ClosedLidSleepManager.sudoersRule(userID: 501)
        let secondRule = ClosedLidSleepManager.sudoersRule(userID: 502)
        #expect(firstRule.contains(firstHelper))
        #expect(!firstRule.contains(secondHelper))
        #expect(secondRule.contains(secondHelper))
        #expect(!secondRule.contains(firstHelper))
    }
}
