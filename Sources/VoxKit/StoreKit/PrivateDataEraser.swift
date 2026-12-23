import Foundation

/// An erase that didn't finish: the erase generation couldn't be bumped (so
/// a write already in flight may still land), or a target couldn't be
/// removed. Everything else was still deleted, and the pending marker keeps
/// what's left, to be retried with backoff (`PrivateDataEraser.resumePending`).
public struct EraseIncompleteError: Error, CustomStringConvertible, Equatable {
    public let trigger: PrivateDataEraser.Trigger
    public let reasons: [String]

    public var description: String {
        "Vox couldn't finish deleting private data (\(trigger.rawValue)): \(reasons.joined(separator: "; "))"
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
/// | `.historyCleared` | `vocab/suggestions.json`, `vocab/corrections.jsonl`, `vocab/decisions.jsonl`, `vocab/rule-stats.json`, all of `issues/`, `evals/gold.json`, `evals/gold-log.jsonl`, `evals/outputs.json`, `evals/runs.jsonl`, `evals/picks.json` | `vocab/rules.json` (owner decision) |
/// | `.recordingsDeleted`, `.flaggedClipsDeleted` | `issues/audio/` | |
/// | `.evalResultsDeleted` | `evals/outputs.json`, `evals/runs.jsonl` | `evals/gold.json`, `evals/prompts.json` |
///
/// `words/` is not a target: `SessionHistory.clear()` deletes the sidecars
/// itself, inside the history lock, atomically with the history (`WordsStore`).
/// Anything in `words/` by the time the eraser runs belongs to a dictation
/// saved after the clear. `.historyCleared` must only run once history is empty.
///
/// **Order.** Each erase first bumps its scopes' erase generations
/// (`.historyCleared`: history and audio; `.recordingsDeleted`: audio only),
/// so a write that began earlier is dropped at commit, then deletes each
/// target under that target's own lock, one lock at a time. It never nests
/// locks, and its callers call it after releasing theirs (review R2-S1): the
/// allowed sequence is `sessions.lock` (released) → `erase.lock` (released) →
/// each store lock in turn. Call it only for a real erase; `RecordingStore.sweep`
/// skips it when a recordings-off sweep finds nothing to delete (review R2-B1).
///
/// **Crash safety and retries.** A caller writes a pending marker
/// (`markPending`) inside its own critical section, before it deletes
/// anything, and passes it to `erase`, which removes it once everything is
/// gone. The marker records what's left: whether the bump happened, and the
/// items not yet removed (all targets, after a crash). `resumePending` (run by
/// every recordings sweep: each launch, each `vox record`, and daily in the
/// app) retries **only that**: it bumps again only if the bump never
/// succeeded, and deletes only the items that failed, so a retry never drops
/// or deletes data saved after the erase. Retries back off (`retryDelays`)
/// and stop after `maxAttempts`; the marker then stays as a persistent
/// failure (`persistentFailures()`, logged, shown in Privacy & data, where
/// `retryAbandoned()` starts over). Store writes never run retries, so a
/// lasting failure can't block or drop them.
///
/// Lock files are never deleted. Nothing is followed through a symbolic link
/// below the support directory: a link at a target is removed as a link, and
/// a target under a linked directory is left alone (it isn't Vox's data).
public struct PrivateDataEraser: Sendable {
    public enum Trigger: String, Sendable, CaseIterable, Codable {
        case historyCleared
        case recordingsDeleted
        /// Privacy & data's (or `vox issues`') Delete flagged clips.
        case flaggedClipsDeleted
        /// The Evaluation pane's (or Privacy & data's) Delete results, and
        /// `vox eval reset`.
        case evalResultsDeleted

        /// The erase generations this trigger bumps.
        public var scopes: Set<EraseScope> {
            switch self {
            case .historyCleared: [.history, .audio]
            case .recordingsDeleted, .flaggedClipsDeleted: [.audio]
            case .evalResultsDeleted: [.evalResults]
            }
        }
    }

    public struct Result: Sendable, Equatable {
        /// The erase generations after this call.
        public var generation: EraseStamp
        /// Files and directories removed.
        public var removed: Int
    }

    /// One pending erase: a file `erase.pending.<trigger>.<uuid>` in the
    /// support directory holding its `MarkerState`.
    public struct Marker: Sendable, Equatable {
        public let trigger: Trigger
        public let url: URL
    }

    /// What a pending erase still has to do.
    public struct MarkerState: Codable, Sendable, Equatable {
        /// The erase generations were advanced for this erase.
        public var bumped = false
        /// Items still to delete, relative to the support directory; `nil`
        /// means every target (the erase never ran: a crash). That full
        /// erase also deletes anything saved between the clear and the
        /// recovery; a crash-only window, and the safe direction to err in.
        public var remaining: [String]?
        /// Failed attempts so far.
        public var attempts = 0
        /// Not retried before this (backoff, or a fresh erase still running).
        public var nextAttemptAt: Date?
        /// Retries stopped: a persistent failure, until `retryAbandoned()`.
        public var gaveUp = false
        public var lastError: String?

        public init() {}
    }

    /// A pending erase that stopped retrying.
    public struct PersistentFailure: Sendable, Equatable {
        public var trigger: Trigger
        public var attempts: Int
        public var remaining: [String]
        public var lastError: String?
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
    /// Attempts in all (the first erase included) before a failure is persistent.
    public static let maxAttempts = 4
    /// The wait after the 1st, 2nd, 3rd failed attempt.
    public static let retryDelays: [TimeInterval] = [60, 5 * 60, 30 * 60]
    /// A fresh marker isn't resumed by another process for this long: its own
    /// erase is most likely still running.
    public static let freshGrace: TimeInterval = 120
    /// A retry claims its marker for this long, so two processes don't run it at once.
    static let claimLease: TimeInterval = 600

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
                Target(kind: .file(files.goldFile), lock: files.goldLockFile),
                Target(kind: .file(files.goldLog), lock: files.goldLogLockFile),
                Target(kind: .file(files.evalOutputsFile), lock: files.evalOutputsLockFile),
                Target(kind: .file(files.evalRunsLog), lock: files.evalRunsLockFile),
                Target(kind: .file(files.picksFile), lock: files.picksLockFile),
            ]
        case .recordingsDeleted, .flaggedClipsDeleted:
            return [Target(kind: .contents(of: files.issuesAudioDirectory), lock: files.issuesLockFile)]
        case .evalResultsDeleted:
            return [
                Target(kind: .file(files.evalOutputsFile), lock: files.evalOutputsLockFile),
                Target(kind: .file(files.evalRunsLog), lock: files.evalRunsLockFile),
            ]
        }
    }

