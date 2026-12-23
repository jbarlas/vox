import Foundation

/// A whisper.cpp segment, on the recording's timeline.
public struct TimedSegment: Sendable, Equatable {
    public var text: String
    public var startMs: Int
    public var endMs: Int

    public init(text: String, startMs: Int, endMs: Int) {
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// What speech recognition hands the merge: the transcript, its segments,
/// and (when the engine reports tokens) per-word times.
public struct TimedTranscript: Sendable, Equatable {
    /// The segments' texts joined by single spaces (how `WhisperEngine`
    /// builds it); `words` index into `WordDiff.words(text)`.
    public var text: String
    public var segments: [TimedSegment]
    public var words: [TimedWord]?
    public var language: String?

    public init(text: String, segments: [TimedSegment], words: [TimedWord]?, language: String?) {
        self.text = text
        self.segments = segments
        self.words = words
        self.language = language
    }
}

/// Joins a transcript and diarization turns into speaker segments.
///
/// Every word goes to the turn its time overlaps most (the nearest turn if
/// it overlaps none), so a whisper segment that spans a speaker change is
/// split there (see `wordPieces` for the lone-word rules). A piece of one voice that
/// continues an unfinished sentence of the same voice (no `.`, `?` or `!`
/// yet) less than `joinGapMs` later joins it; a finished sentence starts a
/// new segment, so each segment stays a readable, seekable line. With no
/// word times, whole whisper segments are attributed instead.
public enum DiarizationMerge {
    public static let joinGapMs = 1500

    public static func merge(
        _ transcript: TimedTranscript,
        turns: [SpeakerTurn],
        joinGapMs: Int = DiarizationMerge.joinGapMs
    ) -> (speakers: [SpeakerTranscript.Speaker], segments: [SpeakerTranscript.Segment]) {
        let turns = turns.filter { $0.endMs > $0.startMs }.sorted { $0.startMs < $1.startMs }
        let pieces = wordPieces(transcript, turns: turns) ?? segmentPieces(transcript, turns: turns)

        // Join same-voice neighbours.
        var joined: [Piece] = []
        for piece in pieces {
            if var last = joined.last, last.speaker == piece.speaker, piece.startMs - last.endMs <= joinGapMs,
                !endsSentence(last.text)
            {
                last.text += " " + piece.text
                last.endMs = max(last.endMs, piece.endMs)
                joined[joined.count - 1] = last
            } else {
                joined.append(piece)
            }
        }

        // Renumber voices by first speech.
        var ids: [String: String] = [:]
        var speakers: [SpeakerTranscript.Speaker] = []
        let segments = joined.map { piece -> SpeakerTranscript.Segment in
            let key = piece.speaker ?? ""
            let id: String
            if let existing = ids[key] {
                id = existing
            } else {
                id = "S\(speakers.count + 1)"
                ids[key] = id
                speakers.append(SpeakerTranscript.Speaker(id: id))
            }
            return SpeakerTranscript.Segment(speaker: id, startMs: piece.startMs, endMs: piece.endMs, text: piece.text)
        }
        return (speakers, segments)
    }

    static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'”’)]")))
        guard let last = trimmed.last else { return false }
        return ".?!…".contains(last)
    }

    struct Piece: Equatable {
        /// The backend's voice id; `nil` when there were no turns at all.
        var speaker: String?
        var startMs: Int
        var endMs: Int
        var text: String
    }

    /// The voice of `[start, end)`: the turn overlapping it most, else the
    /// nearest one.
    static func speaker(startMs: Int, endMs: Int, turns: [SpeakerTurn]) -> String? {
        guard !turns.isEmpty else { return nil }
        var best: (overlap: Int, speaker: String)?
        for turn in turns {
            let overlap = min(endMs, turn.endMs) - max(startMs, turn.startMs)
            if overlap > 0, overlap > (best?.overlap ?? 0) { best = (overlap, turn.speaker) }
        }
        if let best { return best.speaker }
        // A zero-length word, or one in a gap between turns.
        let mid = (startMs + endMs) / 2
        return turns.min { distance(mid, $0) < distance(mid, $1) }?.speaker
    }

    private static func distance(_ ms: Int, _ turn: SpeakerTurn) -> Int {
        if ms < turn.startMs { return turn.startMs - ms }
        if ms >= turn.endMs { return ms - turn.endMs }
        return 0
    }

    static func segmentPieces(_ transcript: TimedTranscript, turns: [SpeakerTurn]) -> [Piece] {
        transcript.segments.compactMap { segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return Piece(
                speaker: speaker(startMs: segment.startMs, endMs: segment.endMs, turns: turns),
                startMs: segment.startMs, endMs: segment.endMs, text: text
            )
        }
    }

    /// A word's voice and how sure that is: the turn it overlaps most
    /// (`overlapMs` of it, out of a turn `turnMs` long), else the nearest
    /// turn with no overlap.
    struct Assignment: Equatable {
        var speaker: String?
        var overlapMs: Int
        var turnMs: Int
    }

    static func assign(startMs: Int, endMs: Int, turns: [SpeakerTurn]) -> Assignment {
        var best: (overlap: Int, turn: SpeakerTurn)?
        for turn in turns {
            let overlap = min(endMs, turn.endMs) - max(startMs, turn.startMs)
            if overlap > 0, overlap > (best?.overlap ?? 0) { best = (overlap, turn) }
        }
        if let best { return Assignment(speaker: best.turn.speaker, overlapMs: best.overlap, turnMs: best.turn.endMs - best.turn.startMs) }
        return Assignment(speaker: speaker(startMs: startMs, endMs: endMs, turns: turns), overlapMs: 0, turnMs: 0)
    }

    /// A turn shorter than this is too short to be a real reply on its own.
    static let shortTurnMs = 250

    /// `nil` when there are no word times, or they don't line up with the
    /// segments (then whole segments are attributed).
    ///
    /// Within each whisper segment, words are grouped into runs of one voice.
    /// Then two corrections, both from how real recordings fail:
    /// - A segment boundary is strong evidence of a turn change, and a word's
    ///   early `t0` often reaches back into the previous turn. So a lone word
    ///   at the start of a segment whose rest is another voice joins the rest
    ///   unless it is a finished utterance itself ("Yes."); a lone last word
    ///   joins the voice before it unless that voice had finished a sentence.
    /// - A lone word between two runs of one voice is jitter only when it
    ///   barely overlaps its own turn, or that turn is under `shortTurnMs`:
    ///   a short reply ("Yes.") in a turn of its own stays.
    /// Each piece's text runs from its first word to the next piece's first
    /// word, so punctuation and word-less text between words (a dash, "…")
    /// stay with the words before them and nothing is dropped.
    static func wordPieces(_ transcript: TimedTranscript, turns: [SpeakerTurn]) -> [Piece]? {
        guard let timed = transcript.words, !timed.isEmpty else { return nil }
        let words = WordDiff.words(transcript.text)
        let perSegment = transcript.segments.map { WordDiff.words($0.text).count }
        guard perSegment.reduce(0, +) == words.count, !words.isEmpty else { return nil }
        var timing: [Int: TimedWord] = [:]
        for word in timed where word.wordIndex < words.count { timing[word.wordIndex] = word }
        let text = transcript.text as NSString

        // Pieces as word ranges first; their text is cut once at the end.
        var ranges: [(words: Range<Int>, speaker: String?, startMs: Int, endMs: Int)] = []
        var first = 0
        for (segment, count) in zip(transcript.segments, perSegment) {
            defer { first += count }
            guard count > 0 else { continue }
            // Each word's time and voice. A word with no time of its own
            // sits where the previous one ended.
            var cursor = segment.startMs
            var spans: [(start: Int, end: Int, assignment: Assignment)] = []
            for index in first..<(first + count) {
                let start: Int
                let end: Int
                if let word = timing[index] {
                    start = max(word.t0Ms, cursor)
                    end = max(word.t1Ms, start)
                } else {
                    start = cursor
                    end = cursor
                }
                cursor = end
                spans.append((start, end, assign(startMs: start, endMs: end, turns: turns)))
            }
            // Runs of one voice.
            var runs: [(range: Range<Int>, speaker: String?)] = []
            for (offset, span) in spans.enumerated() {
                if let last = runs.last, last.speaker == span.assignment.speaker {
                    runs[runs.count - 1].range = last.range.lowerBound..<(offset + 1)
                } else {
                    runs.append((offset..<(offset + 1), span.assignment.speaker))
                }
            }
            func runEndsSentence(_ run: (range: Range<Int>, speaker: String?)) -> Bool {
                endsSentence(text.substring(with: NSRange(
                    location: words[first + run.range.upperBound - 1].utf16Range.lowerBound,
                    length: trailingEnd(after: first + run.range.upperBound - 1, in: words, text: text) - words[first + run.range.upperBound - 1].utf16Range.lowerBound
                )))
            }
            // A lone word between two runs of one voice: jitter, unless it
            // sits squarely in a real turn of its own.
            var index = 1
            while index < runs.count - 1 {
                let run = runs[index]
                let span = spans[run.range.lowerBound]
                let duration = max(span.end - span.start, 1)
                let weak = span.assignment.turnMs < shortTurnMs || span.assignment.overlapMs * 2 < duration
                if run.range.count == 1, runs[index - 1].speaker == runs[index + 1].speaker, weak {
                    let merged = runs[index - 1].range.lowerBound..<runs[index + 1].range.upperBound
                    runs.replaceSubrange((index - 1)...(index + 1), with: [(merged, runs[index - 1].speaker)])
                    index = max(1, index - 1)
                } else {
                    index += 1
                }
            }
            // Lone words at the segment's edges.
            if runs.count >= 2, runs[0].range.count == 1, runs[1].range.count > 1, !runEndsSentence(runs[0]) {
                runs[1].range = runs[0].range.lowerBound..<runs[1].range.upperBound
                runs.removeFirst()
            }
            if runs.count >= 2, runs[runs.count - 1].range.count == 1, runs[runs.count - 2].range.count > 1,
                !runEndsSentence(runs[runs.count - 2])
            {
                let last = runs.removeLast()
                runs[runs.count - 1].range = runs[runs.count - 1].range.lowerBound..<last.range.upperBound
            }
            for run in runs {
                ranges.append((
                    (first + run.range.lowerBound)..<(first + run.range.upperBound), run.speaker,
                    spans[run.range.lowerBound].start, spans[run.range.upperBound - 1].end
                ))
            }
        }
        var pieces: [Piece] = []
        for (offset, range) in ranges.enumerated() {
            let from = offset == 0 ? 0 : words[range.words.lowerBound].utf16Range.lowerBound
            let to = offset + 1 < ranges.count ? words[ranges[offset + 1].words.lowerBound].utf16Range.lowerBound : text.length
            let piece = text.substring(with: NSRange(location: from, length: to - from)).trimmingCharacters(in: .whitespacesAndNewlines)
            pieces.append(Piece(speaker: range.speaker, startMs: range.startMs, endMs: range.endMs, text: piece))
        }
        return pieces
    }

    /// Where the text after word `index` stops: the next word's start, or
    /// the end of the text (so a word's trailing punctuation counts).
    private static func trailingEnd(after index: Int, in words: [WordDiff.Word], text: NSString) -> Int {
        index + 1 < words.count ? words[index + 1].utf16Range.lowerBound : text.length
    }
}
