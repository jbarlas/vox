import Foundation

/// What an erase covered (TECH-DESIGN FR-7.3; review R2-B1). Each scope has
/// its own counter, so deleting kept audio never drops a history-derived
/// write and vice versa.
public enum EraseScope: String, Sendable, CaseIterable {
    /// Data derived from session history: suggestions, corrections,
    /// decisions, rule stats, words sidecars, issues. `VOX_HOME/erase.history`.
    case history
    /// Flagged issue audio copied from kept recordings. `VOX_HOME/erase.audio`.
    case audio
    /// The evaluation engine's cached outputs and run log, deleted on their
    /// own (Delete results, `vox eval reset`), so a batch still running
    /// can't write them back. `VOX_HOME/erase.evalResults`.
    case evalResults
}

/// The erase generations captured when a piece of work began.
public struct EraseStamp: Sendable, Equatable, Hashable {
    public var history: Int
    public var audio: Int
    public var evalResults: Int

    public init(history: Int = 0, audio: Int = 0, evalResults: Int = 0) {
        self.history = history
        self.audio = audio
        self.evalResults = evalResults
    }

    public subscript(scope: EraseScope) -> Int {
        switch scope {
        case .history: history
        case .audio: audio
        case .evalResults: evalResults
        }
    }
}

/// Per-scope erase counters, incremented under `erase.lock` by
/// `PrivateDataEraser`, and only for a real erase: an explicit user deletion,
/// or a recordings-off sweep that actually found something to delete. A
/// routine sweep with nothing to delete bumps nothing (review R2-B1).
///
/// A store write captures `capture()` when its work begins (before it reads
/// the session, recording or transcript it derives from) and passes it to the
/// store, which re-reads the generations under its own lock and drops the
/// write if an erase of a scope it depends on ran in between. History stores
/// check `.history`; the flag-time audio copy checks both.
///
/// The eraser bumps *before* it deletes each store's files under that store's
/// lock, so a racing write either commits before the deletion (and is deleted)
/// or sees the new generation (and is dropped). This is `RecordingStore.commit`'s
/// pattern and needs no nesting of locks. Counters, not timestamps, so a clock
/// change can't block writes.
public struct EraseGeneration: Sendable {
    public let files: PrivateDataFiles

    public init(paths: VoxPaths) {
        self.files = PrivateDataFiles(paths: paths)
    }

    /// Stands for a counter file that exists but can't be read. A write
    /// stamped with a real value before the file went bad is dropped (the
    /// value changed); one stamped since is allowed, so a counter that stays
    /// broken can't block every write. The next bump replaces the file.
    public static let unreadable = -1

    /// One scope's generation; 0 when no erase of it has run, `unreadable`
    /// when the file exists but can't be read. Read without the lock: the
    /// file is replaced atomically.
    public func current(_ scope: EraseScope) -> Int {
        let url = files.eraseGenerationFile(scope)
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        guard let data = try? Data(contentsOf: url),
            let text = String(data: data, encoding: .utf8),
            let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), value >= 0
        else { return Self.unreadable }
        return value
    }

    /// Every scope's generation, to capture when work begins.
    public func capture() -> EraseStamp {
        EraseStamp(history: current(.history), audio: current(.audio), evalResults: current(.evalResults))
    }

    /// Whether a write that began at `stamp`, and depends on `scopes`, may
    /// still commit. Call it under the store's own lock.
    public func permitsWrite(begunAt stamp: EraseStamp, scopes: Set<EraseScope>) -> Bool {
        scopes.allSatisfy { current($0) == stamp[$0] }
    }

    /// Increments each of `scopes` under `erase.lock`; returns the new stamp.
    @discardableResult
    public func bump(_ scopes: Set<EraseScope>) throws -> EraseStamp {
        try StoreLock.withLock(at: files.eraseLockFile) {
            for scope in EraseScope.allCases where scopes.contains(scope) {
                let next = max(current(scope), 0) &+ 1
                try SecureFile.writeAtomically(Data("\(next)\n".utf8), to: files.eraseGenerationFile(scope))
            }
            return capture()
        }
    }
}
