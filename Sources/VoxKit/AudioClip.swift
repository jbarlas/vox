import Foundation

/// Which samples a clip of a recording covers. Pure arithmetic, shared by
/// `Retranscriber`'s clip range and its tests.
public enum AudioClip {
    /// The samples in `milliseconds` of a recording with `sampleCount`
    /// samples at `sampleRate`, clamped to the recording. Empty when the
    /// clip lies outside it.
    public static func sampleRange(milliseconds: Range<Int>, sampleRate: Double, sampleCount: Int) -> Range<Int> {
        func sample(_ ms: Int) -> Int {
            min(max(0, Int((Double(ms) * sampleRate / 1000).rounded())), sampleCount)
        }
        let lower = sample(milliseconds.lowerBound)
        return lower..<max(lower, sample(milliseconds.upperBound))
    }

    /// Word times from a clipped transcription, moved onto the recording's
    /// timeline.
    public static func shift(_ words: [TimedWord], byMs offset: Int) -> [TimedWord] {
        words.map { TimedWord(wordIndex: $0.wordIndex, t0Ms: $0.t0Ms + offset, t1Ms: $0.t1Ms + offset, p: $0.p) }
    }
}
