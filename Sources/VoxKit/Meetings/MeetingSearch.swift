import Foundation

/// A transcript's text folded for search (case- and diacritic-insensitive),
/// built once per transcript and reused for every query: the cheap check
/// that rules a line out before the exact match ranges are found in the
/// original text.
public struct FoldedTranscript: Sendable, Equatable {
    /// Each segment's text, folded, in segment order.
    public let lines: [String]
    /// Each speaker's label as shown ("Alex", "Speaker 2"), folded, by id.
    public let labels: [String: String]
    public let title: String

    public init(_ transcript: SpeakerTranscript, title: String? = nil) {
        lines = transcript.segments.map { Self.fold($0.text) }
        labels = Dictionary(transcript.speakers.map { ($0.id, Self.fold($0.label)) }, uniquingKeysWith: { first, _ in first })
        self.title = Self.fold(title ?? transcript.title ?? "")
    }

    public static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// One occurrence of the query in a segment's text, in characters from the
/// start of that text.
public struct TextMark: Sendable, Equatable, Hashable {
    public let start: Int
    public let length: Int

    public init(start: Int, length: Int) {
        self.start = start
        self.length = length
    }
}

/// An occurrence of the query in a transcript.
public struct TranscriptMatch: Sendable, Equatable {
    public let segment: Int
    public let mark: TextMark

    public init(segment: Int, mark: TextMark) {
        self.segment = segment
        self.mark = mark
    }
}

/// Search in one meeting (Find) and across meetings (the list's search
/// field). Pure functions: the Meetings pane runs them off the main actor.
public enum MeetingSearch {
    /// The query as searched: surrounding whitespace trimmed. Empty means no
    /// search.
    public static func needle(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Every occurrence of `needle` in `text`, ignoring case, diacritics and
    /// width, as character offsets into `text`.
    public static func marks(of needle: String, in text: String) -> [TextMark] {
        guard !needle.isEmpty else { return [] }
        var marks: [TextMark] = []
        var searchStart = text.startIndex
        var offset = 0
        var offsetIndex = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], range: searchStart..<text.endIndex) {
            offset += text.distance(from: offsetIndex, to: range.lowerBound)
            offsetIndex = range.lowerBound
            let length = text.distance(from: range.lowerBound, to: range.upperBound)
            marks.append(TextMark(start: offset, length: length))
            // An empty match can't happen (needle isn't empty), but never loop.
            searchStart = range.upperBound > range.lowerBound ? range.upperBound : text.index(after: range.lowerBound)
        }
        return marks
    }

    /// Find in a meeting: every occurrence in its lines' text, in order,
    /// limited to the speakers in `speakers` (all when `nil`).
    public static func matches(
        of query: String, in transcript: SpeakerTranscript, folded: FoldedTranscript, speakers: Set<String>? = nil
    ) -> [TranscriptMatch] {
        let needle = needle(query)
        guard !needle.isEmpty else { return [] }
        let foldedNeedle = FoldedTranscript.fold(needle)
        var result: [TranscriptMatch] = []
        for (index, segment) in transcript.segments.enumerated() {
            if let speakers, !speakers.contains(segment.speaker) { continue }
            if index < folded.lines.count, !folded.lines[index].contains(foldedNeedle) { continue }
            for mark in marks(of: needle, in: segment.text) {
                result.append(TranscriptMatch(segment: index, mark: mark))
            }
        }
        return result
    }

    /// The match to start from when opening a meeting at `segment`: the
    /// first at or after it, else the last before it.
    public static func matchIndex(atOrAfter segment: Int, in matches: [TranscriptMatch]) -> Int? {
        guard !matches.isEmpty else { return nil }
        return matches.firstIndex { $0.segment >= segment } ?? matches.count - 1
    }

    /// Next (`step` 1) or previous (-1), wrapping around.
    public static func step(_ current: Int?, by step: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let current else { return step >= 0 ? 0 : count - 1 }
        return ((current + step) % count + count) % count
    }

    // MARK: Across meetings

    /// What the list's search field searches in one meeting.
    public struct Searchable: Sendable {
        public let id: UUID
        public let title: String
        public let transcript: SpeakerTranscript
        public let folded: FoldedTranscript

