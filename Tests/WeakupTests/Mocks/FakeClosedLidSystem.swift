import Foundation
@testable import WeakupCore

/// Thread-safe fake for the `pmset` / `sudo` / admin-script surface.
final class FakeClosedLidSystem: ShellCommandExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var _sleepDisabled = false
    private var _authorized = false
    private var _adminScripts: [String] = []
    private var _adminPrompts: [String] = []
    private var _sudoPmsetCommands: [String] = []

    var cancelAdministratorDialog = false
    var installFailureExitCode: Int32?
    var installCancelExitCode: Int32?
    var failApply = false
    var failRestore = false
    var failRead = false

    var isSleepDisabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _sleepDisabled
    }

    var isAuthorized: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _authorized
    }

    var adminScripts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _adminScripts
    }

    var adminPrompts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _adminPrompts
    }

    var sudoPmsetCommands: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _sudoPmsetCommands
    }

    func setInitial(sleepDisabled: Bool, authorized: Bool) {
        lock.lock()
        _sleepDisabled = sleepDisabled
        _authorized = authorized
        lock.unlock()
    }

    func revokeAuthorizationExternally() {
        lock.lock()
        _authorized = false
        lock.unlock()
    }

    func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        lock.lock()
        defer { lock.unlock() }

        switch (executablePath, arguments) {
        case ("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"]):
            return _authorized
                ? ShellCommandResult(exitCode: 0, stdout: "User may run the following commands", stderr: "")
                : ShellCommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")

        case ("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "1"]):
            _sudoPmsetCommands.append("1")
            guard _authorized else {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")
            }
            if failApply {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to set SleepDisabled")
            }
            _sleepDisabled = true
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")

        case ("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"]):
            _sudoPmsetCommands.append("0")
            guard _authorized else {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")
            }
            if failRestore {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to restore SleepDisabled")
            }
            _sleepDisabled = false
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")

        case ("/usr/bin/pmset", ["-g"]):
            if failRead {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: cannot read settings")
            }
            return ShellCommandResult(
                exitCode: 0,
                stdout: "System-wide power settings:\n SleepDisabled\t\t\(_sleepDisabled ? 1 : 0)\n",
                stderr: ""
            )

        default:
            return ShellCommandResult(
                exitCode: 127,
                stdout: "",
                stderr: "unexpected command \(executablePath) \(arguments.joined(separator: " "))"
            )
        }
    }

    func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult {
        lock.lock()
        defer { lock.unlock() }
        _adminScripts.append(shellScript)
        _adminPrompts.append(prompt)

        if shellScript.contains("install -m 0440") {
            if cancelAdministratorDialog {
                return ShellCommandResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "execution error: User canceled. (-128)"
                )
            }
            if let installFailureExitCode {
                return ShellCommandResult(
                    exitCode: installFailureExitCode,
                    stdout: "",
                    stderr: "visudo: parsed error"
                )
            }
            _authorized = true
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        // The only other admin script Weakup runs removes the sudoers drop-in.
        if cancelAdministratorDialog {
            return ShellCommandResult(
                exitCode: 1,
                stdout: "",
                stderr: "execution error: User canceled. (-128)"
            )
        }
        _authorized = false
        return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
    }
}
