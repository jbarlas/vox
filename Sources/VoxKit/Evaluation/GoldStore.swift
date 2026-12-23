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
        /// An erase ran after the work began, or the file is from a newer Vox.
        case notSaved
    }

    /// Adds the case, or revises the one already saved for that session.
    /// `begunAt` is `EraseGeneration(paths:).capture()` from before the
    /// session text was read.
    @discardableResult
    public func save(_ newCase: GoldCase, begunAt: EraseStamp, now: Date = Date()) throws -> SaveOutcome {
        let ideal = newCase.ideal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ideal.isEmpty else { throw VoxError.config("An ideal output can't be empty") }
        let outcome = try store.update(begunAt: begunAt) { entries -> SaveOutcome in
            if let index = entries.firstIndex(where: { $0.id == newCase.id }) {
                var existing = entries[index]
                guard existing.ideal != ideal || existing.mode != newCase.mode else { return .unchanged(existing) }
                existing.ideal = ideal
                existing.mode = newCase.mode
                existing.source = newCase.source
                existing.revision += 1
                existing.revisedAt = now
                entries[index] = existing
                return .revised(existing)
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
        case .unchanged, .notSaved: break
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
        return true
    }

    /// Deletes every case and the log (Privacy & data's Delete).
    @discardableResult
    public func removeAll() throws -> Int {
        let stamp = EraseGeneration(paths: paths).capture()
        let outcome = try store.update(begunAt: stamp) { entries -> Int in
            let count = entries.count
            entries.removeAll()
            return count
        }
        _ = try? log.rotate(keepingNewest: 0)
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