        public init(id: UUID, title: String, transcript: SpeakerTranscript, folded: FoldedTranscript) {
            self.id = id
            self.title = title
            self.transcript = transcript
            self.folded = folded
        }
    }

    /// A line shown under a matching meeting in the list.
    public struct Snippet: Sendable, Equatable {
        public let segment: Int
        public let startMs: Int
        public let label: String
        /// The line's text, shortened around the first match when long.
        public let text: String
        /// Matches in `text`.
        public let marks: [TextMark]
        /// The speaker's name matched (the label is highlighted).
        public let labelMatched: Bool
    }

    public struct MeetingHit: Sendable, Equatable {
        public let id: UUID
        public let titleMarks: [TextMark]
        /// Lines whose text or speaker name matches.
        public let lineCount: Int
        public let snippets: [Snippet]
    }

    /// The list's search: meetings whose title, transcript text or a
    /// speaker's name matches, in the order given, each with up to
    /// `snippetLimit` lines.
    public static func search(_ query: String, in meetings: [Searchable], snippetLimit: Int = 2, snippetLength: Int = 90) -> [MeetingHit] {
        let needle = needle(query)
        guard !needle.isEmpty else { return [] }
        let foldedNeedle = FoldedTranscript.fold(needle)
        var hits: [MeetingHit] = []
        for meeting in meetings {
            let titleMarks = meeting.folded.title.contains(foldedNeedle) ? marks(of: needle, in: meeting.title) : []
            let matchedSpeakers = Set(meeting.folded.labels.filter { $0.value.contains(foldedNeedle) }.keys)
            var lineCount = 0
            var snippets: [Snippet] = []
            for (index, segment) in meeting.transcript.segments.enumerated() {
                let textHit = index < meeting.folded.lines.count ? meeting.folded.lines[index].contains(foldedNeedle) : false
                let labelHit = matchedSpeakers.contains(segment.speaker)
                guard textHit || labelHit else { continue }
                lineCount += 1
                guard snippets.count < snippetLimit else { continue }
                let (text, textMarks) = shortened(segment.text, around: textHit ? marks(of: needle, in: segment.text) : [], length: snippetLength)
                snippets.append(Snippet(
                    segment: index, startMs: segment.startMs, label: meeting.transcript.label(for: segment),
                    text: text, marks: textMarks, labelMatched: labelHit
                ))
            }
            if !titleMarks.isEmpty || lineCount > 0 {
                hits.append(MeetingHit(id: meeting.id, titleMarks: titleMarks, lineCount: lineCount, snippets: snippets))
            }
        }
        return hits
    }

    /// `text` cut to about `length` characters around its first mark, with
    /// "…" where it was cut, and the marks moved to match.
    static func shortened(_ text: String, around marks: [TextMark], length: Int) -> (String, [TextMark]) {
        let count = text.count
        guard count > length else { return (text, marks) }
        let anchor = marks.first?.start ?? 0
        var start = max(0, anchor - length / 3)
        start = min(start, count - length)
        let end = start + length
        let characters = Array(text)
        let prefix = start > 0 ? "…" : ""
        let suffix = end < count ? "…" : ""
        let body = String(characters[start..<end])
        let shift = prefix.count - start
        let moved = marks.compactMap { mark -> TextMark? in
            guard mark.start >= start, mark.start + mark.length <= end else { return nil }
            return TextMark(start: mark.start + shift, length: mark.length)
        }
        return (prefix + body + suffix, moved)
    }
}

/// A transcript row, or (with Only Matching Lines) the hidden lines between
/// two matching ones. Also the rows' scroll ids.
public enum TranscriptItem: Hashable, Sendable {
    case line(Int)
    case hidden(after: Int, count: Int)

    /// Every line, or just `visible` with the hidden runs between them.
    public static func items(count: Int, visible: [Int]?) -> [TranscriptItem] {
        guard let visible else { return (0..<count).map { .line($0) } }
        var items: [TranscriptItem] = []
        var next = 0
        for index in visible where index >= next && index < count {
            if index > next { items.append(.hidden(after: next - 1, count: index - next)) }
            items.append(.line(index))
            next = index + 1
        }
        if count > next, !visible.isEmpty { items.append(.hidden(after: next - 1, count: count - next)) }
        return items
    }
}
