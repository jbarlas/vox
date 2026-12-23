import XCTest

@testable import VoxKit

/// The one tokenizer (`WordDiff.words`), index-carrying alignment, and
/// glossary matches that say where they matched. Synthetic text.
final class TranscriptWordIndexTests: XCTestCase {
    func testWordsCarryUTF16RangesIntoTheOriginalText() {
        let text = "  Ask 👩🏽‍💻 Zephyrine's,  café — ok\tnow"
        let words = WordDiff.words(text)
        XCTAssertEqual(words.map(\.display), ["Ask", "Zephyrine's,", "café", "ok", "now"], "emoji and dash have no key")
        XCTAssertEqual(words.map(\.key), ["ask", "zephyrine's", "café", "ok", "now"])
        let ns = text as NSString
        for word in words {
            let range = NSRange(location: word.utf16Range.lowerBound, length: word.utf16Range.count)
            XCTAssertEqual(ns.substring(with: range), word.display)
        }
    }

    func testTokensShimMatchesWords() {
        for text in ["", "  Ask 👩🏽‍💻 Zephyrine's,  café — ok\tnow", "'quoted' it's — … !", "Hello, - world. Ship it!"] {
            let words = WordDiff.words(text)
            let tokens = WordDiff.tokens(text)
            XCTAssertEqual(tokens.map(\.display), words.map(\.display))
            XCTAssertEqual(tokens.map(\.key), words.map(\.key))
        }
        XCTAssertEqual(WordDiff.tokens("'Quoted,' it's").map(\.key), ["quoted", "it's"])
    }

    func testWordsOfEmptyOrBlankText() {
        XCTAssertEqual(WordDiff.words(""), [])
        XCTAssertEqual(WordDiff.words(" \n\t "), [])
        XCTAssertEqual(WordDiff.words("— … !"), [])
    }

    func testIndexedAlignmentAgreesWithTheTextAlignment() {
        let reference = "Lightswitch build today, please"
        let hypothesis = "light switch build please now"
        let ref = WordDiff.words(reference)
        let hyp = WordDiff.words(hypothesis)
        let indexed = WordDiff.alignIndexed(reference: reference, hypothesis: hypothesis)
        let text = WordDiff.align(reference: reference, hypothesis: hypothesis)
        XCTAssertEqual(indexed.count, text.count)
        for (op, plain) in zip(indexed, text) {
            switch (op, plain) {
            case (.same(_, let h), .same(let word)): XCTAssertEqual(hyp[h].display, word)
            case (.substitute(let r, let h), .substitute(let old, let new)):
                XCTAssertEqual(ref[r].display, old)
                XCTAssertEqual(hyp[h].display, new)
            case (.insert(let h), .insert(let word)): XCTAssertEqual(hyp[h].display, word)
            case (.delete(let r), .delete(let word)): XCTAssertEqual(ref[r].display, word)
            default: XCTFail("\(op) vs \(plain)")
            }
        }
        // Every word on each side appears exactly once, in order.
        XCTAssertEqual(indexed.compactMap(\.referenceIndex), Array(ref.indices))
        XCTAssertEqual(indexed.compactMap(\.hypothesisIndex), Array(hyp.indices))
    }

    func testTextAlignmentIsUnchanged() {
        // The existing API (RecordingEval, the History diff) keeps its output.
        let ops = WordDiff.align(reference: "the cat sat", hypothesis: "the bat sat down")
        XCTAssertEqual(ops, [.same("the"), .substitute("cat", "bat"), .same("sat"), .insert("down")])
        XCTAssertEqual(WordDiff.render(ops), "the [-cat-] {+bat+} sat {+down+}")
        XCTAssertEqual(WordDiff.align(reference: "", hypothesis: ""), [])
        XCTAssertEqual(WordDiff.alignIndexed(reference: "a b", hypothesis: ""), [.delete(reference: 0), .delete(reference: 1)])
    }

    func testGlossaryMatchReturnsTheWordSpan() {
        let joined = LLMGlossary.match("Lightswitch", in: "check the light switch rollout")
        XCTAssertEqual(joined, LLMGlossary.Match(distance: 0, wordRange: 2..<4))
        let near = LLMGlossary.match("Zephyrine", in: "Ask zefirine, today")
        XCTAssertEqual(near?.wordRange, 1..<2)
        XCTAssertEqual(near?.distance, 0, "ph→f, y→i: sounds the same")
        XCTAssertEqual(LLMGlossary.match("Zephyrine", in: "Ask zefiriner, today")?.distance, 1)
        let words = WordDiff.words("Ask zefirine, today")
        XCTAssertEqual(words[near!.wordRange.lowerBound].display, "zefirine,")
    }

    func testGlossaryMatchIsNilWhenSpelledRightOrAbsent() {
        XCTAssertNil(LLMGlossary.match("Zephyrine", in: "Ask Zephyrine, today."))
        XCTAssertNil(LLMGlossary.match("Grafana", in: "nothing like it here"))
        XCTAssertNil(LLMGlossary.match("ab", in: "ab ab"), "too short to match loosely")
        XCTAssertNil(LLMGlossary.match("Zephyrine", in: ""))
    }

    func testGlossaryPrefersTheClosestThenEarliestSpan() {
        let match = LLMGlossary.match("Zephyrine", in: "zefiriner then zephyrine again")
        XCTAssertEqual(match, LLMGlossary.Match(distance: 0, wordRange: 2..<3), "same letters, different case, wins")
        let first = LLMGlossary.match("Lightswitch", in: "light switch and lightswitch")
        XCTAssertEqual(first?.wordRange, 0..<2)
    }

    func testFoldedWordsCanBeReusedAcrossTerms() {
        let folded = LLMGlossary.FoldedWords("ask zefirine about the light switch")
        let terms = ["Zephyrine", "Lightswitch", "Grafana"].map(LLMGlossary.FoldedTerm.init)
        let spans = terms.map { LLMGlossary.match($0, in: folded)?.wordRange }
        XCTAssertEqual(spans, [1..<2, 4..<6, nil])
    }
}
