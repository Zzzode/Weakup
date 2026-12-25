import Foundation
import Testing
@testable import WeakupCore

@Suite("Process Instance Lock Tests")
struct ProcessInstanceLockTests {
    @Test
    func `Only one holder can acquire the per-user lock at a time`() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("WeakupInstanceLockTests-\(UUID().uuidString).lock").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let first = ProcessInstanceLock(path: path)
        let second = ProcessInstanceLock(path: path)

        #expect(first.acquire())
        #expect(!second.acquire())
        first.release()
        var secondAcquired = false
        for _ in 0..<100 where !secondAcquired {
            secondAcquired = second.acquire()
            if !secondAcquired { Thread.sleep(forTimeInterval: 0.001) }
        }
        #expect(secondAcquired)
        second.release()
    }

    @Test
    func `The default lock path is per user and independent of the bundle`() {
        let first = ProcessInstanceLock.defaultPath(userID: 501)
        let second = ProcessInstanceLock.defaultPath(userID: 502)
        #expect(first != second)
        #expect(first.hasSuffix("com.weakup.instance-501.lock"))
        #expect(second.hasSuffix("com.weakup.instance-502.lock"))
    }
}
