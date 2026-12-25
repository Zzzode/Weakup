import Darwin
import Foundation
import Testing
@testable import WeakupCore

@Suite("Closed-Lid Authorization Script Tests", .serialized)
struct ClosedLidAuthorizationScriptTests {
    private struct Harness {
        let root: URL
        let sudoersDirectory: URL
        let sudoersPath: URL
        let helperDirectory: URL
        let helperPath: URL
        let sourcePath: URL
        let owner: String
    }

    private func makeHarness() throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupClosedLidScriptTests.\(UUID().uuidString)", isDirectory: true
        )
        let sudoersDirectory = root.appendingPathComponent("sudoers.d", isDirectory: true)
        let helperDirectory = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
        try FileManager.default.createDirectory(at: sudoersDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helperDirectory, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("weakup-source")
        try Data("new helper binary".utf8).write(to: source)

        let passwd = try #require(getpwuid(getuid()))
        let group = try #require(getgrgid(getgid()))
        let owner = "\(String(cString: passwd.pointee.pw_name)):\(String(cString: group.pointee.gr_name))"
        return Harness(
            root: root,
            sudoersDirectory: sudoersDirectory,
            sudoersPath: sudoersDirectory.appendingPathComponent("weakup-disablesleep-501"),
            helperDirectory: helperDirectory,
            helperPath: helperDirectory.appendingPathComponent("com.weakup.closed-lid-helper"),
            sourcePath: source,
            owner: owner
        )
    }

    private func clean(_ harness: Harness) {
        try? FileManager.default.removeItem(at: harness.root)
    }

    private func run(_ script: String) throws -> ShellCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ShellCommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: output, as: UTF8.self),
            stderr: ""
        )
    }

    private func installScript(_ harness: Harness, validation: String) -> String {
        ClosedLidSleepManager.installAuthorizationScript(
            userID: 501,
            helperSourcePath: harness.sourcePath.path,
            sudoersPath: harness.sudoersPath.path,
            sudoersDirectory: harness.sudoersDirectory.path,
            helperPath: harness.helperPath.path,
            helperOwner: harness.owner,
            validateFullConfig: validation
        )
    }

    private func removeScript(_ harness: Harness) -> String {
        ClosedLidSleepManager.removeAuthorizationScript(
            userID: 501, sudoersPath: harness.sudoersPath.path, helperPath: harness.helperPath.path
        )
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    private func visibleNames(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    @Test("Install stages, validates, replaces and sets private permissions")
    func installFreshAndUpgrade() throws {
        let harness = try makeHarness()
        defer { clean(harness) }

        let first = try run(installScript(harness, validation: "/usr/bin/true"))
        #expect(first.exitCode == 0, "Unexpected installer output: \(first.stdout)")
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8)
            == ClosedLidSleepManager.sudoersRule(userID: 501))
        #expect(try String(contentsOf: harness.helperPath, encoding: .utf8) == "new helper binary")
        #expect(try mode(harness.sudoersPath) == 0o440)
        #expect(try mode(harness.helperPath) == 0o755)
        #expect(try visibleNames(in: harness.sudoersDirectory) == ["weakup-disablesleep-501"])
        #expect(try visibleNames(in: harness.helperDirectory) == ["com.weakup.closed-lid-helper"])

        // An older managed rule may have different contents and permissions.
        let oldRule = """
        # Managed by Weakup. Old rule format.
        #501 ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1

        """
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: harness.sudoersPath.path
        )
        try Data(oldRule.utf8).write(to: harness.sudoersPath)
        try Data("old helper binary".utf8).write(to: harness.helperPath)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: harness.helperPath.path
        )

        // A failed full-configuration check must restore both previous files.
        let failed = try run(installScript(harness, validation: "/usr/bin/false"))
        #expect(failed.exitCode != 0)
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8) == oldRule)
        #expect(try String(contentsOf: harness.helperPath, encoding: .utf8) == "old helper binary")
        #expect(try mode(harness.sudoersPath) == 0o644)
        #expect(try mode(harness.helperPath) == 0o700)
        #expect(try visibleNames(in: harness.sudoersDirectory) == ["weakup-disablesleep-501"])
        #expect(try visibleNames(in: harness.helperDirectory) == ["com.weakup.closed-lid-helper"])

        // A valid upgrade repairs both files and their permissions.
        let upgraded = try run(installScript(harness, validation: "/usr/bin/true"))
        #expect(upgraded.exitCode == 0, "Unexpected upgrade output: \(upgraded.stdout)")
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8)
            == ClosedLidSleepManager.sudoersRule(userID: 501))
        #expect(try mode(harness.sudoersPath) == 0o440)
        #expect(try mode(harness.helperPath) == 0o755)
    }

    @Test("Install refuses unmanaged files, another user's rule and symlinks")
    func installRefusesUnownedContent() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data("new helper binary".utf8).write(to: harness.helperPath)

        let foreign = "# Created by another tool\n"
        try Data(foreign.utf8).write(to: harness.sudoersPath)
        let first = try run(installScript(harness, validation: "/usr/bin/true"))
        #expect(first.exitCode != 0)
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8) == foreign)
        #expect(try String(contentsOf: harness.helperPath, encoding: .utf8) == "new helper binary")

        let otherUser = "# Managed by Weakup.\n#999 ALL=(root) NOPASSWD: /usr/bin/pmset\n"
        try Data(otherUser.utf8).write(to: harness.sudoersPath)
        let second = try run(installScript(harness, validation: "/usr/bin/true"))
        #expect(second.exitCode != 0)
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8) == otherUser)

        try FileManager.default.removeItem(at: harness.sudoersPath)
        let target = harness.root.appendingPathComponent("unrelated")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: harness.sudoersPath, withDestinationURL: target)
        let third = try run(installScript(harness, validation: "/usr/bin/true"))
        #expect(third.exitCode != 0)
        #expect(try String(contentsOf: target, encoding: .utf8) == "untouched")
        let attributes = try FileManager.default.attributesOfItem(atPath: harness.sudoersPath.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink)
    }

    @Test("Remove only deletes Weakup-managed files and is idempotent")
    func removeManagedFiles() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data("helper".utf8).write(to: harness.helperPath)
        try Data(ClosedLidSleepManager.sudoersRule(userID: 501).utf8).write(to: harness.sudoersPath)

        let removed = try run(removeScript(harness))
        #expect(removed.exitCode == 0, "Unexpected removal output: \(removed.stdout)")
        #expect(!FileManager.default.fileExists(atPath: harness.sudoersPath.path))
        #expect(!FileManager.default.fileExists(atPath: harness.helperPath.path))

        let repeated = try run(removeScript(harness))
        #expect(repeated.exitCode == 0)

        let foreign = "# Someone else's rule\n"
        try Data(foreign.utf8).write(to: harness.sudoersPath)
        try Data("helper".utf8).write(to: harness.helperPath)
        let refused = try run(removeScript(harness))
        #expect(refused.exitCode != 0)
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8) == foreign)
        #expect(FileManager.default.fileExists(atPath: harness.helperPath.path))
    }

    @Test("All generated shell scripts parse as POSIX shell")
    func generatedScriptsHaveValidSyntax() throws {
        for script in [
            ClosedLidSleepManager.installAuthorizationScript(userID: 501),
            ClosedLidSleepManager.removeAuthorizationScript(userID: 501),
            ClosedLidSleepManager.interactiveRestoreScript(userID: 501)
        ] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-n", "-c", script]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
    }
}
