import Darwin
import Foundation

/// The live `pmset` sleep setting. `pmset` omits the flag when it has its
/// default value, so a missing flag is handled separately from unreadable
/// output.
public enum SleepDisabledState: Equatable, Sendable {
    case enabled
    case disabled
    case unknown
}

/// The narrow root-only side of closed-lid sleep prevention.
///
/// The app itself may be terminated while a privileged command is still
/// running. This helper owns an inter-process lock around every `pmset` write
/// and the recovery journal, so a later launch cannot declare the system
/// restored while an earlier command can still raise the flag.
public enum ClosedLidPrivilegedHelper {
    /// The installed helper executable. It is a root-owned copy of the app
    /// binary, which enters helper mode before starting AppKit.
    public static let executablePath = "/Library/PrivilegedHelperTools/com.weakup.closed-lid-helper"

    /// The first argument that selects helper mode instead of launching the app.
    public static let commandMarker = "--weakup-closed-lid-helper"

    /// The lock is deliberately outside the user's home directory. Deleting or
    /// replacing it could otherwise let two privileged operations run at once.
    static let lockPath = "/Library/PrivilegedHelperTools/.weakup-closed-lid.lock"

    /// Exit statuses that need distinct handling by the app.
    public enum ExitCode: Int32, Sendable {
        case invalidInvocation = 64
        case lockUnavailable = 65
        case noPendingIntent = 66
        case sleepStateUnreadable = 67
        case restoreNotConfirmed = 68
        case journalCleanupFailed = 69
    }

    /// Runs helper mode when the app executable was launched with its marker.
    /// Returns `nil` for a normal app launch.
    public static func runIfRequested(arguments: [String]) -> Int32? {
        guard arguments.first == commandMarker else { return nil }
        return run(arguments: Array(arguments.dropFirst()))
    }

    static func run(arguments: [String]) -> Int32 {
        guard
            arguments.count == 2,
            let operation = Operation(rawValue: arguments[0]),
            let userID = uid_t(arguments[1]),
            let journalURL = recoveryJournal(forUser: userID) else
        {
            return ExitCode.invalidInvocation.rawValue
        }
        return run(
            operation: operation,
            journalURL: journalURL,
            lockURL: URL(fileURLWithPath: lockPath)
        )
    }

    /// The journal location must agree with `ClosedLidSleepManager`'s default
    /// path. The UID is fixed by the per-user sudoers rule, not user input.
    static func recoveryJournal(forUser userID: uid_t) -> URL? {
        guard let passwd = getpwuid(userID), let directory = passwd.pointee.pw_dir else {
            return nil
        }
        return URL(fileURLWithPath: String(cString: directory)).appendingPathComponent(
            "Library/Application Support/Weakup/closed-lid-recovery", isDirectory: false
        )
    }

    enum Operation: String, CaseIterable, Sendable {
        case apply
        case restore
    }

    typealias CommandRunner = @Sendable (_ executable: String, _ arguments: [String]) throws -> ShellCommandResult
    typealias OutputHandler = @Sendable (_ text: String) -> Void

    /// Performs one locked helper operation. Internal entry points allow the
    /// lock and command runner to be tested without changing real power state.
    static func run(
        operation: Operation,
        journalURL: URL,
        lockURL: URL = URL(fileURLWithPath: lockPath),
        execute: CommandRunner = { executable, arguments in
            try ProcessShellCommandExecutor().run(executablePath: executable, arguments: arguments)
        },
        stdout: OutputHandler = { FileHandle.standardOutput.write(Data($0.utf8)) },
        stderr: OutputHandler = { FileHandle.standardError.write(Data($0.utf8)) }
    )
        -> Int32
    {
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return ExitCode.lockUnavailable.rawValue }
        defer { close(descriptor) }

        while flock(descriptor, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            return ExitCode.lockUnavailable.rawValue
        }
        defer { _ = flock(descriptor, LOCK_UN) }

        switch operation {
        case .apply:
            // A relaunch can remove the journal only while holding this lock.
            // Checking it here makes a previously spawned helper harmless if
            // recovery finished before the helper acquired the lock.
            guard isRegularFile(journalURL) else {
                stderr("The closed-lid operation is no longer pending.\n")
                return ExitCode.noPendingIntent.rawValue
            }
            return relay(execute, output: stdout, errorOutput: stderr)

        case .restore:
            return restore(journalURL: journalURL, execute: execute, stdout: stdout, stderr: stderr)
        }
    }

    private static func restore(
        journalURL: URL,
        execute: CommandRunner,
        stdout: OutputHandler,
        stderr: OutputHandler
    )
        -> Int32
    {
        let current = readState(execute: execute, stdout: stdout, stderr: stderr)
        switch current {
        case .disabled:
            return removeJournal(journalURL)
        case .unknown:
            return ExitCode.sleepStateUnreadable.rawValue
        case .enabled:
            break
        }

        let restoreResult: ShellCommandResult
        do {
            restoreResult = try execute("/usr/bin/pmset", ["-a", "disablesleep", "0"])
        } catch {
            stderr("\(error.localizedDescription)\n")
            return ProcessShellCommandExecutor.failureExitCode
        }
        stdout(restoreResult.stdout)
        stderr(restoreResult.stderr)
        guard restoreResult.exitCode == 0 else { return restoreResult.exitCode }

        guard readState(execute: execute, stdout: stdout, stderr: stderr) == .disabled else {
            return ExitCode.restoreNotConfirmed.rawValue
        }
        // Until this unlink happens under the same lock, an older helper may
        // still raise the flag. Keep the journal if the unlink fails.
        return removeJournal(journalURL)
    }

    private static func readState(
        execute: CommandRunner,
        stdout: OutputHandler,
        stderr: OutputHandler
    )
        -> SleepDisabledState
    {
        let readResult: ShellCommandResult
        do {
            readResult = try execute("/usr/bin/pmset", ["-g"])
        } catch {
            stderr("\(error.localizedDescription)\n")
            return .unknown
        }
        stdout(readResult.stdout)
        stderr(readResult.stderr)
        guard readResult.exitCode == 0 else { return .unknown }
        return ClosedLidSleepManager.parseSleepDisabled(readResult.stdout)
    }

    private static func removeJournal(_ journalURL: URL) -> Int32 {
        if unlink(journalURL.path) == 0 || errno == ENOENT {
            return 0
        }
        return ExitCode.journalCleanupFailed.rawValue
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var information = stat()
        guard lstat(url.path, &information) == 0 else { return false }
        return information.st_mode & S_IFMT == S_IFREG
    }

    private static func relay(
        _ execute: CommandRunner,
        output: OutputHandler,
        errorOutput: OutputHandler
    )
        -> Int32
    {
        do {
            let result = try execute("/usr/bin/pmset", ["-a", "disablesleep", "1"])
            output(result.stdout)
            errorOutput(result.stderr)
            return result.exitCode
        } catch {
            errorOutput("\(error.localizedDescription)\n")
            return ProcessShellCommandExecutor.failureExitCode
        }
    }
}
