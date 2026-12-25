import Foundation
@testable import WeakupCore

/// Thread-safe fake for the helper / sudo / administrator-script surface.
/// It records operations without invoking the real closed-lid helper or pmset.
final class FakeClosedLidSystem: ShellCommandExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var _sleepDisabled = false
    private var _authorized = false
    private var _helperInstalled = false
    private var _adminScripts: [String] = []
    private var _adminPrompts: [String] = []
    private var _helperOperations: [String] = []

    var cancelAdministratorDialog = false
    var installFailureExitCode: Int32?
    var installDoesNotGrantAuthorization = false
    var failApply = false
    var failRestore = false
    var failRead = false

    var isSleepDisabled: Bool {
        lock.withLock { _sleepDisabled }
    }

    var isAuthorized: Bool {
        lock.withLock { _authorized }
    }

    var isHelperInstalled: Bool {
        lock.withLock { _helperInstalled }
    }

    var adminScripts: [String] {
        lock.withLock { _adminScripts }
    }

    var adminPrompts: [String] {
        lock.withLock { _adminPrompts }
    }

    var helperOperations: [String] {
        lock.withLock { _helperOperations }
    }

    func setInitial(sleepDisabled: Bool, authorized: Bool) {
        lock.withLock {
            _sleepDisabled = sleepDisabled
            _authorized = authorized
            _helperInstalled = authorized
        }
    }

    func revokeAuthorizationExternally() {
        lock.withLock { _authorized = false }
    }

    func run(executablePath: String, arguments: [String]) throws -> ShellCommandResult {
        lock.withLock {
            switch (executablePath, arguments) {
            case ("/usr/bin/pmset", ["-g"]):
                guard !failRead else {
                    return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: cannot read settings")
                }
                return ShellCommandResult(
                    exitCode: 0,
                    stdout: "System-wide power settings:\n SleepDisabled\t\t\(_sleepDisabled ? 1 : 0)\n",
                    stderr: ""
                )

            case ("/usr/bin/sudo", let arguments) where arguments.first == "-n":
                guard let operation = Self.operation(in: arguments) else {
                    return ShellCommandResult(exitCode: 127, stdout: "", stderr: "unexpected sudo arguments")
                }
                if arguments.contains("-l") {
                    return ShellCommandResult(
                        exitCode: _authorized ? 0 : 1,
                        stdout: _authorized ? "User may run the following commands" : "",
                        stderr: _authorized ? "" : "sudo: a password is required"
                    )
                }
                _helperOperations.append(operation.rawValue)
                guard _authorized else {
                    return ShellCommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")
                }
                return perform(operation)

            default:
                return ShellCommandResult(
                    exitCode: 127,
                    stdout: "",
                    stderr: "unexpected command \(executablePath) \(arguments.joined(separator: " "))"
                )
            }
        }
    }

    func runAsAdministrator(shellScript: String, prompt: String) throws -> ShellCommandResult {
        lock.withLock {
            _adminScripts.append(shellScript)
            _adminPrompts.append(prompt)

            if Self.isInstallScript(shellScript) {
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
                _authorized = !installDoesNotGrantAuthorization
                _helperInstalled = true
                return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
            }

            if cancelAdministratorDialog {
                return ShellCommandResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "execution error: User canceled. (-128)"
                )
            }
            if Self.isInteractiveRestoreScript(shellScript) {
                _helperInstalled = true
                _sleepDisabled = false
            } else {
                _authorized = false
                _helperInstalled = false
            }
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private func perform(_ operation: ClosedLidPrivilegedHelper.Operation) -> ShellCommandResult {
        switch operation {
        case .apply:
            guard !failApply else {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to set SleepDisabled")
            }
            _sleepDisabled = true
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        case .restore:
            guard !failRestore else {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to restore SleepDisabled")
            }
            _sleepDisabled = false
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private static func operation(in arguments: [String]) -> ClosedLidPrivilegedHelper.Operation? {
        guard let marker = arguments.firstIndex(of: ClosedLidPrivilegedHelper.commandMarker),
              arguments.indices.contains(marker + 1),
              marker > 0,
              arguments[marker - 1] == ClosedLidPrivilegedHelper.executablePath
        else {
            return nil
        }
        return ClosedLidPrivilegedHelper.Operation(rawValue: arguments[marker + 1])
    }

    private static func isInstallScript(_ script: String) -> Bool {
        script.contains("/.weakup-sudoers.") && script.contains("/usr/sbin/visudo -c -f")
    }

    private static func isInteractiveRestoreScript(_ script: String) -> Bool {
        script.contains(ClosedLidPrivilegedHelper.commandMarker) && script.contains(" restore ")
    }
}
