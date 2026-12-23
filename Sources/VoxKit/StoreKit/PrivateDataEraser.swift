import Foundation

/// Deletes the private data derived from session history or kept recordings
/// (TECH-DESIGN FR-7.2, review B4).
///
/// It is called from inside the store layer, not the UI: `SessionHistory.clear()`,
/// `RecordingStore.deleteAll()` and `RecordingStore.sweep` with recordings
/// off. Every entry point (the popover, Privacy & data, `vox recordings`, a
/// `vox config set output.keep_recordings off` followed by a sweep) inherits it.
///
/// | Trigger | Erases | Keeps |
/// |---|---|---|
/// | `.historyCleared` | `vocab/suggestions.json`, `vocab/corrections.jsonl`, `vocab/decisions.jsonl`, `vocab/rule-stats.json`, `words/`, all of `issues/` | `vocab/rules.json` (owner decision) |
/// | `.recordingsDeleted` | `issues/audio/` | |
///
/// Each call first bumps its scopes' erase generations (`.historyCleared`:
/// history and audio; `.recordingsDeleted`: audio only), so a write that began
/// earlier is dropped at commit, then deletes each target under that target's
/// own lock, one lock at a time. It never nests locks, and its callers call it
/// after releasing theirs (review R2-S1): the allowed sequence is
/// `sessions.lock` (released) → `erase.lock` (released) → each store lock in
/// turn. Call it only for a real erase; `RecordingStore.sweep` skips it when a
/// recordings-off sweep finds nothing to delete (review R2-B1). Lock files are never deleted. Best effort: a file
/// that can't be removed now is not an error (the generation still drops any
/// late write against it).
public struct PrivateDataEraser: Sendable {
    public enum Trigger: String, Sendable, CaseIterable {
        case historyCleared
        case recordingsDeleted

        /// The erase generations this trigger bumps.
        public var scopes: Set<EraseScope> {
            switch self {
            case .historyCleared: [.history, .audio]
            case .recordingsDeleted: [.audio]
            }
        }
    }

    public struct Result: Sendable, Equatable {
        /// The erase generations after this call (nil if they couldn't be written).
        public var generation: EraseStamp?
        /// Files and directories removed.
        public var removed: Int
    }

    /// What one target covers, and the lock it is deleted under.
    struct Target {
        enum Kind {
            /// One file, plus any staging file `SecureFile` left for it.
            case file(URL)
            /// Everything inside a directory except lock files.
            case contents(of: URL)
        }

        var kind: Kind
        var lock: URL
    }

    public let paths: VoxPaths
    public var files: PrivateDataFiles { PrivateDataFiles(paths: paths) }

    public init(paths: VoxPaths) {
        self.paths = paths
    }

    func targets(for trigger: Trigger) -> [Target] {
        let files = files
        switch trigger {
        case .historyCleared:
            return [
                Target(kind: .file(files.suggestionsFile), lock: files.suggestionsLockFile),
                Target(kind: .file(files.correctionsLog), lock: files.correctionsLockFile),
                Target(kind: .file(files.decisionsLog), lock: files.decisionsLockFile),
                Target(kind: .file(files.ruleStatsFile), lock: files.ruleStatsLockFile),
                Target(kind: .contents(of: files.wordsDirectory), lock: files.wordsLockFile),
                Target(kind: .contents(of: files.issuesDirectory), lock: files.issuesLockFile),
            ]
        case .recordingsDeleted:
            return [Target(kind: .contents(of: files.issuesAudioDirectory), lock: files.issuesLockFile)]
        }
    }

    /// Whether anything `trigger` would erase exists now.
    public func hasData(for trigger: Trigger) -> Bool {
        targets(for: trigger).contains { !items(of: $0).isEmpty }
    }

    @discardableResult
    public func erase(_ trigger: Trigger) -> Result {
        let generation = try? EraseGeneration(paths: paths).bump(trigger.scopes)
        var removed = 0
        for target in targets(for: trigger) {
            let body = { () -> Int in
                self.items(of: target).reduce(0) { count, url in
                    count + ((try? FileManager.default.removeItem(at: url)) != nil ? 1 : 0)
                }
            }
            // Nothing to delete: don't create a directory just to lock in it.
            guard !items(of: target).isEmpty else { continue }
            removed += (try? StoreLock.withLock(at: target.lock, body)) ?? body()
        }
        return Result(generation: generation, removed: removed)
    }

    private func items(of target: Target) -> [URL] {
        let manager = FileManager.default
        switch target.kind {
        case .file(let url):
            let directory = url.deletingLastPathComponent()
            let names = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
            return names
                .filter { $0 == url.lastPathComponent || SecureFile.isTemporary($0, for: url) }
                .map { directory.appendingPathComponent($0) }
        case .contents(let directory):
            guard !SecureFile.isSymlink(directory) else {
                // Never follow a link out of the support directory; remove the link itself.
                return [directory]
            }
            let names = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
            return names
                .filter { !$0.hasSuffix(PrivateDataFiles.lockSuffix) }
                .map { directory.appendingPathComponent($0) }
        }
    }
}
