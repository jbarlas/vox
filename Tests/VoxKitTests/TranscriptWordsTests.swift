import XCTest

@testable import VoxKit

/// whisper.cpp tokens → per-word times for R's words. All tokens synthetic.
final class TranscriptWordsTests: XCTestCase {
    private let eot: Int32 = 50256

    private func token(_ text: String, _ t0: Int, _ t1: Int, p: Float = 0.9, id: Int32 = 100, segment: Bool = false) -> WhisperToken {
        WhisperToken(text: text, id: id, p: p, t0Ms: t0, t1Ms: t1, startsSegment: segment)
    }

    func testGroupsAtLeadingSpacesAndMapsOntoRWords() {
        let tokens = [
            token(" Ask", 0, 300), token(" Zef", 300, 500, p: 0.4), token("ferin", 500, 800, p: 0.31),
            token(" about", 800, 1000), token(" it", 1000, 1100),
        ]
        let words = TranscriptWords.group(tokens: tokens, raw: "Ask Zefferin about it", eot: eot)
        XCTAssertEqual(words.map(\.wordIndex), [0, 1, 2, 3])
        XCTAssertEqual(words[1].t0Ms, 300)
        XCTAssertEqual(words[1].t1Ms, 800)
        XCTAssertEqual(words[1].p, 0.31, "a word's p is its least sure token")
    }

    func testMultiByteCharactersSplitAcrossTokensAreConcatenatedBeforeDecoding() {
        // "café" with "é" (C3 A9) split between two BPE tokens, and a CJK
        // character (E6 97 A5) split three ways.
        let tokens = [
            WhisperToken(bytes: Array(" caf".utf8) + [0xC3], id: 1, p: 0.8, t0Ms: 0, t1Ms: 200),
            WhisperToken(bytes: [0xA9], id: 2, p: 0.7, t0Ms: 200, t1Ms: 300),
            WhisperToken(bytes: [0x20, 0xE6], id: 3, p: 0.9, t0Ms: 400, t1Ms: 450),
            WhisperToken(bytes: [0x97], id: 4, p: 0.9, t0Ms: 450, t1Ms: 500),
            WhisperToken(bytes: [0xA5], id: 5, p: 0.6, t0Ms: 500, t1Ms: 600),
        ]
        let spoken = TranscriptWords.spokenWords(tokens: tokens, eot: eot)
        XCTAssertEqual(spoken.map(\.text), ["café", "日"])
        let words = TranscriptWords.group(tokens: tokens, raw: "café 日", eot: eot)
        XCTAssertEqual(words.map(\.wordIndex), [0, 1])
        XCTAssertEqual(words[0].t1Ms, 300)
        XCTAssertEqual(words[1].p, 0.6)
    }

    func testSpecialTokensAreSkipped() {
        let tokens = [
            token("[_BEG_]", 0, 0, id: eot + 1, segment: true),
            token("[_TT_0]", 0, 0, id: eot + 2),
            token(" Hello", 0, 400),
            token("[_TT_20]", 400, 400, id: eot + 22),
            token(" world", 400, 900),
            token("[_EOT_]", 900, 900, id: eot),
            // A special name below eot (unusual vocabulary): still skipped.
            token("[_SOT_]", 900, 900, id: 5),
        ]
        let words = TranscriptWords.group(tokens: tokens, raw: "Hello world", eot: eot)
        XCTAssertEqual(words, [
            TimedWord(wordIndex: 0, t0Ms: 0, t1Ms: 400, p: 0.9),
            TimedWord(wordIndex: 1, t0Ms: 400, t1Ms: 900, p: 0.9),
        ])
    }

    func testBlankAudioAnnotationIsNotAWord() {
        let blank = [token(" [", 0, 100), token("BL", 100, 200), token("ANK", 200, 300), token("_", 300, 400),
                     token("AUD", 400, 500), token("IO", 500, 600), token("]", 600, 700)]
        let speech = [token(" deploy", 1000, 1400), token(" now", 1400, 1700)]
        XCTAssertEqual(TranscriptWords.spokenWords(tokens: blank + speech, eot: eot).map(\.text), ["deploy", "now"])
        // R without the annotation: indices line up.
        let words = TranscriptWords.group(tokens: blank + speech, raw: "deploy now", eot: eot)
        XCTAssertEqual(words.map(\.wordIndex), [0, 1])
        XCTAssertEqual(words[0].t0Ms, 1000)
        // R that kept it: the annotation word simply has no timing.
        let kept = TranscriptWords.group(tokens: blank + speech, raw: "[BLANK_AUDIO] deploy now", eot: eot)
        XCTAssertEqual(kept.map(\.wordIndex), [1, 2])
    }

    func testPunctuationTokensCannotShiftIndices() {
        let tokens = [
            token(" Hello", 0, 300), token(",", 300, 320), token(" -", 320, 340),  // a lone dash: no word
            token(" world", 400, 700), token(".", 700, 720), token(" Ship", 800, 1000), token(" it", 1000, 1100),
            token("!", 1100, 1120),
        ]
        let raw = "Hello, - world. Ship it!"
        let words = TranscriptWords.group(tokens: tokens, raw: raw, eot: eot)
        XCTAssertEqual(WordDiff.words(raw).map(\.display), ["Hello,", "world.", "Ship", "it!"])
        XCTAssertEqual(words.map(\.wordIndex), [0, 1, 2, 3])
        XCTAssertEqual(words.map(\.t0Ms), [0, 400, 800, 1000])
        XCTAssertEqual(words[0].t1Ms, 320, "trailing punctuation belongs to its word")
    }

