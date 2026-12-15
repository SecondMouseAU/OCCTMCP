// The advisory lock that writers of a scene file take, held on a file of its own beside the one it
// protects: the atomic write replaces that file's inode, which would drop a lock held on it.

import Foundation

enum FileLock {
    /// Runs `body` holding an exclusive `flock` on the file at `path`, creating it and its directory
    /// if need be.
    ///
    /// The wait blocks its thread, and other writers wait while `body` runs, so give it file work
    /// only; it cannot suspend. Not re-entrant: taking the same lock from inside `body` waits until
    /// the timeout. `failure` makes the error to throw
    /// when the lock cannot be had, from the `errno` of the call that failed, or from nil when
    /// `timeout` ran out.
    static func holding<T>(
        _ path: String, timeout: TimeInterval, failure: (_ errno: Int32?) -> any Error,
        _ body: () throws -> T
    ) throws -> T {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw failure(errno) }
        defer { close(descriptor) }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw failure(errno) }
            guard Date() < deadline else { throw failure(nil) }
            usleep(2_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}
