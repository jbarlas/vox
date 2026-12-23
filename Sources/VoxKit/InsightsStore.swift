import Foundation

/// The app a dictation was started in.
public struct AppRef: Codable, Sendable, Equatable, Hashable {
    public var bundleID: String?
    public var name: String?

    public init(bundleID: String?, name: String?) {
        self.bundleID = bundleID
        self.name = name
    }

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundleId"
        case name
    }
}

/// Where a dictation was started from.
public enum InsightsSource: String, Codable, Sendable {
    case hotkey
    case popover
    /// The on-screen Vox pill's Start button. Never written as is: a row
    /// stores it as `"source":"popover","via":"pill"` (`InsightsRow.source`),
    /// because builds before the pill can't decode an unknown source, drop
    /// the row, and the next compaction rewrites the file without it.
    case pill
    case cli
    /// Recreated from `sessions.json` on first launch with Insights.
    case backfill
}

/// One dictation's stats. Deliberately carries no transcript text: this file
/// outlives `sessions.json` entries and has no reason to hold what was said.
///
/// Every field but `id` and `startedAt` is Optional so a row written by a
/// later build with fewer/more fields still decodes.
public struct InsightsRow: Codable, Sendable, Equatable, Identifiable {
    public static let currentVersion = 1

    public var v: Int?
    /// Same id as the `SessionEntry` for this dictation, which is how the
    /// analysis pass finds the transcript.
    public var id: UUID
    public var startedAt: Date
    public var audioMs: Int?
    public var stopReason: StopReason?
    /// `recording.silence_timeout_seconds` at the time, so trailing silence
    /// can be taken off speaking time for WPM.
    public var silenceTimeoutMs: Int?
    /// Words delivered (after the mode).
    public var words: Int?
    /// Words whisper.cpp produced (before the mode).
    public var rawWords: Int?
    /// Filler words found in the raw transcript.
    public var fillers: Int?
    public var app: AppRef?
    /// Where the dictation was started. Stored as a string (`storedSource`)
    /// plus `via`, so that:
    /// - a pill start is written as `popover` + `via: "pill"`, which builds
    ///   from before the pill still decode (and keep through a compaction);
    /// - a source this build doesn't know (written by a later one) still
    ///   decodes, reads as `nil`, and is written back unchanged.
    public var source: InsightsSource? {
        get {
            guard let storedSource else { return nil }
            if storedSource == InsightsSource.popover.rawValue, via == Self.viaPill { return .pill }
            return InsightsSource(rawValue: storedSource)
        }
        set {
            if newValue == .pill {
                storedSource = InsightsSource.popover.rawValue
                via = Self.viaPill
            } else {
                storedSource = newValue?.rawValue
                via = nil
            }
        }
    }
    /// The raw `source` value, kept verbatim even when unknown.
    public private(set) var storedSource: String?
    /// What a `popover`-recorded start actually came from: `"pill"`.
    public private(set) var via: String?
    static let viaPill = "pill"
    public var mode: String?
    public var modeKind: ModeDefinition.Kind?
    /// False when the mode failed and its fallback (the local cleanup, or
    /// the raw transcript) was delivered.
    public var success: Bool?

    enum CodingKeys: String, CodingKey {
        case v, id, startedAt, audioMs, stopReason, silenceTimeoutMs, words, rawWords, fillers, app
        case storedSource = "source"
        case via, mode, modeKind, success
    }

    public init(
        id: UUID = UUID(),
        startedAt: Date,
        audioMs: Int? = nil,
        stopReason: StopReason? = nil,
        silenceTimeoutMs: Int? = nil,
        words: Int? = nil,
        rawWords: Int? = nil,
        fillers: Int? = nil,
        app: AppRef? = nil,
        source: InsightsSource? = nil,
        mode: String? = nil,
        modeKind: ModeDefinition.Kind? = nil,
        success: Bool? = true
    ) {
        self.v = Self.currentVersion
        self.id = id
        self.startedAt = startedAt
        self.audioMs = audioMs
        self.stopReason = stopReason
        self.silenceTimeoutMs = silenceTimeoutMs
        self.words = words
        self.rawWords = rawWords
        self.fillers = fillers
        self.app = app
        self.source = source
        self.mode = mode
        self.modeKind = modeKind
        self.success = success
    }

    /// Built from a finished dictation. Only counts are kept from the text.
    public init(
        id: UUID,
        result: RecordResult,
        app: AppRef?,
        source: InsightsSource?,
        silenceTimeoutSeconds: Double?
    ) {
        self.init(
            id: id,
            startedAt: result.startedAt,
            audioMs: result.audioDurationMs,
            stopReason: result.stopReason,
            silenceTimeoutMs: silenceTimeoutSeconds.map { Int(($0 * 1000).rounded()) },
            words: InsightsText.wordCount(result.transcript),
            rawWords: InsightsText.wordCount(result.rawTranscript),
            fillers: TextCleanup.fillerCount(in: result.rawTranscript),
            app: app,
            source: source,
            mode: result.mode,
            modeKind: result.modeKind,
            success: result.modeError == nil
        )
    }

