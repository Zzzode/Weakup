import Foundation
import Testing
@testable import WeakupCore

@Suite("Closed-Lid Privileged Helper Tests", .serialized)
struct ClosedLidPrivilegedHelperTests {
    private final class SimulatedPMSet: @unchecked Sendable {
        private let lock = NSLock()
        private var _disabled = false
        private var _writes: [String] = []

        var failEnable = false
        var failDisable = false
        var ignoreEnable = false
        var ignoreDisable = false

        var disabled: Bool { lock.withLock { _disabled } }
        var writes: [String] { lock.withLock { _writes } }

        func setDisabled(_ disabled: Bool) {
            lock.withLock { _disabled = disabled }
        }

        func run(_ executable: String, _ arguments: [String]) throws -> ShellCommandResult {
            guard executable == "/usr/bin/pmset" else {
                return ShellCommandResult(exitCode: 127, stdout: "", stderr: "unexpected executable")
            }
            guard arguments == ["-g"] || arguments.first == "-a" else {
                return ShellCommandResult(exitCode: 127, stdout: "", stderr: "unexpected pmset arguments")
            }
            lock.lock()
            if arguments == ["-g"] {
                let output = "System-wide power settings:\n SleepDisabled\t\t\(_disabled ? 1 : 0)\n"
                lock.unlock()
                return ShellCommandResult(exitCode: 0, stdout: output, stderr: "")
            }
            if arguments.last == "1" {
                _writes.append("apply")
                if failEnable {
                    lock.unlock()
                    return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to enable")
                }
                if !ignoreEnable { _disabled = true }
            } else {
                _writes.append("restore")
                if failDisable {
                    lock.unlock()
                    return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to restore")
                }
                if !ignoreDisable { _disabled = false }
            }
            lock.unlock()
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private struct Harness: @unchecked Sendable {
        let directory: URL
        let journal: URL
        let lock: URL
        let state: SimulatedPMSet
    }

    private func makeHarness() throws -> Harness {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupClosedLidHelperTests.\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return Harness(
            directory: directory,
            journal: directory.appendingPathComponent("recovery"),
            lock: directory.appendingPathComponent("lock"),
            state: SimulatedPMSet()
        )
    }

    private func clean(_ harness: Harness) {
        try? FileManager.default.removeItem(at: harness.directory)
    }

    private func writeJournal(_ harness: Harness) throws {
        try Data("restore pending\n".utf8).write(to: harness.journal, options: .atomic)
    }

    private func run(
        _ operation: ClosedLidPrivilegedHelper.Operation,
        _ harness: Harness,
        execute: @escaping ClosedLidPrivilegedHelper.CommandRunner
    ) -> Int32 {
        ClosedLidPrivilegedHelper.run(
            operation: operation,
            journalURL: harness.journal,
            lockURL: harness.lock,
            execute: execute,
            stdout: { _ in },
            stderr: { _ in }
        )
    }

    @Test("Apply refuses to write without a pending journal and does not invoke pmset")
    func applyRequiresPendingRequest() throws {
        let harness = try makeHarness()
        defer { clean(harness) }

        let status = run(.apply, harness) { executable, arguments in
            try harness.state.run(executable, arguments)
        }

        #expect(status == ClosedLidPrivilegedHelper.ExitCode.noPendingIntent.rawValue)
        #expect(harness.state.writes.isEmpty)
        #expect(!harness.state.disabled)
    }

    @Test("Restore clears the journal under the lock and is a no-op when the flag is already clear")
    func restoreAlreadyClearRemovesJournal() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)

        let status = run(.restore, harness) { executable, arguments in
            try harness.state.run(executable, arguments)
        }

        #expect(status == 0)
        #expect(harness.state.writes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))
    }

