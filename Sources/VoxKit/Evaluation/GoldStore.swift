import CryptoKit
import Foundation

/// One owner-approved ideal output for a real dictation: the gold corpus the
/// evaluation engine scores models and prompts against.
///
/// The raw transcript is copied in, so a case outlives the session-history
/// trim. Cases are private data derived from history: they live under the
/// support directory at 0600, are erased with history (`PrivateDataEraser`),
/// and are only ever sent to a model on this Mac (`EndpointLocality`).
public struct GoldCase: Codable, Sendable, Equatable, Identifiable {
    public enum Source: String, Codable, Sendable {
        /// "Mark as Ideal": the delivered output was already right.
        case marked
        /// The owner edited the output into the ideal.
        case edited
        /// `vox gold add`.
        case cli
    }

    /// The session it came from; one case per session.
    public var id: UUID
    public var createdAt: Date
    public var revisedAt: Date
    /// Bumped on every change to `ideal`; 1 for a new case.
    public var revision: Int
    /// What Vox heard (the mode's input).
    public var raw: String
    /// What the owner says the mode should have produced.
    public var ideal: String
    public var source: Source
    /// The mode the ideal is for (`smooth`, `email`, …).
    public var mode: String
    /// The app it was dictated into, when Insights recorded it.
    public var app: AppRef?
    /// The model that produced the delivered output, for reference.
    public var modelAtCapture: String?
    /// When the dictation happened.
    public var dictatedAt: Date?

    public init(
        id: UUID, createdAt: Date = Date(), revisedAt: Date? = nil, revision: Int = 1,
        raw: String, ideal: String, source: Source, mode: String,
        app: AppRef? = nil, modelAtCapture: String? = nil, dictatedAt: Date? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.revisedAt = revisedAt ?? createdAt
        self.revision = revision
        self.raw = raw
        self.ideal = ideal
        self.source = source
        self.mode = mode
        self.app = app
        self.modelAtCapture = modelAtCapture
        self.dictatedAt = dictatedAt
    }

    /// What the case is an example of: the mode, and the app when known
    /// ("smooth · Slack"). The engine reports per scenario.
    public var scenario: String {
        guard let name = app?.name ?? app?.bundleID, !name.isEmpty else { return mode }
        return "\(mode) · \(name)"
    }
}

/// One change to the gold corpus, in `evals/gold-log.jsonl`. Holds ids
/// and revisions only, never text.
public struct GoldEvent: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable { case added, revised, removed }
    public var at: Date
    public var action: Action
    public var caseID: UUID
    public var revision: Int
    public var mode: String

    /// Spelled out so snake_case round-trips (`case_id` ↔ `caseId`).
    enum CodingKeys: String, CodingKey {
        case at, action, revision, mode
        case caseID = "caseId"
    }

    public init(at: Date, action: Action, caseID: UUID, revision: Int, mode: String) {
        self.at = at
        self.action = action
        self.caseID = caseID
        self.revision = revision
        self.mode = mode
    }
}

/// The gold corpus: `evals/gold.json` (a `VersionedStore`) plus its change
/// log. Every write is generation-checked against history erases.
public struct GoldStore: Sendable {
    public static let schemaVersion = 1
    public let paths: VoxPaths

    public init(paths: VoxPaths) {
        self.paths = paths
    }

    var store: VersionedStore<GoldCase> {
        let files = paths.privateData
        return VersionedStore(file: files.goldFile, lockFile: files.goldLockFile, version: Self.schemaVersion, paths: paths)
    }

    var log: JSONLLog<GoldEvent> {
        let files = paths.privateData
        return JSONLLog(file: files.goldLog, lockFile: files.goldLogLockFile, paths: paths)
    }

    /// Every case, oldest first. Throws `UnreadableStoreError` for a file
    /// that can't be parsed (it is never written over).
    public func load() throws -> [GoldCase] { try store.load().entries }

    /// Every case, or none when the file is missing or unreadable.
    public func cases() -> [GoldCase] { store.entries() }

    public func ids() -> Set<UUID> { Set(cases().map(\.id)) }

