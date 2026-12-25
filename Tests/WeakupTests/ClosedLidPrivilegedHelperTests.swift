import Darwin
import Foundation
import Testing
@testable import WeakupCore

@Suite("Closed-Lid Privileged Helper Tests", .serialized)
struct ClosedLidPrivilegedHelperTests {
    private let defaultSessionToken = "test-session-token-0001"

    private struct Harness {
        let root: URL
        let journal: URL
        let owner: URL
        let lock: URL
        let helper: URL
        let pmset: URL
        let stateFile: URL
        let logFile: URL
        let startedFile: URL
        let holdFile: URL
        let releaseFile: URL
        let failEnableFile: URL
        let failEnableAfterWriteFile: URL
        let ignoreEnableFile: URL
        let failDisableFile: URL
        let ignoreDisableFile: URL
        let rawOutputFile: URL
        let bootFile: URL
        let liveToken: URL
    }

    private func makeHarness() throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupClosedLidHelperTests.\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let stateDirectory = root.appendingPathComponent("state", isDirectory: true)
        let sessions = stateDirectory.appendingPathComponent("sessions", isDirectory: true)
        let harness = Harness(
            root: root,
            journal: sessions.appendingPathComponent("501"),
            owner: stateDirectory.appendingPathComponent("owner"),
            lock: root.appendingPathComponent("lock"),
            helper: root.appendingPathComponent("closed-lid-helper-501"),
            pmset: root.appendingPathComponent("fake-pmset"),
            stateFile: root.appendingPathComponent("pmset-state"),
            logFile: root.appendingPathComponent("log"),
            startedFile: root.appendingPathComponent("started"),
            holdFile: root.appendingPathComponent("hold"),
            releaseFile: root.appendingPathComponent("release"),
            failEnableFile: root.appendingPathComponent("fail-enable"),
            failEnableAfterWriteFile: root.appendingPathComponent("fail-enable-after-write"),
            ignoreEnableFile: root.appendingPathComponent("ignore-enable"),
            failDisableFile: root.appendingPathComponent("fail-disable"),
            ignoreDisableFile: root.appendingPathComponent("ignore-disable"),
            rawOutputFile: root.appendingPathComponent("raw-output"),
            bootFile: root.appendingPathComponent("boot-id"),
            liveToken: root.appendingPathComponent("instance-token-501")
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
            if [ -f \#(quote(harness.failEnableFile.path)) ]; then
                /bin/echo 'pmset: failed to set SleepDisabled' >&2
                exit 1
            fi
            /usr/bin/printf '1' > \#(quote(harness.stateFile.path))
            if [ -f \#(quote(harness.failEnableAfterWriteFile.path)) ]; then
                /bin/echo 'pmset: failed after setting SleepDisabled' >&2
                exit 1
            fi
            if [ -f \#(quote(harness.ignoreEnableFile.path)) ]; then
                /usr/bin/printf '0' > \#(quote(harness.stateFile.path))
                exit 0
            fi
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
        try Data("boot-1\n".utf8).write(to: harness.bootFile)
        try installHelper(harness, userID: 501)
        return harness
    }

    private func installHelper(_ harness: Harness, userID: UInt32) throws {
        let journal = harness.journal.deletingLastPathComponent().appendingPathComponent(String(userID))
        let helper = harness.helper.deletingLastPathComponent()
            .appendingPathComponent("closed-lid-helper-\(userID)")
        let helperScript = ClosedLidPrivilegedHelper.scriptSource(
            userID: userID,
            journalPath: journal.path,
            lockPath: harness.lock.path,
            helperPath: helper.path,
            pmsetPath: harness.pmset.path,
            bootIdentityCommand: "/bin/cat \(quote(harness.bootFile.path))",
            liveTokenPath: liveTokenPath(harness, userID: userID).path
        )
        try Data(helperScript.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
    }

    private func helperPath(_ harness: Harness, userID: UInt32) -> URL {
        harness.helper.deletingLastPathComponent().appendingPathComponent("closed-lid-helper-\(userID)")
    }

    private func liveTokenPath(_ harness: Harness, userID: UInt32 = 501) -> URL {
        harness.liveToken.deletingLastPathComponent().appendingPathComponent("instance-token-\(userID)")
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func clean(_ harness: Harness) {
        try? FileManager.default.removeItem(at: harness.root)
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

    private func leaseStatus(_ harness: Harness, userID: UInt32 = 501) throws -> String? {
        let url = harness.journal.deletingLastPathComponent().appendingPathComponent(String(userID))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let contents = try String(contentsOf: url, encoding: .utf8)
        return contents.split(separator: "\n", omittingEmptySubsequences: false)
            .first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func leaseToken(_ harness: Harness, userID: UInt32 = 501) throws -> String? {
        let url = harness.journal.deletingLastPathComponent().appendingPathComponent(String(userID))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2 else { return nil }
        return String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func currentToken(_ harness: Harness, userID: UInt32 = 501) throws -> String? {
        let url = harness.journal.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("current-token-\(userID)")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeHelperProcess(
        _ operation: ClosedLidPrivilegedHelper.Operation,
        on harness: Harness,
        userID: UInt32 = 501,
        argumentUserID: UInt32? = nil
    )
        -> Process
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            helperPath(harness, userID: userID).path,
            operation.rawValue,
            String(argumentUserID ?? userID)
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    private func run(
        _ operation: ClosedLidPrivilegedHelper.Operation,
        on harness: Harness,
        userID: UInt32 = 501,
        argumentUserID: UInt32? = nil,
        token: String? = nil,
        autoRegister: Bool = true,
        setsLiveToken: Bool = true
    ) throws
        -> Int32
    {
        let resolvedToken = token ?? defaultSessionToken
        if operation == .register, setsLiveToken {
            try setLiveToken(harness, token: resolvedToken, userID: userID)
        }
        if autoRegister, operation == .begin || operation == .acquire || operation == .release {
            if try currentToken(harness, userID: userID) != resolvedToken {
                if setsLiveToken { try setLiveToken(harness, token: resolvedToken, userID: userID) }
                let registered = try run(
                    .register,
                    on: harness,
                    userID: userID,
                    argumentUserID: argumentUserID,
                    token: resolvedToken,
                    autoRegister: false,
                    setsLiveToken: false
                )
                if registered != 0 { return registered }
            }
        }
        let process = makeHelperProcess(
            operation, on: harness, userID: userID, argumentUserID: argumentUserID
        )
        try launch(process, token: operation == .probe ? nil : resolvedToken)
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func setLiveToken(_ harness: Harness, token: String, userID: UInt32 = 501) throws {
        try Data((token + "\n").utf8).write(to: liveTokenPath(harness, userID: userID), options: .atomic)
    }

    private func launch(_ process: Process, token: String?) throws {
        if let token {
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            try? pipe.fileHandleForWriting.write(contentsOf: Data((token + "\n").utf8))
            try? pipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }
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
    func `Acquire requires the intent from begin, then claims and confirms the flag`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }

        #expect(try run(.acquire, on: harness) == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try log(harness).isEmpty)
        #expect(try !state(harness))
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))

        #expect(try run(.begin, on: harness) == 0)
        #expect(try leaseStatus(harness) == "intent")
        #expect(try run(.acquire, on: harness) == 0)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))
        #expect(try log(harness) == ["apply"])
        let attributes = try FileManager.default.attributesOfItem(
            atPath: harness.journal.deletingLastPathComponent().path
        )
        #expect(attributes[.posixPermissions] as? Int == 0o755)

        // A repeated begin must not downgrade an already active session.
        #expect(try run(.begin, on: harness) == 0)
        #expect(try leaseStatus(harness) == "active")
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
        #expect(try log(harness) == ["apply", "restore"])
    }

    @Test
    func `A failed repeated acquire leaves the existing active record intact`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        let sessions = harness.journal.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sessions.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sessions.path) }

        #expect(try run(.acquire, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sessions.path)
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
    }

    @Test
    func `Unreadable state records abort instead of discarding active recovery state`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try installHelper(harness, userID: 502)
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        #expect(try run(.begin, on: harness, userID: 502) == 0)
        #expect(try run(.acquire, on: harness, userID: 502) == 0)
        let first = harness.journal
        let second = harness.journal.deletingLastPathComponent().appendingPathComponent("502")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: first.path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: second.path)
        defer {
            for url in [first, second, harness.bootFile] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }

        #expect(try run(.begin, on: harness) == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try run(.release, on: harness) == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try state(harness))
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        for url in [first, second] {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        #expect(try leaseStatus(harness) == "active")
        #expect(try leaseStatus(harness, userID: 502) == "active")

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: harness.bootFile.path)
        #expect(try run(.release, on: harness) == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try state(harness))
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: harness.bootFile.path)

        #expect(try run(.release, on: harness) == 0)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(try leaseStatus(harness, userID: 502) == "active")
        #expect(try run(.release, on: harness, userID: 502) == 0)
        #expect(try !state(harness))
    }

    @Test
    func `An externally enabled flag is not claimed, and an intent-only release leaves it alone`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try setState(harness, true)

        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.flagNotOwned.rawValue)
        #expect(try leaseStatus(harness) == nil, "The intent is cleared when ownership is not acquired")
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
        #expect(try log(harness).isEmpty)
        #expect(try state(harness))

        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.release, on: harness) == 0)
        #expect(try leaseStatus(harness) == nil)
        #expect(try log(harness).isEmpty)
        #expect(try state(harness), "An intent-only release must not clear an external flag")
    }

    @Test
    func `Two users share one owned flag until the last active session releases it`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try installHelper(harness, userID: 502)

        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        #expect(try run(.begin, on: harness, userID: 502) == 0)
        #expect(try run(.acquire, on: harness, userID: 502) == 0)
        #expect(try log(harness) == ["apply"], "The second session joins without writing pmset")
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(try leaseStatus(harness, userID: 502) == "active")

        #expect(try run(.release, on: harness) == 0)
        #expect(try state(harness), "The first session stopping must not clear the second user's need")
        #expect(try leaseStatus(harness) == nil)
        #expect(try leaseStatus(harness, userID: 502) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))
        #expect(try log(harness) == ["apply"])

        #expect(try run(.release, on: harness, userID: 502) == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness, userID: 502) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
        #expect(try log(harness) == ["apply", "restore"])
        #expect(try run(.release, on: harness, userID: 502) == 0)
        #expect(try log(harness) == ["apply", "restore"])
    }

    @Test
    func `A delayed operation from an old session generation cannot affect its replacement`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let oldToken = "1000000000000000-old-session-token"
        let newToken = "2000000000000000-new-session-token"

        #expect(try run(.begin, on: harness, token: oldToken) == 0)
        #expect(try run(.acquire, on: harness, token: oldToken) == 0)
        #expect(try leaseToken(harness) == oldToken)
        #expect(try run(.release, on: harness, token: oldToken) == 0)
        #expect(try !state(harness))

        #expect(try run(.begin, on: harness, token: newToken) == 0)
        #expect(try run(.acquire, on: harness, token: newToken) == 0)
        #expect(try leaseToken(harness) == newToken)

        #expect(try run(.release, on: harness, token: oldToken, autoRegister: false) == 0)
        #expect(try run(.begin, on: harness, token: oldToken, autoRegister: false)
            == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try run(.acquire, on: harness, token: oldToken, autoRegister: false)
            == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(try leaseToken(harness) == newToken)

        #expect(try run(.release, on: harness, token: newToken) == 0)
        #expect(try !state(harness))
    }

    @Test
    func `A retired generation begin is fenced before and after replacement registration`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let oldToken = "1000000000000000-old-session-token"
        let newToken = "2000000000000000-new-session-token"

        // Ordering 1: the old begin wins the race before the replacement registers.
        #expect(try run(.begin, on: harness, token: oldToken) == 0)
        #expect(try currentToken(harness) == oldToken)
        #expect(try run(.register, on: harness, token: newToken) == 0)
        #expect(try currentToken(harness) == newToken)
        #expect(try run(.begin, on: harness, token: newToken, autoRegister: false)
            == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try run(.release, on: harness, token: oldToken, autoRegister: false) == 0)
        #expect(try run(.begin, on: harness, token: newToken, autoRegister: false) == 0)
        #expect(try leaseToken(harness) == newToken)

        // Ordering 2: the old begin arrives after the replacement registered.
        #expect(try run(.begin, on: harness, token: oldToken, autoRegister: false)
            == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try leaseStatus(harness) == "intent")
        #expect(try leaseToken(harness) == newToken)
        #expect(try run(.release, on: harness, token: newToken, autoRegister: false) == 0)
    }

    @Test
    func `Registration follows the live app token rather than clock or lexical order`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let oldToken = "zzzz-old-session-token-0001"
        let newToken = "aaaa-new-session-token-0002"
        #expect(try run(.begin, on: harness, token: oldToken) == 0)
        #expect(try run(.release, on: harness, token: oldToken) == 0)

        // The new app overwrote the live token file with a lexically smaller
        // token (for example after a backwards clock adjustment).
        try setLiveToken(harness, token: newToken)
        #expect(try run(
            .register, on: harness, token: newToken, autoRegister: false, setsLiveToken: false
        ) == 0)
        #expect(try currentToken(harness) == newToken)

        #expect(try run(
            .register, on: harness, token: oldToken, autoRegister: false, setsLiveToken: false
        ) == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try currentToken(harness) == newToken)
        #expect(try run(.begin, on: harness, token: newToken, autoRegister: false) == 0)
        #expect(try leaseToken(harness) == newToken)
        #expect(try run(.release, on: harness, token: newToken, autoRegister: false) == 0)
    }

    @Test
    func `A truncated current-token record is replaced without blocking recovery`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let oldToken = "1000000000000000-old-session-token"
        let newToken = "2000000000000000-new-session-token"
        #expect(try run(.begin, on: harness, token: oldToken) == 0)
        #expect(try run(.acquire, on: harness, token: oldToken) == 0)
        let currentFile = harness.journal.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("current-token-501")
        try Data().write(to: currentFile)

        try setLiveToken(harness, token: newToken)
        #expect(try run(
            .register, on: harness, token: newToken, autoRegister: false, setsLiveToken: false
        ) == 0)
        #expect(try currentToken(harness) == newToken)
        #expect(try run(.release, on: harness, token: oldToken, autoRegister: false) == 0)
        #expect(try !state(harness))
    }

    @Test
    func `Live-token registration rejects a FIFO and caps a huge first line`() async throws {
        let harness = try makeHarness()
        defer { clean(harness) }

        try #require(mkfifo(harness.liveToken.path, 0o600) == 0)
        let fifoProcess = makeHelperProcess(.register, on: harness)
        try launch(fifoProcess, token: defaultSessionToken)
        let fifoFinished = await waitForExit(fifoProcess, timeout: 1)
        if fifoProcess.isRunning { fifoProcess.terminate() }
        #expect(fifoFinished, "Opening a FIFO must not block registration")
        if fifoFinished { #expect(fifoProcess.terminationStatus == 66) }
        try FileManager.default.removeItem(at: harness.liveToken)

        let huge = Data(repeating: 0x61, count: 1_000_000) + Data([0x0A])
        try huge.write(to: harness.liveToken)
        let hugeProcess = makeHelperProcess(.register, on: harness)
        try launch(hugeProcess, token: defaultSessionToken)
        let hugeFinished = await waitForExit(hugeProcess, timeout: 1)
        if hugeProcess.isRunning { hugeProcess.terminate() }
        #expect(hugeFinished, "A huge live-token line must be read with a bound")
        if hugeFinished { #expect(hugeProcess.terminationStatus == 66) }
    }

    @Test
    func `A symlinked live-token path is rejected without creating its target`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        let target = harness.root.appendingPathComponent("created-through-symlink")
        try FileManager.default.removeItem(at: harness.liveToken)
        try FileManager.default.createSymbolicLink(at: harness.liveToken, withDestinationURL: target)

        #expect(try run(
            .register, on: harness, token: defaultSessionToken, autoRegister: false, setsLiveToken: false
        ) == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try currentToken(harness) == defaultSessionToken)
    }

    @Test
    func `A persistent lock creation failure exits 69 within a bounded time`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        #expect(FileManager.default.fileExists(atPath: harness.lock.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: harness.lock.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: harness.lock.path)
        }

        let started = Date()
        #expect(try run(.release, on: harness) == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: harness.lock.path)
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
    }

    @Test
    func `A leftover lock file with a dead PID does not block or get deleted`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data("999999\n".utf8).write(to: harness.lock)

        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
        #expect(FileManager.default.fileExists(atPath: harness.lock.path))
        #expect(try String(contentsOf: harness.lock, encoding: .utf8) == "999999\n")
    }

    @Test
    func `A failed current-token replacement preserves the previous record`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let oldToken = "1000000000000000-old-session-token"
        let newToken = "2000000000000000-new-session-token"
        #expect(try run(.begin, on: harness, token: oldToken) == 0)
        let stateDirectory = harness.journal.deletingLastPathComponent().deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stateDirectory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stateDirectory.path)
        }

        try setLiveToken(harness, token: newToken)
        #expect(try run(
            .register, on: harness, token: newToken, autoRegister: false, setsLiveToken: false
        ) == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try currentToken(harness) == oldToken)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stateDirectory.path)
        #expect(try run(
            .register, on: harness, token: newToken, autoRegister: false, setsLiveToken: false
        ) == 0)
        #expect(try currentToken(harness) == newToken)
    }

    @Test
    func `Failed enable rolls back its claim; failed release keeps the session for retry`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data().write(to: harness.failEnableFile)
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) != 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.removeItem(at: harness.failEnableFile)
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        try Data().write(to: harness.failDisableFile)
        #expect(try run(.release, on: harness) != 0)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.removeItem(at: harness.failDisableFile)
        try Data().write(to: harness.ignoreDisableFile)
        #expect(try run(.release, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.restoreNotConfirmed.rawValue)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.removeItem(at: harness.ignoreDisableFile)
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
    }

    @Test
    func `An enable that fails after changing the flag keeps ownership for recovery`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        try Data().write(to: harness.failEnableAfterWriteFile)

        #expect(try run(.acquire, on: harness) != 0)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.removeItem(at: harness.failEnableAfterWriteFile)
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
    }

    @Test
    func `An enable whose read-back is not confirmed rolls back only after confirming disabled`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data().write(to: harness.ignoreEnableFile)
        #expect(try run(.begin, on: harness) == 0)

        #expect(try run(.acquire, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.enableNotConfirmed.rawValue)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
    }

    @Test
    func `Unknown pmset output is refused without claiming or clearing a flag`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data("SleepDisabled maybe\n".utf8).write(to: harness.rawOutputFile)
        #expect(try run(.begin, on: harness) == 0)

        #expect(try run(.acquire, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.sleepStateUnreadable.rawValue)
        #expect(try log(harness).isEmpty)
        #expect(try leaseStatus(harness) == "intent")
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.removeItem(at: harness.rawOutputFile)
        #expect(try run(.acquire, on: harness) == 0)
        try Data("SleepDisabled maybe\n".utf8).write(to: harness.rawOutputFile)
        #expect(try run(.release, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.sleepStateUnreadable.rawValue)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        try FileManager.default.removeItem(at: harness.rawOutputFile)
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
    }

    @Test
    func `An open stdin pipe does not hold the shared lock while the token is awaited`() async throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        let blocked = makeHelperProcess(.release, on: harness)
        let pipe = Pipe()
        blocked.standardInput = pipe
        try blocked.run()
        defer {
            if blocked.isRunning { blocked.terminate() }
            try? pipe.fileHandleForWriting.close()
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(blocked.isRunning)

        let normal = makeHelperProcess(.release, on: harness)
        try launch(normal, token: defaultSessionToken)
        #expect(await waitForExit(normal, timeout: 1))
        #expect(normal.terminationStatus == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(blocked.isRunning, "The incomplete reader should still be awaiting its token")

        let script = ClosedLidPrivilegedHelper.scriptSource(
            userID: 501, journalPath: harness.journal.path, helperPath: harness.helper.path
        )
        #expect(!script.contains("/usr/bin/lockf"))
        #expect(!script.contains("/usr/bin/shlock"))
        #expect(script.contains("flock"))
    }

    @Test
    func `Recovery waits for an in-flight helper holding the shared lock`() async throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        try Data().write(to: harness.holdFile)
        let acquire = makeHelperProcess(.acquire, on: harness)
        try launch(acquire, token: defaultSessionToken)
        defer { if acquire.isRunning { acquire.terminate() } }
        try #require(await waitForFile(harness.startedFile), "The acquiring helper did not reach pmset")

        let release = makeHelperProcess(.release, on: harness)
        try launch(release, token: defaultSessionToken)
        defer { if release.isRunning { release.terminate() } }
        try await Task.sleep(for: .milliseconds(180))
        #expect(release.isRunning, "Recovery must wait for the lock held by the acquiring helper")
        #expect(try log(harness) == ["apply"])
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        try Data().write(to: harness.releaseFile)
        #expect(await waitForExit(acquire))
        #expect(await waitForExit(release))
        #expect(acquire.terminationStatus == 0)
        #expect(release.terminationStatus == 0)
        #expect(try !state(harness))
        #expect(try log(harness) == ["apply", "restore"])
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
    }

    @Test
    func `An acquire that starts after its intent was released is rejected`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.release, on: harness) == 0)
        #expect(try leaseStatus(harness) == nil)
        #expect(try run(.acquire, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(try !state(harness))
        #expect(try log(harness).isEmpty)
    }

    @Test
    func `A helper only accepts the UID embedded in that user's script`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }

        #expect(try run(.begin, on: harness, argumentUserID: 502)
            == ClosedLidPrivilegedHelper.ExitCode.invalidInvocation.rawValue)
        #expect(try leaseStatus(harness) == nil)
        #expect(try run(.acquire, on: harness, argumentUserID: 502)
            == ClosedLidPrivilegedHelper.ExitCode.invalidInvocation.rawValue)
        #expect(try log(harness).isEmpty)
        #expect(try !state(harness))
    }

    @Test
    func `The authorization probe is read-only and still enforces the embedded UID`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let stateDirectory = harness.journal.deletingLastPathComponent().deletingLastPathComponent()

        #expect(try run(.probe, on: harness) == 0)
        #expect(!FileManager.default.fileExists(atPath: stateDirectory.path))
        #expect(try log(harness).isEmpty)
        #expect(try !state(harness))
        #expect(try run(.probe, on: harness, argumentUserID: 502)
            == ClosedLidPrivilegedHelper.ExitCode.invalidInvocation.rawValue)
    }

    @Test
    func `A symlinked state parent cannot redirect helper state writes or cleanup`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let victim = harness.root.appendingPathComponent("unrelated", isDirectory: true)
        let victimSessions = victim.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: victimSessions, withIntermediateDirectories: true)
        let victimFile = victimSessions.appendingPathComponent("501")
        try Data("active\n".utf8).write(to: victimFile)
        let victimOwner = victim.appendingPathComponent("owner")
        try Data().write(to: victimOwner)
        try FileManager.default.createSymbolicLink(
            at: harness.journal.deletingLastPathComponent().deletingLastPathComponent(),
            withDestinationURL: victim
        )
        try setState(harness, true)

        #expect(try run(.release, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try run(.begin, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try run(.acquire, on: harness)
            == ClosedLidPrivilegedHelper.ExitCode.journalCleanupFailed.rawValue)
        #expect(try String(contentsOf: victimFile, encoding: .utf8) == "active\n")
        #expect(FileManager.default.fileExists(atPath: victimOwner.path))
        #expect(try state(harness))
    }

    @Test
    func `A boot identity change expires previous-boot sessions before counting active users`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try installHelper(harness, userID: 502)
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        // A reboot clears SleepDisabled and changes the boot identity while
        // UID 501's persistent session record is still on disk.
        try setState(harness, false)
        try Data("boot-2\n".utf8).write(to: harness.bootFile)
        #expect(try run(.begin, on: harness, userID: 502) == 0)
        #expect(try run(.acquire, on: harness, userID: 502) == 0)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(try leaseStatus(harness, userID: 502) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))

        #expect(try run(.release, on: harness, userID: 502) == 0)
        #expect(try !state(harness), "The final release must not be blocked by a previous-boot session")
        #expect(try leaseStatus(harness, userID: 502) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
        #expect(try log(harness) == ["apply", "apply", "restore"])
    }

    @Test
    func `A reboot that preserves SleepDisabled restores owned state before expiring sessions`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        #expect(try state(harness))
        try Data("boot-2\n".utf8).write(to: harness.bootFile)

        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness), "A reboot must not discard Weakup ownership while SleepDisabled persists")
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
        #expect(try log(harness) == ["apply", "restore"])
    }

    @Test
    func `A failed reboot restore retains ownership and session evidence for retry`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        #expect(try run(.begin, on: harness) == 0)
        #expect(try run(.acquire, on: harness) == 0)
        try Data("boot-2\n".utf8).write(to: harness.bootFile)
        try Data().write(to: harness.failDisableFile)

        #expect(try run(.release, on: harness) != 0)
        #expect(try state(harness))
        #expect(try leaseStatus(harness) == "active")
        #expect(FileManager.default.fileExists(atPath: harness.owner.path))
        let stateBoot = harness.journal.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("boot")
        #expect(try String(contentsOf: stateBoot, encoding: .utf8) == "boot-1\n")

        try FileManager.default.removeItem(at: harness.failDisableFile)
        #expect(try run(.release, on: harness) == 0)
        #expect(try !state(harness))
        #expect(try leaseStatus(harness) == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.owner.path))
    }

    @Test
    func `Helper, rule and session paths are distinct per UID and state is outside the user's home`() {
        let firstHelper = ClosedLidPrivilegedHelper.helperPath(forUser: 501)
        let secondHelper = ClosedLidPrivilegedHelper.helperPath(forUser: 502)
        #expect(firstHelper != secondHelper)
        #expect(firstHelper.hasSuffix("-501"))
        #expect(secondHelper.hasSuffix("-502"))
        #expect(ClosedLidPrivilegedHelper.recoveryJournal(forUser: 501).path
            != ClosedLidPrivilegedHelper.recoveryJournal(forUser: 502).path)
        #expect(ClosedLidPrivilegedHelper.stateDirectory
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