    @Test("Apply and restore round-trip the flag and remove the journal")
    func applyThenRestore() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)
        let executor: ClosedLidPrivilegedHelper.CommandRunner = { executable, arguments in
            try harness.state.run(executable, arguments)
        }

        #expect(run(.apply, harness, execute: executor) == 0)
        #expect(harness.state.disabled)
        #expect(harness.state.writes == ["apply"])
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))

        #expect(run(.restore, harness, execute: executor) == 0)
        #expect(!harness.state.disabled)
        #expect(harness.state.writes == ["apply", "restore"])
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))

        // A repeated recovery with no journal is harmless and performs no write.
        #expect(run(.restore, harness, execute: executor) == 0)
        #expect(harness.state.writes == ["apply", "restore"])
    }

    @Test("A failed restore or unconfirmed read-back keeps the recovery journal")
    func failedRestoreKeepsJournal() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let executor: ClosedLidPrivilegedHelper.CommandRunner = { executable, arguments in
            try harness.state.run(executable, arguments)
        }
        try writeJournal(harness)
        harness.state.setDisabled(true)
        harness.state.failDisable = true

        #expect(run(.restore, harness, execute: executor) != 0)
        #expect(harness.state.disabled)
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))

        harness.state.failDisable = false
        harness.state.ignoreDisable = true
        #expect(run(.restore, harness, execute: executor)
            == ClosedLidPrivilegedHelper.ExitCode.restoreNotConfirmed.rawValue)
        #expect(harness.state.disabled)
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))
    }

    @Test("A pending apply waits for a surviving helper lock before recovery can run")
    func recoveryWaitsForInFlightApply() async throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)
        let gate = DispatchSemaphore(value: 0)
        let started = Flag()
        let executor: ClosedLidPrivilegedHelper.CommandRunner = { executable, arguments in
            if arguments.first == "-a" {
                started.signal()
                _ = gate.wait(timeout: .now() + 5)
            }
            return try harness.state.run(executable, arguments)
        }

        let apply = Task.detached {
            run(.apply, harness, execute: executor)
        }
        #expect(await started.wait(timeout: 2))
        let recovery = Task.detached {
            run(.restore, harness, execute: executor)
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(harness.state.writes.isEmpty, "Recovery must wait for the lock held by the applying helper")
        #expect(FileManager.default.fileExists(atPath: harness.journal.path))

        gate.signal()
        #expect(await apply.value == 0)
        #expect(await recovery.value == 0)
        #expect(!harness.state.disabled)
        #expect(harness.state.writes == ["apply", "restore"])
        #expect(!FileManager.default.fileExists(atPath: harness.journal.path))
    }

    @Test("A helper process observes the same file lock as another process")
    func lockIsSharedAcrossProcesses() async throws {
        let perl = "/usr/bin/perl"
        try #require(FileManager.default.isExecutableFile(atPath: perl))
        let harness = try makeHarness()
        defer { clean(harness) }
        try writeJournal(harness)
        try Data().write(to: harness.lock)
        let ready = harness.directory.appendingPathComponent("ready")
        let script = """
        use Fcntl qw(:flock);
        sysopen(my $fh, $ARGV[0], 2) or die "open: $!";
        flock($fh, LOCK_EX) or die "lock: $!";
        open(my $ready, ">", $ARGV[1]) or die "ready: $!";
        close $ready;
        sleep 30;
        """
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: perl)
        holder.arguments = ["-e", script, harness.lock.path, ready.path]
        holder.standardInput = FileHandle.nullDevice
        holder.standardOutput = FileHandle.nullDevice
        holder.standardError = FileHandle.nullDevice
        try holder.run()
        defer {
            if holder.isRunning { holder.terminate() }
        }
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(FileManager.default.fileExists(atPath: ready.path), "The external lock holder did not start")

        let state = harness.state
        let apply = Task.detached {
            run(.apply, harness) { executable, arguments in
                try state.run(executable, arguments)
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(state.writes.isEmpty, "The helper must block behind the other process's lock")
        holder.terminate()
        #expect(await apply.value == 0)
        #expect(state.disabled)
    }
}

/// A small sendable one-shot flag used to synchronize helper tests.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false

    func signal() {
        lock.withLock {
            guard !signaled else { return }
            signaled = true
        }
    }

    func wait(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if lock.withLock({ signaled }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return lock.withLock { signaled }
    }
}