    /// The corpus version: a short hash of every case's id and revision.
    /// It changes whenever a case is added, revised or removed, so a score
    /// can say which corpus it was computed on.
    public static func version(of cases: [GoldCase]) -> String {
        let key = cases.map { "\($0.id.uuidString):\($0.revision)" }.sorted().joined(separator: ",")
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    public enum SaveOutcome: Equatable, Sendable {
        case added(GoldCase)
        case revised(GoldCase)
        /// The same ideal was already saved.
        case unchanged(GoldCase)
        /// `.createOnly`, and an ideal was already saved (by the CLI, say):
        /// it is kept as it is.
        case alreadySaved(GoldCase)
        /// `.revise(expected:)`, and the saved ideal is no longer the
        /// revision the editor opened: it is kept as it is.
        case conflict(GoldCase)
        /// An erase ran after the work began, or the file is from a newer Vox.
        case notSaved
    }

    /// What `save` may do to an ideal already saved for the session.
    public enum SavePolicy: Equatable, Sendable {
        /// Add, or revise whatever is there (`vox gold add`).
        case upsert
        /// Add only ("Mark as Ideal"): never replace a saved ideal.
        case createOnly
        /// Revise the revision the editor opened (`nil`: it opened with none
        /// saved). Anything else saved meanwhile is kept, not overwritten.
        case revise(expected: Int?)
    }

    /// Adds the case, or revises the one already saved for that session as
    /// `policy` allows. A revision takes the new ideal, mode and raw
    /// transcript (a replaced original), and bumps `revision` when any of
    /// them changed. `begunAt` is `EraseGeneration(paths:).capture()` from
    /// before the session text was read.
    @discardableResult
    public func save(
        _ newCase: GoldCase, begunAt: EraseStamp, policy: SavePolicy = .upsert, now: Date = Date()
    ) throws -> SaveOutcome {
        let ideal = newCase.ideal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ideal.isEmpty else { throw VoxError.config("An ideal output can't be empty") }
        let outcome = try store.update(begunAt: begunAt) { entries -> SaveOutcome in
            if let index = entries.firstIndex(where: { $0.id == newCase.id }) {
                var existing = entries[index]
                switch policy {
                case .upsert: break
                case .createOnly: return .alreadySaved(existing)
                case .revise(let expected): if expected != existing.revision { return .conflict(existing) }
                }
                guard existing.ideal != ideal || existing.mode != newCase.mode || existing.raw != newCase.raw else {
                    return .unchanged(existing)
                }
                existing.ideal = ideal
                existing.mode = newCase.mode
                existing.raw = newCase.raw
                existing.source = newCase.source
                existing.revision += 1
                existing.revisedAt = now
                entries[index] = existing
                return .revised(existing)
            }
            if case .revise(.some) = policy {
                // The editor opened on a saved ideal that was removed
                // meanwhile: don't bring it back.
                return .notSaved
            }
            var added = newCase
            added.ideal = ideal
            added.createdAt = now
            added.revisedAt = now
            added.revision = 1
            entries.append(added)
            return .added(added)
        }
        guard let value = outcome.value else { return .notSaved }
        switch value {
        case .added(let saved): _ = try? log.append(GoldEvent(at: now, action: .added, caseID: saved.id, revision: saved.revision, mode: saved.mode), begunAt: begunAt)
        case .revised(let saved): _ = try? log.append(GoldEvent(at: now, action: .revised, caseID: saved.id, revision: saved.revision, mode: saved.mode), begunAt: begunAt)
        case .unchanged, .alreadySaved, .conflict, .notSaved: break
        }
        return value
    }

    /// Removes the case for `id`. Returns whether there was one.
    @discardableResult
    public func remove(_ id: UUID, now: Date = Date()) throws -> Bool {
        let stamp = EraseGeneration(paths: paths).capture()
        let outcome = try store.update(begunAt: stamp) { entries -> GoldCase? in
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
            return entries.remove(at: index)
        }
        guard let removed = outcome.value ?? nil else { return false }
        _ = try? log.append(GoldEvent(at: now, action: .removed, caseID: id, revision: removed.revision, mode: removed.mode), begunAt: stamp)
        // The models' rewrites of its transcript go with it.
        EvalResultsStore(paths: paths).removeOutputs(forCases: [id])
        PickStore(paths: paths).removePicks(forCases: [id])
        return true
    }

    /// Whether `gold.json` exists but can't be used (unparseable, or from a
    /// newer Vox): it still holds transcripts, so Privacy & data and
    /// `vox gold remove all` offer to delete it.
    public var hasUnusableFile: Bool {
        guard FileManager.default.fileExists(atPath: paths.privateData.goldFile.path) else { return false }
        guard let contents = try? store.load() else { return true }
        return contents.isReadOnly
    }

    /// Deletes every case and the log (Privacy & data's Delete). A file that
    /// can't be read, or is from a newer Vox, is deleted as a whole: it is
    /// still the owner's transcripts. Returns the cases it could count.
    @discardableResult
    public func removeAll() throws -> Int {
        let stamp = EraseGeneration(paths: paths).capture()
        var removed = 0
        if hasUnusableFile {
            let files = paths.privateData
            removed = cases().count
            try StoreLock.withLock(at: files.goldLockFile) {
                try? FileManager.default.removeItem(at: files.goldFile)
            }
        } else {
            let outcome = try store.update(begunAt: stamp) { entries -> Int in
                let count = entries.count
                entries.removeAll()
                return count
            }
            removed = outcome.value ?? 0
        }
        _ = try? log.rotate(keepingNewest: 0)
        EvalResultsStore(paths: paths).removeOutputs(forCases: nil)
        PickStore(paths: paths).removePicks(forCases: nil)
        return removed
    }

    /// Drops the app from every case dictated into it (`vox stats forget
    /// --app`, or forgetting an excluded app; `nil`, every app, for
    /// deleting all Insights data): the ideal stays, but nothing in the
    /// corpus says which app it came from.
    @discardableResult
    public func forgetApp(bundleID: String?) throws -> Int {
        let stamp = EraseGeneration(paths: paths).capture()
        let outcome = try store.update(begunAt: stamp) { entries -> Int in
            var count = 0
            for index in entries.indices where entries[index].app != nil {
                if let bundleID, entries[index].app?.bundleID?.caseInsensitiveCompare(bundleID) != .orderedSame { continue }
                entries[index].app = nil
                count += 1
            }
            return count
        }
        return outcome.value ?? 0
    }

    /// The change log, oldest first.
    public func events() -> [GoldEvent] { log.entries() }
}

extension GoldCase {
    /// A case from a session in history, or nil when the session can't be
    /// one: it failed, its mode failed (the output is the raw transcript),
    /// or there is no transcript. `mode` is the mode the ideal is for;
    /// `nil` uses the session's own mode.
    public init?(session: SessionEntry, ideal: String, source: Source, mode: String? = nil, app: AppRef? = nil) {
        guard session.success != false else { return nil }
        let raw = session.rawTranscript ?? session.transcript
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.init(
            id: session.id, raw: raw, ideal: ideal, source: source, mode: mode ?? session.mode,
            app: app, modelAtCapture: session.llmModel, dictatedAt: session.startedAt ?? session.createdAt
        )
    }
}