    // MARK: - Markers

    /// Records that `trigger` is about to run. Takes no lock, so a caller can
    /// write it inside its own critical section. One file per call, so
    /// concurrent erases never remove each other's marker.
    public func markPending(_ trigger: Trigger, now: Date = Date()) throws -> Marker {
        let url = paths.supportDirectory.appendingPathComponent("\(Self.markerPrefix)\(trigger.rawValue).\(UUID().uuidString)")
        var state = MarkerState()
        state.nextAttemptAt = now.addingTimeInterval(Self.freshGrace)
        try SecureFile.writeAtomically(VoxJSON.encoder().encode(state), to: url)
        return Marker(trigger: trigger, url: url)
    }

    /// Drops a marker whose erase is no longer wanted (the clear itself failed).
    public func discard(_ marker: Marker) {
        _ = try? StoreLock.withLock(at: files.eraseLockFile) { try? FileManager.default.removeItem(at: marker.url) }
    }

    /// Every pending erase, in progress, backing off or given up.
    public func pendingMarkers() -> [Marker] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.supportDirectory.path)) ?? []
        return names.sorted().compactMap { name in
            guard name.hasPrefix(Self.markerPrefix) else { return nil }
            let rest = name.dropFirst(Self.markerPrefix.count)
            guard let trigger = Trigger(rawValue: String(rest.prefix { $0 != "." })) else { return nil }
            return Marker(trigger: trigger, url: paths.supportDirectory.appendingPathComponent(name))
        }
    }

    /// A marker's state. An unreadable (or empty) marker means "never ran".
    public func state(of marker: Marker) -> MarkerState {
        (try? Data(contentsOf: marker.url)).flatMap { try? VoxJSON.decoder().decode(MarkerState.self, from: $0) } ?? MarkerState()
    }

    /// Pending erases that stopped retrying. Privacy & data shows them.
    public func persistentFailures() -> [PersistentFailure] {
        pendingMarkers().compactMap { marker in
            let state = state(of: marker)
            guard state.gaveUp else { return nil }
            return PersistentFailure(
                trigger: marker.trigger, attempts: state.attempts,
                remaining: state.remaining ?? targets(for: marker.trigger).map { relative($0.url) },
                lastError: state.lastError
            )
        }
    }

    /// Starts given-up erases over (Privacy & data's Try again), then retries them now.
    @discardableResult
    public func retryAbandoned(now: Date = Date()) throws -> [Trigger] {
        for marker in pendingMarkers() {
            updateState(of: marker) { state in
                guard state.gaveUp else { return }
                state.gaveUp = false
                state.attempts = 0
                state.nextAttemptAt = nil
            }
        }
        return try resumePending(now: now)
    }

    /// Retries every pending erase that is due: one whose process died
    /// before it finished (after `freshGrace`), or a failed one whose backoff
    /// has passed. Only what's left is redone (see the type's docs). Call it
    /// holding no store lock. Cheap when there is none: one directory
    /// listing. Throws the first failure after trying them all; a failure
    /// that reaches `maxAttempts` is logged and becomes persistent.
    @discardableResult
    public func resumePending(now: Date = Date()) throws -> [Trigger] {
        var finished: [Trigger] = []
        var firstError: Error?
        for marker in pendingMarkers() {
            // Claim it under erase.lock, so a second process doesn't retry it too.
            var claimed: MarkerState?
            updateState(of: marker) { state in
                guard !state.gaveUp, (state.nextAttemptAt ?? .distantPast) <= now else { return }
                claimed = state
                state.nextAttemptAt = now.addingTimeInterval(Self.claimLease)
            }
            guard let state = claimed else { continue }
            do {
                try run(marker.trigger, marker: marker, state: state, now: now)
                finished.append(marker.trigger)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
        return finished
    }

    /// Rewrites a marker's state under `erase.lock`, only if it still exists
    /// (so a late update never brings back a finished erase's marker).
    func updateState(of marker: Marker, _ change: (inout MarkerState) -> Void) {
        _ = try? StoreLock.withLock(at: files.eraseLockFile) {
            guard FileManager.default.fileExists(atPath: marker.url.path) else { return }
            var state = state(of: marker)
            let before = state
            change(&state)
            guard state != before else { return }
            try? SecureFile.writeAtomically(VoxJSON.encoder().encode(state), to: marker.url)
        }
    }

    // MARK: - Erase

    /// Whether anything `trigger` would erase exists now.
    public func hasData(for trigger: Trigger) -> Bool {
        targets(for: trigger).contains { !items(of: $0).isEmpty }
    }

    /// Runs `trigger` now: bumps, then deletes every target. Removes `markers`
    /// if it finishes. Otherwise it keeps (or, given none, writes) a marker
    /// holding what's left, for `resumePending` to retry with backoff, and
    /// throws `EraseIncompleteError` after deleting everything it could.
    @discardableResult
    public func erase(_ trigger: Trigger, markers: [Marker] = [], now: Date = Date()) throws -> Result {
        try run(trigger, marker: markers.first, state: MarkerState(), now: now, extraMarkers: Array(markers.dropFirst()))
    }

    @discardableResult
    private func run(
        _ trigger: Trigger, marker: Marker?, state: MarkerState, now: Date, extraMarkers: [Marker] = []
    ) throws -> Result {
        var reasons: [String] = []
        var bumped = state.bumped
        var generation = EraseGeneration(paths: paths).capture()
        if !bumped {
            do {
                generation = try EraseGeneration(paths: paths).bump(trigger.scopes)
                bumped = true
            } catch {
                reasons.append("couldn't advance the erase generation (\(error))")
            }
        }
        let (removed, left) = delete(trigger, only: state.remaining)
        if !left.isEmpty {
            reasons.append("couldn't remove \(left.joined(separator: ", "))")
        }
        if reasons.isEmpty {
            for marker in [marker].compactMap({ $0 }) + extraMarkers {
                _ = try? StoreLock.withLock(at: files.eraseLockFile) { try? FileManager.default.removeItem(at: marker.url) }
            }
            return Result(generation: generation, removed: removed)
        }

        // Keep what's left for a retry.
        let error = EraseIncompleteError(trigger: trigger, reasons: reasons)
        let attempts = state.attempts + 1
        let gaveUp = attempts >= Self.maxAttempts
        let record = { (target: inout MarkerState) in
            target.bumped = bumped
            target.remaining = left
            target.attempts = attempts
            target.gaveUp = gaveUp
            target.lastError = error.description
            target.nextAttemptAt = gaveUp ? nil : now.addingTimeInterval(Self.retryDelays[min(attempts, Self.retryDelays.count) - 1])
        }
        if let marker {
            updateState(of: marker, record)
        } else if let created = try? markPending(trigger, now: now) {
            updateState(of: created, record)
        }
        for extra in extraMarkers { discard(extra) }
        let note = gaveUp
            ? "vox: \(error). Giving up after \(attempts) attempts; Privacy & data shows what's left."
            : "vox: \(error). Will try again."
        FileHandle.standardError.write(Data((note + "\n").utf8))
        throw error
    }

    /// Deletes every target of `trigger` (or, with `only`, just those items),
    /// each under its own lock. Returns how many items went and the relative
    /// paths that couldn't be removed.
    private func delete(_ trigger: Trigger, only: [String]?) -> (removed: Int, left: [String]) {
        var removed = 0
        var left: [String] = []
        let home = paths.supportDirectory
        let wanted = only.map { Set($0) }
        for target in targets(for: trigger) {
            // A linked directory above the target: not Vox's data, never followed.
            if SecureFile.firstSymlink(below: home, to: target.url.deletingLastPathComponent()) != nil { continue }
            // A link at the target itself goes as a link, without opening a lock through it.
            if SecureFile.isSymlink(target.url) {
                guard wanted?.contains(relative(target.url)) ?? true else { continue }
                if (try? FileManager.default.removeItem(at: target.url)) != nil { removed += 1 } else { left.append(relative(target.url)) }
                continue
            }
            let select = { () -> [URL] in
                let items = self.items(of: target)
                guard let wanted else { return items }
                return items.filter { wanted.contains(self.relative($0)) }
            }
            // Nothing to delete: don't create a directory just to lock in it.
            guard !select().isEmpty else { continue }
            let body = { () -> (removed: Int, left: [URL]) in
                let items = select()
                let failed = items.filter { (try? FileManager.default.removeItem(at: $0)) == nil }
                return (items.count - failed.count, failed)
            }
            let outcome = (try? StoreLock.withLock(at: target.lock, body)) ?? body()
            removed += outcome.removed
            left += outcome.left.map(relative)
        }
        return (removed, left)
    }

    func relative(_ url: URL) -> String {
        let home = paths.supportDirectory.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : path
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
    /// For callers that can't throw (`RecordingStore`): runs `body` and
    /// returns its error (the eraser has already logged it).
    static func reporting(_ body: () throws -> Void) -> Error? {
        do {
            try body()
            return nil
        } catch {
            return error
        }
    }
}