    func testANewSegmentStartsANewWordEvenWithoutASpace() {
        let tokens = [
            token(" first", 0, 500),
            token("[_BEG_]", 500, 500, id: eot + 1, segment: true),
            token("second", 600, 900),
        ]
        XCTAssertEqual(TranscriptWords.spokenWords(tokens: tokens, eot: eot).map(\.text), ["first", "second"])
        XCTAssertEqual(TranscriptWords.group(tokens: tokens, raw: "first second", eot: eot).map(\.wordIndex), [0, 1])
    }

    func testWordsTheTokensDontSpellAreLeftOut() {
        // R holds a word no token produced: everything else keeps its index.
        let tokens = [token(" one", 0, 100), token(" three", 200, 300)]
        let words = TranscriptWords.group(tokens: tokens, raw: "one two three", eot: eot)
        XCTAssertEqual(words.map(\.wordIndex), [0, 2])
        XCTAssertEqual(TranscriptWords.group(tokens: [], raw: "one two", eot: eot), [])
        XCTAssertEqual(TranscriptWords.group(tokens: tokens, raw: "", eot: eot), [])
    }

    func testTimesNeverRunBackwards() {
        let words = TranscriptWords.group(tokens: [token(" odd", 500, 400)], raw: "odd", eot: eot)
        XCTAssertEqual(words.first?.t1Ms, 500)
    }

    /// Budget (TECH-DESIGN §3.2): ≤ 2 ms p95 for 60 s of audio, about 180
    /// words and 300 tokens, in release. Here (debug) it is a loose bound on
    /// the fastest of several runs, not a p95: the fastest run is the one
    /// least disturbed by other work, so a loaded machine (which pushed a
    /// 50 ms p95 bound to 82 ms) can't fail it. The bound is ~20x today's
    /// debug time, so it still catches a real blow-up.
    func testGroupingSixtySecondsIsFast() {
        func input(_ count: Int) -> (tokens: [WhisperToken], text: String) {
            var tokens: [WhisperToken] = []
            var raw: [String] = []
            for i in 0..<count {
                let t = i * 330
                tokens.append(token(" word\(i)", t, t + 200, id: Int32(i)))
                if i % 2 == 0 { tokens.append(token("ing", t + 200, t + 300)) }
                raw.append(i % 2 == 0 ? "word\(i)ing" : "word\(i)")
            }
            return (tokens, raw.joined(separator: " "))
        }
        func fastest(_ input: (tokens: [WhisperToken], text: String)) -> Double {
            var best = Double.infinity
            for _ in 0..<7 {
                let start = DispatchTime.now().uptimeNanoseconds
                _ = TranscriptWords.group(tokens: input.tokens, raw: input.text, eot: eot)
                best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start))
            }
            return max(best, 1)
        }
        let sixtySeconds = input(180)
        XCTAssertEqual(TranscriptWords.group(tokens: sixtySeconds.tokens, raw: sixtySeconds.text, eot: eot).count, 180)
        let best = fastest(sixtySeconds) / 1e9
        XCTAssertLessThan(best, 0.25, "grouping 60 s of words took \(best * 1000) ms at best")
    }

    /// A two-hour meeting: ~20,000 words. Quadratic alignment needed ~3 GB
    /// and minutes here; the linear walk is well under a second.
    func testAMeetingLengthTranscriptAlignsInLinearTime() {
        var tokens: [WhisperToken] = []
        var raw: [String] = []
        for i in 0..<20_000 {
            let t = i * 360
            tokens.append(token(" w\(i)", t, t + 300, id: Int32(i % 50_000), segment: i % 25 == 0))
            // Every 997th word the text differs from the tokens (a
            // substitution), and every 1,999th the text drops a word.
            if i % 1999 == 0 { continue }
            raw.append(i % 997 == 0 ? "x\(i)" : "w\(i)")
        }
        let start = Date()
        let words = TranscriptWords.group(tokens: tokens, raw: raw.joined(separator: " "), eot: eot)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 5, "aligning took \(elapsed) s")
        XCTAssertEqual(words.count, raw.count, "every word of R is timed")
        XCTAssertEqual(words.map(\.wordIndex), Array(0..<raw.count))
        // Word 15,000 of the tokens is still timed correctly after many edits.
        let rIndex = raw.firstIndex(of: "w15000")!
        XCTAssertEqual(words[rIndex].t0Ms, 15_000 * 360)
    }

    func testTheLinearWalkMatchesTheFullAlignmentWhenDifferencesAreApart() {
        var ref: [String] = []
        var hyp: [String] = []
        for i in 0..<600 {
            ref.append("w\(i)")
            if i % 150 == 7 { hyp.append("other\(i)") }        // substitution
            else if i % 150 == 70 { continue }                   // deletion
            else { hyp.append("w\(i)") }
            if i % 150 == 120 { hyp.append("extra\(i)") }       // insertion
        }
        XCTAssertEqual(WordDiff.alignKeysLinear(reference: ref, hypothesis: hyp), WordDiff.alignKeysFull(reference: ref, hypothesis: hyp))
    }
}
