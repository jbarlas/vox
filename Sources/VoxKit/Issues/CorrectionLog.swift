import Foundation

/// One owner correction, a line of `vocab/corrections.jsonl` (TECH-DESIGN
/// §4.4). Lane 1a writes only `entry: "flag"` events: the optional "What did
/// you say?" answer on a flag, kept as ground truth (G) and never turned into
/// a rule. `CorrectionService` (lane 2a) adds the classified events; fields
/// it adds must be Optional, and lines this build can't read are kept by
/// `JSONLLog`.
public struct CorrectionEvent: Codable, Sendable, Equatable, Identifiable {
    /// `history_edit | cli | bubble | flag`.
    public struct Entry: RawRepresentable, Codable, Sendable, Hashable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        public static let historyEdit = Entry(rawValue: "history_edit")
        public static let cli = Entry(rawValue: "cli")
        public static let bubble = Entry(rawValue: "bubble")
        public static let flag = Entry(rawValue: "flag")
    }

    public var id: UUID
    public var session: UUID
    public var entry: Entry
    public var at: Date
    /// The text the owner corrected (O for a flag).
    public var before: String
    /// `output` or `raw`.
    public var beforeIs: String
    /// What the owner typed: G.
    public var after: String
    public var rHash: String?
    /// Classified spans (lane 2a). Empty for a flag: ground truth only.
    public var spans: [Span]?
    public var rewrite: Bool?
    public var mode: String?
    public var model: String?

    public struct Span: Codable, Sendable, Equatable {
        public var `class`: String
        public var heard: String?
        public var meant: String?
        public var remembered: Bool?
    }

    public init(
        id: UUID = UUID(), session: UUID, entry: Entry, at: Date = Date(),
        before: String, beforeIs: String, after: String, rHash: String?,
        spans: [Span]? = [], rewrite: Bool? = nil, mode: String?, model: String?
    ) {
        self.id = id
        self.session = session
        self.entry = entry
        self.at = at
        self.before = before
        self.beforeIs = beforeIs
        self.after = after
        self.rHash = rHash
        self.spans = spans
        self.rewrite = rewrite
        self.mode = mode
        self.model = model
    }
}

extension PrivateDataFiles {
    /// `vocab/corrections.jsonl`, under its own lock, history-scoped.
    public var correctionLog: JSONLLog<CorrectionEvent> {
        JSONLLog(file: correctionsLog, lockFile: correctionsLockFile, paths: paths)
    }
}
