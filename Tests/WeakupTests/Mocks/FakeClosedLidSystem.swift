import Foundation
@testable import WeakupCore

/// Thread-safe fake for the helper / sudo / administrator-script surface.
/// It records operations without invoking the real closed-lid helper or pmset.
final class FakeClosedLidSystem: ShellCommandExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var _sleepDisabled = false
    private var _authorized = false
    private var _adminScripts: [String] = []
    private var _adminPrompts: [String] = []
    private var _helperOperations: [String] = []

    var cancelAdministratorDialog = false
    var installFailureExitCode: Int32?
    var installDoesNotGrantAuthorization = false
    var acquireReportsNotOwned = false
    var acquireNotConfirmed = false
    var probeFails = false
    var failBegin = false
    var removeScriptFailsAfterPartialRemoval = false
    var removeScriptLeavesUnrelatedSudoPermissions = false
    var failApply = false
    var failRestore = false
    var failRead = false

    var isSleepDisabled: Bool {
        lock.withLock { _sleepDisabled }
    }

    var isAuthorized: Bool {
        lock.withLock { _authorized }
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

            case let ("/usr/bin/sudo", arguments) where arguments.first == "-n":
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
                if operation != .probe, operation != .register {
                    _helperOperations.append(operation.rawValue)
                }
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
                probeFails = false
                return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
            }

            if cancelAdministratorDialog {
                return ShellCommandResult(
                    exitCode: 1,
                    stdout: "",
                    stderr: "execution error: User canceled. (-128)"
                )
            }
            if !Self.isInteractiveRestoreScript(shellScript), removeScriptFailsAfterPartialRemoval {
                probeFails = true
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "helper removal failed")
            }
            if Self.isInteractiveRestoreScript(shellScript) {
                _sleepDisabled = false
            } else {
                if removeScriptLeavesUnrelatedSudoPermissions {
                    _authorized = true
                    probeFails = true
                } else {
                    _authorized = false
                }
            }
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private func perform(_ operation: ClosedLidPrivilegedHelper.Operation) -> ShellCommandResult {
        switch operation {
        case .begin:
            if failBegin {
                return ShellCommandResult(exitCode: 69, stdout: "", stderr: "helper rejected begin")
            }
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        case .acquire:
            if acquireReportsNotOwned {
                return ShellCommandResult(
                    exitCode: ClosedLidPrivilegedHelper.ExitCode.flagNotOwned.rawValue,
                    stdout: "", stderr: ""
                )
            }
            if acquireNotConfirmed {
                return ShellCommandResult(
                    exitCode: ClosedLidPrivilegedHelper.ExitCode.enableNotConfirmed.rawValue,
                    stdout: "", stderr: ""
                )
            }
            guard !failApply else {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to set SleepDisabled")
            }
            _sleepDisabled = true
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        case .release:
            guard !failRestore else {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "pmset: failed to restore SleepDisabled")
            }
            _sleepDisabled = false
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        case .probe:
            if probeFails {
                return ShellCommandResult(exitCode: 1, stdout: "", stderr: "sudo: a password is required")
            }
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        case .register:
            return ShellCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private static func operation(in arguments: [String]) -> ClosedLidPrivilegedHelper.Operation? {
        guard
            let helper = arguments.firstIndex(
                of: ClosedLidPrivilegedHelper.helperPath(forUser: getuid())
            ),
            arguments.indices.contains(helper + 1) else
        {
            return nil
        }
        return ClosedLidPrivilegedHelper.Operation(rawValue: arguments[helper + 1])
    }

    private static func isInstallScript(_ script: String) -> Bool {
        script.contains("/.weakup-sudoers.") && script.contains("/usr/sbin/visudo -c -f")
    }

    private static func isInteractiveRestoreScript(_ script: String) -> Bool {
        script.contains("\"$HELPER\" release")
    }
}
