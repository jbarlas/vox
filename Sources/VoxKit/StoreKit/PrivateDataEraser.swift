import Foundation

/// An erase that didn't finish: the erase generation couldn't be bumped (so
/// a write already in flight may still land), or a target couldn't be
/// removed. Everything else was still deleted, and the pending marker is kept
/// so the erase is retried (`PrivateDataEraser.resumePending()`).
public struct EraseIncompleteError: Error, CustomStringConvertible, Equatable {
    public let trigger: PrivateDataEraser.Trigger
    public let reasons: [String]

    public var description: String {
        "Vox couldn't finish deleting private data (\(trigger.rawValue)): \(reasons.joined(separator: "; ")). It will try again."
    }
}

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
/// | `.historyCleared` | `vocab/suggestions.json`, `vocab/corrections.jsonl`, `vocab/decisions.jsonl`, `vocab/rule-stats.json`, all of `issues/` | `vocab/rules.json` (owner decision) |
/// | `.recordingsDeleted` | `issues/audio/` | |
///
/// `words/` is not a target: `SessionHistory.clear()` deletes the sidecars
/// itself, inside the history lock, atomically with the history (`WordsStore`).
/// Anything in `words/` by the time the eraser runs belongs to a dictation
/// saved after the clear. `.historyCleared` must only run once history is empty.
///
/// **Order.** Each call first bumps its scopes' erase generations
/// (`.historyCleared`: history and audio; `.recordingsDeleted`: audio only),
/// so a write that began earlier is dropped at commit, then deletes each
/// target under that target's own lock, one lock at a time. It never nests
/// locks, and its callers call it after releasing theirs (review R2-S1): the
/// allowed sequence is `sessions.lock` (released) → `erase.lock` (released) →
/// each store lock in turn. Call it only for a real erase; `RecordingStore.sweep`
/// skips it when a recordings-off sweep finds nothing to delete (review R2-B1).
///
/// **Crash safety.** A caller writes a pending marker (`markPending`) inside
/// its own critical section, before it deletes anything, and passes it to
/// `erase`, which removes it only once everything is gone. If the process dies
/// in between, the marker survives, and the next store write or recordings
/// sweep runs `resumePending()` before doing anything else.
///
/// **Failures** throw `EraseIncompleteError` after everything else has been
/// deleted, and keep the marker. Lock files are never deleted. Nothing is
/// followed through a symbolic link below the support directory: a link at a
/// target is removed as a link, and a target under a linked directory is left
/// alone (it isn't Vox's data).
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
        /// The erase generations after this call.
        public var generation: EraseStamp
        /// Files and directories removed.
        public var removed: Int
    }

    /// One pending erase, written before the caller deletes anything.
    public struct Marker: Sendable, Equatable {
        public let trigger: Trigger
        public let url: URL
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

        var url: URL {
            switch kind {
            case .file(let url), .contents(of: let url): url
            }
        }
    }

    public static let markerPrefix = "erase.pending."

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
                Target(kind: .contents(of: files.issuesDirectory), lock: files.issuesLockFile),
            ]
        case .recordingsDeleted:
            return [Target(kind: .contents(of: files.issuesAudioDirectory), lock: files.issuesLockFile)]
        }
    }

    // MARK: - Pending markers

    /// Records that `trigger` is about to run. Takes no lock, so a caller can
    /// write it inside its own critical section. One file per call
    /// (`erase.pending.<trigger>.<uuid>`), so concurrent erases never remove
    /// each other's marker.
    public func markPending(_ trigger: Trigger) throws -> Marker {
        let url = paths.supportDirectory.appendingPathComponent("\(Self.markerPrefix)\(trigger.rawValue).\(UUID().uuidString)")
        try SecureFile.writeAtomically(Data(), to: url)
        return Marker(trigger: trigger, url: url)
    }

    /// Markers left by erases that didn't finish.
    public func pendingMarkers() -> [Marker] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.supportDirectory.path)) ?? []
        return names.compactMap { name in
            guard name.hasPrefix(Self.markerPrefix) else { return nil }
            let rest = name.dropFirst(Self.markerPrefix.count)
            guard let trigger = Trigger(rawValue: String(rest.prefix { $0 != "." })) else { return nil }
            return Marker(trigger: trigger, url: paths.supportDirectory.appendingPathComponent(name))
        }
    }

    /// Re-runs every erase whose marker survived (a crash or kill between a
    /// clear and its erase, or an earlier failure). Cheap when there is none:
    /// one directory listing. Call it holding no store lock. Returns the
    /// triggers it ran.
    @discardableResult
    public func resumePending() throws -> [Trigger] {
        let markers = pendingMarkers()
        guard !markers.isEmpty else { return [] }
        var ran: [Trigger] = []
        var firstError: Error?
        for trigger in Trigger.allCases {
            let mine = markers.filter { $0.trigger == trigger }
            guard !mine.isEmpty else { continue }
            do {
                try erase(trigger, markers: mine)
                ran.append(trigger)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
        return ran
    }

    // MARK: - Erase

    /// Whether anything `trigger` would erase exists now.
    public func hasData(for trigger: Trigger) -> Bool {
        targets(for: trigger).contains { !items(of: $0).isEmpty }
    }

    /// Runs `trigger`. Removes `markers` only if it finishes; otherwise throws
    /// `EraseIncompleteError` after deleting everything it could.
    @discardableResult
    public func erase(_ trigger: Trigger, markers: [Marker] = []) throws -> Result {
        var reasons: [String] = []
        let generation: EraseStamp
        do {
            generation = try EraseGeneration(paths: paths).bump(trigger.scopes)
        } catch {
            reasons.append("couldn't advance the erase generation (\(error))")
            generation = EraseGeneration(paths: paths).capture()
        }
        var removed = 0
        let home = paths.supportDirectory
        for target in targets(for: trigger) {
            // A linked directory above the target: not Vox's data, never followed.
            if SecureFile.firstSymlink(below: home, to: target.url.deletingLastPathComponent()) != nil { continue }
            // A link at the target itself goes as a link, without opening a lock through it.
            if SecureFile.isSymlink(target.url) {
                if (try? FileManager.default.removeItem(at: target.url)) != nil {
                    removed += 1
                } else {
                    reasons.append("couldn't remove \(target.url.lastPathComponent)")
                }
                continue
            }
            // Nothing to delete: don't create a directory just to lock in it.
            guard !items(of: target).isEmpty else { continue }
            let body = { () -> (removed: Int, left: [URL]) in
                let items = self.items(of: target)
                let left = items.filter { (try? FileManager.default.removeItem(at: $0)) == nil }
                return (items.count - left.count, left)
            }
            let outcome = (try? StoreLock.withLock(at: target.lock, body)) ?? body()
            removed += outcome.removed
            if !outcome.left.isEmpty {
                reasons.append("couldn't remove \(outcome.left.map(\.lastPathComponent).joined(separator: ", "))")
            }
        }
        guard reasons.isEmpty else { throw EraseIncompleteError(trigger: trigger, reasons: reasons) }
        for marker in markers { try? FileManager.default.removeItem(at: marker.url) }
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
            guard !SecureFile.isSymlink(directory) else { return [directory] }
            let names = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
            return names
                .filter { !$0.hasSuffix(PrivateDataFiles.lockSuffix) }
                .map { directory.appendingPathComponent($0) }
        }
    }
}

extension PrivateDataEraser {
    /// For callers that can't throw (`RecordingStore`): runs `body`, and
    /// reports a failure on stderr. The pending marker, if any, stays for the
    /// retry.
    static func reporting(_ body: () throws -> Void) -> Error? {
        do {
            try body()
            return nil
        } catch {
            FileHandle.standardError.write(Data("vox: \(error)\n".utf8))
            return error
        }
    }
}
