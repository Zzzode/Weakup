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
        let journalPath: URL
        let owner: String
        let userID: UInt32
    }

    private func makeHarness() throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "WeakupClosedLidScriptTests.\(UUID().uuidString)", isDirectory: true
        )
        let sudoersDirectory = root.appendingPathComponent("sudoers.d", isDirectory: true)
        let helperDirectory = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
        try FileManager.default.createDirectory(at: sudoersDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helperDirectory, withIntermediateDirectories: true)

        let passwd = try #require(getpwuid(getuid()))
        let group = try #require(getgrgid(getgid()))
        let owner = "\(String(cString: passwd.pointee.pw_name)):\(String(cString: group.pointee.gr_name))"
        return Harness(
            root: root,
            sudoersDirectory: sudoersDirectory,
            sudoersPath: sudoersDirectory.appendingPathComponent("weakup-disablesleep-501"),
            helperDirectory: helperDirectory,
            helperPath: helperDirectory.appendingPathComponent("com.weakup.closed-lid-helper-501"),
            journalPath: root.appendingPathComponent("closed-lid-recovery"),
            owner: owner,
            userID: 501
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
            userID: harness.userID,
            journalPath: harness.journalPath.path,
            sudoersPath: harness.sudoersPath.path,
            sudoersDirectory: harness.sudoersDirectory.path,
            helperPath: harness.helperPath.path,
            helperOwner: harness.owner,
            validateFullConfig: validation
        )
    }

    private func expectedHelper(_ harness: Harness) -> String {
        ClosedLidPrivilegedHelper.scriptSource(
            userID: harness.userID, journalPath: harness.journalPath.path, helperPath: harness.helperPath.path
        )
    }

    private func removeScript(_ harness: Harness) -> String {
        ClosedLidSleepManager.removeAuthorizationScript(
            userID: harness.userID, sudoersPath: harness.sudoersPath.path, helperPath: harness.helperPath.path
        )
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    private func visibleNames(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    @Test
    func `Install embeds a fixed helper script, validates it and sets private permissions`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let script = installScript(harness, validation: "/usr/bin/true")
        #expect(
            !script.contains("HELPER_SOURCE"),
            "The installer must not read an executable from a user-writable path"
        )

        let first = try run(script)
        #expect(first.exitCode == 0, "Unexpected installer output: \(first.stdout)")
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8)
            == ClosedLidSleepManager.sudoersRule(userID: harness.userID, helperPath: harness.helperPath.path))
        #expect(try String(contentsOf: harness.helperPath, encoding: .utf8) == expectedHelper(harness))
        #expect(try mode(harness.sudoersPath) == 0o440)
        #expect(try mode(harness.helperPath) == 0o755)
        #expect(try visibleNames(in: harness.sudoersDirectory) == ["weakup-disablesleep-501"])
        #expect(try visibleNames(in: harness.helperDirectory) == [
            ".weakup-closed-lid-managed-501", "com.weakup.closed-lid-helper-501"
        ])

        // An older managed rule may have different contents and permissions.
        let oldRule = """
        # Managed by Weakup. Old rule format.
        #501 ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1

        """
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: harness.sudoersPath.path
        )
        try Data(oldRule.utf8).write(to: harness.sudoersPath)
        try Data("old helper script".utf8).write(to: harness.helperPath)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: harness.helperPath.path
        )

        // A failed full-configuration check must restore both previous files.
        let failed = try run(installScript(harness, validation: "/usr/bin/false"))
        #expect(failed.exitCode != 0)
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8) == oldRule)
        #expect(try String(contentsOf: harness.helperPath, encoding: .utf8) == "old helper script")
        #expect(try mode(harness.sudoersPath) == 0o644)
        #expect(try mode(harness.helperPath) == 0o700)
        #expect(try visibleNames(in: harness.sudoersDirectory) == ["weakup-disablesleep-501"])
        #expect(try visibleNames(in: harness.helperDirectory) == [
            ".weakup-closed-lid-managed-501", "com.weakup.closed-lid-helper-501"
        ])

        // A valid upgrade repairs both files and their permissions.
        let upgraded = try run(installScript(harness, validation: "/usr/bin/true"))
        #expect(upgraded.exitCode == 0, "Unexpected upgrade output: \(upgraded.stdout)")
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8)
            == ClosedLidSleepManager.sudoersRule(userID: harness.userID, helperPath: harness.helperPath.path))
        #expect(try String(contentsOf: harness.helperPath, encoding: .utf8) == expectedHelper(harness))
        #expect(try mode(harness.sudoersPath) == 0o440)
        #expect(try mode(harness.helperPath) == 0o755)
    }

    @Test
    func `Install refuses unmanaged files, another user's rule and symlinks`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data("old helper script".utf8).write(to: harness.helperPath)

        let foreign = "# Created by another tool\n"
        try Data(foreign.utf8).write(to: harness.sudoersPath)
        let first = try run(installScript(harness, validation: "/usr/bin/true"))
        #expect(first.exitCode != 0)
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8) == foreign)
        #expect(try String(contentsOf: harness.helperPath, encoding: .utf8) == "old helper script")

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

    @Test
    func `Remove deletes only this user's rule and helper`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        let otherHelper = harness.helperDirectory.appendingPathComponent("com.weakup.closed-lid-helper-502")
        try Data("user 501 helper script".utf8).write(to: harness.helperPath)
        try Data("user 502 helper script".utf8).write(to: otherHelper)
        try Data(ClosedLidSleepManager.sudoersRule(userID: harness.userID, helperPath: harness.helperPath.path).utf8)
            .write(to: harness.sudoersPath)
        let marker = harness.helperDirectory.appendingPathComponent(".weakup-closed-lid-managed-501")
        try Data().write(to: marker)

        let removed = try run(removeScript(harness))
        #expect(removed.exitCode == 0, "Unexpected removal output: \(removed.stdout)")
        #expect(!FileManager.default.fileExists(atPath: harness.sudoersPath.path))
        #expect(!FileManager.default.fileExists(atPath: harness.helperPath.path))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(FileManager.default.fileExists(atPath: otherHelper.path))
        #expect(try String(contentsOf: otherHelper, encoding: .utf8) == "user 502 helper script")

        let repeated = try run(removeScript(harness))
        #expect(repeated.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: otherHelper.path))

        let foreign = "# Someone else's rule\n"
        try Data(foreign.utf8).write(to: harness.sudoersPath)
        let refused = try run(removeScript(harness))
        #expect(refused.exitCode != 0)
        #expect(try String(contentsOf: harness.sudoersPath, encoding: .utf8) == foreign)
        #expect(FileManager.default.fileExists(atPath: otherHelper.path))
        try Data("new user 501 helper".utf8).write(to: harness.helperPath)
        let refusedAgain = try run(removeScript(harness))
        #expect(refusedAgain.exitCode != 0)
        #expect(FileManager.default.fileExists(atPath: harness.helperPath.path))
    }

    @Test
    func `A helper deletion failure leaves the managed sudoers rule in place`() throws {
        let harness = try makeHarness()
        defer { clean(harness) }
        try Data("user 501 helper script".utf8).write(to: harness.helperPath)
        try Data(ClosedLidSleepManager.sudoersRule(userID: harness.userID, helperPath: harness.helperPath.path).utf8)
            .write(to: harness.sudoersPath)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: harness.helperDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: harness.helperDirectory.path
            )
        }

        let failed = try run(removeScript(harness))
        #expect(failed.exitCode != 0)
        #expect(FileManager.default.fileExists(atPath: harness.sudoersPath.path))
        #expect(FileManager.default.fileExists(atPath: harness.helperPath.path))
    }

    @Test
    func `All generated shell scripts parse as POSIX shell`() throws {
        let journalPath = FileManager.default.temporaryDirectory.appendingPathComponent("weakup-test-recovery").path
        let helperSource = ClosedLidPrivilegedHelper.scriptSource(userID: 501, journalPath: journalPath)
        for script in [
            ClosedLidSleepManager.installAuthorizationScript(userID: 501, journalPath: journalPath),
            ClosedLidSleepManager.removeAuthorizationScript(userID: 501),
            ClosedLidSleepManager.interactiveRestoreScript(userID: 501, journalPath: journalPath),
            helperSource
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

    @Test
    func `Installing another user's helper does not overwrite the first user's script or rule`() throws {
        let first = try makeHarness()
        defer { clean(first) }
        let second = Harness(
            root: first.root,
            sudoersDirectory: first.sudoersDirectory,
            sudoersPath: first.sudoersDirectory.appendingPathComponent("weakup-disablesleep-502"),
            helperDirectory: first.helperDirectory,
            helperPath: first.helperDirectory.appendingPathComponent("com.weakup.closed-lid-helper-502"),
            journalPath: first.root.appendingPathComponent("closed-lid-recovery-502"),
            owner: first.owner,
            userID: 502
        )
        let firstRule = try run(installScript(first, validation: "/usr/bin/true"))
        let secondRule = try run(installScript(second, validation: "/usr/bin/true"))
        #expect(firstRule.exitCode == 0)
        #expect(secondRule.exitCode == 0)
        #expect(try String(contentsOf: first.helperPath, encoding: .utf8) == expectedHelper(first))
        #expect(try String(contentsOf: second.helperPath, encoding: .utf8) == expectedHelper(second))
        #expect(FileManager.default.fileExists(atPath: first.sudoersPath.path))
        #expect(FileManager.default.fileExists(atPath: second.sudoersPath.path))
        #expect(try mode(first.helperPath) == 0o755)
        #expect(try mode(second.helperPath) == 0o755)
        let secondHelper = try String(contentsOf: second.helperPath, encoding: .utf8)
        #expect(secondHelper.contains("EXPECTED_UID='502'"))
        #expect(!secondHelper.contains("EXPECTED_UID='501'"))
        let secondRuleText = try String(contentsOf: second.sudoersPath, encoding: .utf8)
        #expect(secondRuleText.contains("#502 ALL=(root) NOPASSWD:"))
        #expect(secondRuleText.contains("\(second.helperPath.path) acquire 502"))
    }
}
