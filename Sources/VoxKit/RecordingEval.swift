import Foundation

/// `vox recordings eval`: re-transcribes every session with a kept recording
/// with two models and compares them — word error rate of B against A (A is
/// the reference), plus a word diff per session. Neither model is ground
/// truth; a high WER says the models disagree, the diffs say where.
public enum RecordingEval {
    public struct Session: Codable, Sendable, Equatable {
        public var id: UUID
        public var createdAt: Date
        public var audioDurationMs: Int?
        /// The model that transcribed the dictation at the time.
        public var originalModel: String
        public var textA: String?
        public var textB: String?
        public var errorA: String?
        public var errorB: String?
        public var score: WordDiff.Score?
        /// `WordDiff.render` of A → B.
        public var diff: String?

        public var wer: Double? { score?.wer }
    }

    public struct Report: Codable, Sendable, Equatable {
        public var modelA: String
        public var modelB: String
        /// Sessions in history with a kept recording, after `limit`.
        public var sessions: [Session]
        /// Every session counted together (A as the reference).
        public var total: WordDiff.Score
        public var compared: Int
        public var identical: Int
        public var failed: Int

        public var wer: Double { total.wer }
    }

    public typealias Transcribe = @Sendable (_ audio: URL, _ model: String) async throws -> String

    /// The sessions `run` would use: history entries with a recording,
    /// newest first.
    public static func candidates(entries: [SessionEntry], store: RecordingStore, limit: Int? = nil) -> [SessionEntry] {
        let kept = store.ids()
        let matching = entries.filter { kept.contains($0.id) }
        return limit.map { Array(matching.prefix(max(0, $0))) } ?? matching
    }

    /// All of model A first, then all of model B, so each model loads once.
    public static func run(
        entries: [SessionEntry],
        store: RecordingStore,
        modelA: String,
        modelB: String,
        limit: Int? = nil,
        transcribe: Transcribe,
        onProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil
    ) async -> Report {
        let chosen = candidates(entries: entries, store: store, limit: limit)
        let total = chosen.count * 2
        var done = 0
        func pass(_ model: String) async -> [UUID: Result<String, Error>] {
            var results: [UUID: Result<String, Error>] = [:]
            for entry in chosen {
                do {
                    let text = try await transcribe(store.url(for: entry.id), model)
                    results[entry.id] = .success(text.trimmingCharacters(in: .whitespacesAndNewlines))
                } catch {
                    results[entry.id] = .failure(error)
                }
                done += 1
                onProgress?(done, total)
            }
            return results
        }
        let a = await pass(modelA)
        let b = await pass(modelB)

        var sessions: [Session] = []
        var sum = WordDiff.Score()
        var compared = 0
        var identical = 0
        var failed = 0
        for entry in chosen {
            var session = Session(
                id: entry.id,
                createdAt: entry.startedAt ?? entry.createdAt,
                audioDurationMs: entry.audioDurationMs,
                originalModel: entry.model
            )
            switch a[entry.id] {
            case .success(let text)?: session.textA = text
            case .failure(let error)?: session.errorA = message(error)
            case nil: break
            }
            switch b[entry.id] {
            case .success(let text)?: session.textB = text
            case .failure(let error)?: session.errorB = message(error)
            case nil: break
            }
            if let textA = session.textA, let textB = session.textB {
                let ops = WordDiff.align(reference: textA, hypothesis: textB)
                let score = WordDiff.score(ops)
                session.score = score
                session.diff = WordDiff.render(ops)
                sum = sum + score
                compared += 1
                if score.edits == 0 { identical += 1 }
            } else {
                failed += 1
            }
            sessions.append(session)
        }
        return Report(
            modelA: modelA, modelB: modelB, sessions: sessions, total: sum,
            compared: compared, identical: identical, failed: failed
        )
    }

    static func message(_ error: Error) -> String {
        if let error = error as? VoxError {
            return [error.message, error.detail].compactMap { $0 }.joined(separator: ": ")
        }
        return error.localizedDescription
    }
}
