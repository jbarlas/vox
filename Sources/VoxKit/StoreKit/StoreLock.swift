import Foundation

/// The lock policy for the private-data stores (TECH-DESIGN §3.4, review S6).
///
/// **Store locks never nest.** `flock` deadlocks between two processes (the
/// app and a `vox` command) are not detected, so no code path may take one
/// store lock while it holds another. A change that spans stores commits each
/// one on its own, in the order that leaves things recoverable if the process
/// dies part-way:
///
/// 1. the log event (`corrections.jsonl`, `decisions.jsonl`),
/// 2. the rule (`rules.json`),
/// 3. the candidate close (`suggestions.json`),
/// 4. `vocab_fixes` (`sessions.json`).
///
/// A crash between steps leaves a log entry without a rule, which can be
/// replayed; never a rule without its log entry.
///
/// `withLock` is `FileLock.withLock` plus that rule: re-entering the lock
/// already held is fine, taking a *different* store lock while one is held
/// calls `onNestingViolation` (an `assertionFailure` in debug builds; nothing
/// in release builds, where the lock is still taken). Lock scopes are kept to
/// one small read-modify-write: `FileLock` has no timeout.
public enum StoreLock {
    private static let threadKey = "vox.storelock.held"
    private static let handlerLock = NSLock()
    private static var handler: (_ held: [String], _ requested: String) -> Void = { held, requested in
        assertionFailure("Store lock \(requested) taken while holding \(held.joined(separator: ", ")): store locks never nest")
    }

    /// Called when a store lock is requested while another is held. Tests
    /// replace it to observe violations instead of trapping.
    public static var onNestingViolation: (_ held: [String], _ requested: String) -> Void {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return handler
        }
        set {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            handler = newValue
        }
    }

    /// The store locks this thread holds, outermost first.
    public static var heldOnCurrentThread: [String] {
        (Thread.current.threadDictionary[threadKey] as? [String]) ?? []
    }

    public static func withLock<T>(at url: URL, _ body: () throws -> T) throws -> T {
        let path = url.standardizedFileURL.path
        let held = heldOnCurrentThread
        if !held.isEmpty && !held.contains(path) {
            onNestingViolation(held, path)
        }
        Thread.current.threadDictionary[threadKey] = held + [path]
        defer {
            if held.isEmpty {
                Thread.current.threadDictionary.removeObject(forKey: threadKey)
            } else {
                Thread.current.threadDictionary[threadKey] = held
            }
        }
        // Never `flock` (or create) a lock file through a symbolic link.
        if SecureFile.isSymlink(url) {
            throw SecureFile.Failure(path: url.path, operation: "refuse symbolic link", code: ELOOP)
        }
        return try FileLock.withLock(at: url, body)
    }
}