    /// Recreated from an existing session-history entry. Returns `nil` for an
    /// entry that never produced a transcript (a failed recording).
    public init?(backfilling entry: SessionEntry, silenceTimeoutSeconds: Double?) {
        let raw = entry.rawTranscript ?? entry.transcript
        guard entry.audioDurationMs != nil || !raw.isEmpty else { return nil }
        guard !(entry.transcript.isEmpty && raw.isEmpty) else { return nil }
        self.init(
            id: entry.id,
            startedAt: entry.startedAt ?? entry.createdAt,
            audioMs: entry.audioDurationMs,
            stopReason: entry.stopReason,
            silenceTimeoutMs: silenceTimeoutSeconds.map { Int(($0 * 1000).rounded()) },
            words: InsightsText.wordCount(entry.transcript.isEmpty ? raw : entry.transcript),
            rawWords: InsightsText.wordCount(raw),
            fillers: TextCleanup.fillerCount(in: raw),
            app: nil,
            source: .backfill,
            mode: entry.mode,
            modeKind: entry.modeKind,
            success: entry.success ?? true
        )
    }
}

/// The LLM pass's verdict on one dictation, plus the owner's spot-check
/// marks. Append-only: the latest line for an id wins.
public struct AnalysisRecord: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable {
        case analyzed
        /// Gave up after `InsightsAnalyzer.maxAttempts`.
        case failed
        /// Tried and failed, will be tried again.
        case retry
        /// Could not be analysed (the transcript is gone from history, or was
        /// empty).
        case skipped
    }

    /// Where `category` came from.
    public enum CategorySource: String, Codable, Sendable {
        /// The analysis pass, reading the transcript.
        case llm
        /// A later LLM pass over the stored topic and summary only.
        case llmFromSummary
        /// Set by hand in Insights.
        case user
    }

    public var v: Int?
    public var id: UUID
    public var status: Status
    /// High-level category from `insights.categories` (see
    /// `InsightsCategories`). Optional: records written before categories
    /// existed have none and fall back to keyword rules.
    public var category: String?
    public var categorySource: CategorySource?
    /// Free-form, lowercase, 1–3 words: the detail under the category.
    public var topic: String?
    /// One line, for the scannable Recent sessions list and search.
    public var summary: String?
    public var llmModel: String?
    public var analyzedAt: Date?
    public var attempts: Int?
    public var error: String?
    /// Spot-check marks: `true` correct, `false` wrong, `nil` unmarked.
    public var topicVerdict: Bool?
    public var summaryVerdict: Bool?
    public var categoryVerdict: Bool?
    /// The category `categoryVerdict` was given to; the mark only counts
    /// while the session is still in that category.
    public var categoryJudged: String?

    public init(
        id: UUID,
        status: Status,
        topic: String? = nil,
        summary: String? = nil,
        llmModel: String? = nil,
        analyzedAt: Date? = Date(),
        attempts: Int? = nil,
        error: String? = nil,
        topicVerdict: Bool? = nil,
        summaryVerdict: Bool? = nil,
        category: String? = nil,
        categorySource: CategorySource? = nil
    ) {
        self.v = 1
        self.id = id
        self.status = status
        self.topic = topic
        self.summary = summary
        self.llmModel = llmModel
        self.analyzedAt = analyzedAt
        self.attempts = attempts
        self.error = error
        self.topicVerdict = topicVerdict
        self.summaryVerdict = summaryVerdict
        self.category = category
        self.categorySource = categorySource
    }

    /// Settled: nothing more for the analyzer to do with this id.
    public var isTerminal: Bool { status != .retry }
}

/// The two Insights files: `insights.jsonl` (stats) and
/// `insights-analysis.jsonl` (LLM results). Both are append-only JSON lines
/// guarded by one cross-process `FileLock`. Corrupt lines are skipped, never
/// fatal: losing Insights must never break a dictation.
public final class InsightsStore: @unchecked Sendable {
    public let paths: VoxPaths

    public init(paths: VoxPaths = VoxPaths()) {
        self.paths = paths
    }

    // MARK: Stats rows

    public func append(_ row: InsightsRow) throws {
        try withLock { try appendLine(row, to: paths.insightsFile) }
    }

    public func rows() -> [InsightsRow] {
        (try? withLock { readLines(InsightsRow.self, from: paths.insightsFile) }) ?? []
    }

    // MARK: Analysis

    public func appendAnalysis(_ record: AnalysisRecord) throws {
        try withLock { try appendLine(record, to: paths.insightsAnalysisFile) }
    }

    /// Latest record per id.
    public func analyses() -> [UUID: AnalysisRecord] {
        let records = (try? withLock { readLines(AnalysisRecord.self, from: paths.insightsAnalysisFile) }) ?? []
        return Self.latest(records)
    }

    static func latest(_ records: [AnalysisRecord]) -> [UUID: AnalysisRecord] {
        var byID: [UUID: AnalysisRecord] = [:]
        for record in records { byID[record.id] = record }
        return byID
    }

    // MARK: Maintenance

