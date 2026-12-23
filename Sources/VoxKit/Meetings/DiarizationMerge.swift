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
/// split there. A lone word wedged between two runs of the same voice is
/// timing jitter, not a turn, and joins them. A piece of one voice that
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

    /// `nil` when there are no word times, or they don't line up with the
    /// segments (then whole segments are attributed).
    static func wordPieces(_ transcript: TimedTranscript, turns: [SpeakerTurn]) -> [Piece]? {
        guard let timed = transcript.words, !timed.isEmpty else { return nil }
        let words = WordDiff.words(transcript.text)
        let perSegment = transcript.segments.map { WordDiff.words($0.text).count }
        guard perSegment.reduce(0, +) == words.count else { return nil }
        var timing: [Int: TimedWord] = [:]
        for word in timed where word.wordIndex < words.count { timing[word.wordIndex] = word }
        let text = transcript.text as NSString

        var pieces: [Piece] = []
        var first = 0
        for (segment, count) in zip(transcript.segments, perSegment) {
            defer { first += count }
            guard count > 0 else { continue }
            // Each word's time and voice. A word with no time of its own
            // sits where the previous one ended.
            var cursor = segment.startMs
            var spans: [(start: Int, end: Int, speaker: String?)] = []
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
                spans.append((start, end, speaker(startMs: start, endMs: end, turns: turns)))
            }
            // Runs of one voice.
            var runs: [(range: Range<Int>, speaker: String?)] = []
            for (offset, span) in spans.enumerated() {
                if let last = runs.last, last.speaker == span.speaker {
                    runs[runs.count - 1].range = last.range.lowerBound..<(offset + 1)
                } else {
                    runs.append((offset..<(offset + 1), span.speaker))
                }
            }
            // A one-word run between two runs of the same voice is jitter.
            var index = 1
            while index < runs.count - 1 {
                if runs[index].range.count == 1, runs[index - 1].speaker == runs[index + 1].speaker {
                    let merged = runs[index - 1].range.lowerBound..<runs[index + 1].range.upperBound
                    runs.replaceSubrange((index - 1)...(index + 1), with: [(merged, runs[index - 1].speaker)])
                    index = max(1, index - 1)
                } else {
                    index += 1
                }
            }
            for run in runs {
                let firstWord = words[first + run.range.lowerBound]
                let lastWord = words[first + run.range.upperBound - 1]
                let range = NSRange(location: firstWord.utf16Range.lowerBound, length: lastWord.utf16Range.upperBound - firstWord.utf16Range.lowerBound)
                pieces.append(Piece(
                    speaker: run.speaker,
                    startMs: spans[run.range.lowerBound].start,
                    endMs: spans[run.range.upperBound - 1].end,
                    text: text.substring(with: range)
                ))
            }
        }
        return pieces
    }
}
