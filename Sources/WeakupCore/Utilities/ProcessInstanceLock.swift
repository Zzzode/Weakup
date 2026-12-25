import Darwin
import Foundation

/// Holds an exclusive, non-blocking advisory lock for this user's app process.
/// The lock file is intentionally never unlinked while held: unlinking would
/// let a second process lock a different inode at the same path.
public final class ProcessInstanceLock {
    private let path: String
    private var descriptor: Int32 = -1

    public init(path: String) {
        self.path = path
    }

    deinit {
        release()
    }

    /// A stable per-user path that does not depend on bundle metadata, launch
    /// method, PID ordering, or environment overrides.
    public static func defaultPath(userID: uid_t = getuid()) -> String {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport
            .appendingPathComponent("Weakup", isDirectory: true)
            .appendingPathComponent("com.weakup.instance-\(userID).lock", isDirectory: false)
            .path
    }

    /// Returns true only for the process that acquired the lock. A second
    /// process, including a direct debug-binary launch, receives false.
    @discardableResult
    public func acquire() -> Bool {
        if descriptor >= 0 { return true }
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return false }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return false
        }
        self.descriptor = descriptor
        return true
    }

    public func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }
}