    /// Drops rows older than `retentionDays` (nil keeps everything), drops
    /// analyses whose row is gone, and collapses the analysis file to one line
    /// per id. Rewrites both files atomically.
    public func compact(retentionDays: Int?, now: Date = Date()) throws {
        try withLock {
            var rows = readLines(InsightsRow.self, from: paths.insightsFile)
            if let retentionDays {
                let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
                rows.removeAll { $0.startedAt < cutoff }
            }
            let ids = Set(rows.map(\.id))
            let analyses = Self.latest(readLines(AnalysisRecord.self, from: paths.insightsAnalysisFile))
                .values
                .filter { ids.contains($0.id) }
                .sorted { ($0.analyzedAt ?? .distantPast) < ($1.analyzedAt ?? .distantPast) }
            try writeLines(rows, to: paths.insightsFile)
            try writeLines(analyses, to: paths.insightsAnalysisFile)
        }
    }

    /// Removes both Insights files. Session history is not touched.
    public func deleteAll() throws {
        try withLock {
            try paths.createSupportDirectories()
            for url in [paths.insightsFile, paths.insightsAnalysisFile]
            where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            // Keeps the next launch from backfilling what was just deleted.
            FileManager.default.createFile(atPath: paths.insightsBackfillMarker.path, contents: Data())
        }
    }

    /// Removes rows (and their analyses) matching `predicate`.
    public func forget(where predicate: (InsightsRow) -> Bool) throws {
        try withLock {
            let rows = readLines(InsightsRow.self, from: paths.insightsFile)
            let kept = rows.filter { !predicate($0) }
            let ids = Set(kept.map(\.id))
            let analyses = readLines(AnalysisRecord.self, from: paths.insightsAnalysisFile).filter { ids.contains($0.id) }
            try writeLines(kept, to: paths.insightsFile)
            try writeLines(analyses, to: paths.insightsAnalysisFile)
        }
    }

    /// Removes every topic/summary, keeping the stats.
    public func forgetAnalyses() throws {
        try withLock {
            if FileManager.default.fileExists(atPath: paths.insightsAnalysisFile.path) {
                try FileManager.default.removeItem(at: paths.insightsAnalysisFile)
            }
        }
    }

    /// The first time Insights runs, creates stats rows from whatever is in
    /// `sessions.json` (with no app). Returns how many rows were added.
    @discardableResult
    public func backfillIfNeeded(from entries: () -> [SessionEntry], silenceTimeoutSeconds: Double?) throws -> Int {
        try withLock {
            guard !FileManager.default.fileExists(atPath: paths.insightsBackfillMarker.path) else { return 0 }
            let existing = Set(readLines(InsightsRow.self, from: paths.insightsFile).map(\.id))
            let entries = entries()
            // An empty (or momentarily unreadable) history is retried on the
            // next launch rather than marked done.
            guard !entries.isEmpty else { return 0 }
            let added = entries
                .compactMap { InsightsRow(backfilling: $0, silenceTimeoutSeconds: silenceTimeoutSeconds) }
                .filter { !existing.contains($0.id) }
                .sorted { $0.startedAt < $1.startedAt }
            for row in added { try appendLine(row, to: paths.insightsFile) }
            try paths.createSupportDirectories()
            FileManager.default.createFile(atPath: paths.insightsBackfillMarker.path, contents: Data())
            return added.count
        }
    }

    // MARK: File plumbing

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileLock.withLock(at: paths.insightsLockFile, body)
    }

    private func appendLine<T: Encodable>(_ value: T, to url: URL) throws {
        try paths.createSupportDirectories()
        var data = try Self.makeEncoder().encode(value)
        data.append(0x0A)
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    /// Reads every decodable line. The whole file is first decoded as one
    /// JSON array (one decoder pass, much faster than a decoder per line);
    /// only if some line is corrupt does it fall back to line by line,
    /// skipping the bad ones.
    private func readLines<T: Decodable>(_ type: T.Type, from url: URL) -> [T] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        let lines = data.split(separator: 0x0A)
        guard !lines.isEmpty else { return [] }
        let decoder = Self.makeDecoder()
        var array = Data(capacity: data.count + lines.count + 2)
        array.append(0x5B)  // [
        for (index, line) in lines.enumerated() {
            if index > 0 { array.append(0x2C) }  // ,
            array.append(contentsOf: line)
        }
        array.append(0x5D)  // ]
        if let all = try? decoder.decode([T].self, from: array) { return all }
        return lines.compactMap { line in try? decoder.decode(T.self, from: Data(line)) }
    }

    /// Dates are written as epoch seconds (a plain number decodes far faster
    /// than an ISO-8601 string); ISO-8601 strings written by earlier builds
    /// still read.
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode((date.timeIntervalSince1970 * 1000).rounded() / 1000)
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: seconds)
            }
            let text = try container.decode(String.self)
            guard let date = ISO8601.date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Bad date \(text)")
            }
            return date
        }
        return decoder
    }

    private func writeLines<T: Encodable>(_ values: [T], to url: URL) throws {
        try paths.createSupportDirectories()
        let encoder = Self.makeEncoder()
        var data = Data()
        for value in values {
            data.append(try encoder.encode(value))
            data.append(0x0A)
        }
        try data.write(to: url, options: .atomic)
    }
}
