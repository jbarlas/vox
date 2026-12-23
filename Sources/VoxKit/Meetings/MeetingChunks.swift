import Foundation

/// A long recording goes through speech recognition in chunks of about
/// `chunkSeconds`, so whisper's working memory (its mel spectrogram, tokens
/// and timings) stays the size of one chunk however long the meeting is.
/// Each cut is placed at the quietest moment near the target, so it lands
/// between words, and the chunks' transcripts are joined back onto the
/// recording's timeline.
public enum MeetingChunks {
    public static let chunkSeconds: Double = 600
    /// How far either side of a target a cut may move to find quiet.
    public static let searchSeconds: Double = 5
    static let frameSeconds: Double = 0.02

    /// Sample offsets where each chunk starts; the first is 0. A recording
    /// shorter than 1.5 chunks is one chunk.
    public static func starts(
        samples: [Float],
        sampleRate: Double,
        chunkSeconds: Double = MeetingChunks.chunkSeconds,
        searchSeconds: Double = MeetingChunks.searchSeconds
    ) -> [Int] {
        let chunk = Int(chunkSeconds * sampleRate)
        let search = Int(searchSeconds * sampleRate)
        let frame = max(1, Int(frameSeconds * sampleRate))
        guard chunk > 0 else { return [0] }
        var starts = [0]
        var target = chunk
        while samples.count - target > chunk / 2 {
            let low = max(starts.last! + chunk / 2, target - search)
            let high = min(samples.count - frame, target + search)
            var best = target
            var bestEnergy = Float.greatestFiniteMagnitude
            var position = low
            while position <= high {
                var energy: Float = 0
                for index in position..<(position + frame) { energy += samples[index] * samples[index] }
                if energy < bestEnergy {
                    bestEnergy = energy
                    best = position
                }
                position += frame
            }
            starts.append(best)
            target = best + chunk
        }
        return starts
    }

    /// The chunks' transcripts as one, on the recording's timeline: texts
    /// joined by single spaces (as `TimedTranscript.text` expects), times
    /// shifted by each chunk's offset, word indices shifted by the words
    /// before it.
    public static func join(_ parts: [(offsetMs: Int, transcript: TimedTranscript)]) -> TimedTranscript {
        var texts: [String] = []
        var segments: [TimedSegment] = []
        var words: [TimedWord] = []
        var anyWords = false
        var wordOffset = 0
        var language: String?
        for (offsetMs, transcript) in parts {
            let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            language = language ?? transcript.language
            guard !text.isEmpty else { continue }
            texts.append(text)
            segments += transcript.segments.map {
                TimedSegment(text: $0.text, startMs: $0.startMs + offsetMs, endMs: $0.endMs + offsetMs)
            }
            if let timed = transcript.words {
                anyWords = true
                words += timed.map {
                    TimedWord(wordIndex: $0.wordIndex + wordOffset, t0Ms: $0.t0Ms + offsetMs, t1Ms: $0.t1Ms + offsetMs, p: $0.p)
                }
            }
            wordOffset += WordDiff.words(text).count
        }
        return TimedTranscript(text: texts.joined(separator: " "), segments: segments, words: anyWords ? words : nil, language: language)
    }
}
