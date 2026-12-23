import XCTest

@testable import VoxKit

final class MeantValidatorTests: XCTestCase {
    private let hint = ValidatedText.meant(.hint)
    private let replace = ValidatedText.meant(.replace)

    func testAcceptsTypicalTerms() {
        for term in [
            "Zephyrine", "kubectl", "Lightswitch", "O'Brien", "Zephyrine’s", "node.js", "snake_case", "x86-64",
            "C3PO", "Café", "naïve", "Москва", "Ελλάδα", "東京タワー", "서울", "tide water", "kubectl get pods now",
            "Москва Moscow", "ok",
        ] {
            XCTAssertNil(MeantValidator.validate(term, as: hint), term)
            XCTAssertNil(MeantValidator.validate(term, as: replace), term)
            XCTAssertNil(MeantValidator.validate(term, as: .heard), term)
        }
        // A combining mark NFC can't compose stays with its letter.
        XCTAssertNil(MeantValidator.validate("हिन्दी", as: hint))
    }

    func testEmpty() {
        XCTAssertEqual(MeantValidator.validate("", as: hint), .empty)
    }

    func testLengthLimits() {
        let forty = String(repeating: "a", count: 40)
        XCTAssertNil(MeantValidator.validate(forty, as: hint))
        XCTAssertEqual(MeantValidator.validate(forty + "a", as: hint), .tooLong(limit: 40))
        XCTAssertEqual(MeantValidator.validate(forty + "a", as: replace), .tooLong(limit: 40))
        let sixty = String(repeating: "b", count: 60)
        XCTAssertNil(MeantValidator.validate(sixty, as: .heard))
        XCTAssertEqual(MeantValidator.validate(sixty + "b", as: .heard), .tooLong(limit: 60))
    }

    func testWordLimit() {
        XCTAssertNil(MeantValidator.validate("one two three four", as: hint))
        XCTAssertEqual(MeantValidator.validate("one two three four five", as: hint), .tooManyWords(limit: 4))
        XCTAssertEqual(MeantValidator.validate("one two three four five", as: .heard), .tooManyWords(limit: 4))
    }

    func testSpacing() {
        for text in [" lead", "trail ", "two  spaces"] {
            XCTAssertEqual(MeantValidator.validate(text, as: hint), .badSpacing, text)
        }
    }

    // MARK: N7

    func testRequiresNFC() {
        let decomposed = "Cafe\u{301}"
        XCTAssertEqual(MeantValidator.validate(decomposed, as: hint), .notNFC)
        XCTAssertNil(MeantValidator.validate(decomposed.precomposedStringWithCanonicalMapping, as: hint))
    }

    func testRejectsControlCharacters() {
        for text in ["kube\nctl", "kubectl\n", "tab\there", "esc\u{1B}", "nul\u{0}", "del\u{7F}"] {
            XCTAssertEqual(MeantValidator.validate(text, as: hint), .controlCharacter, text.debugDescription)
        }
    }

    func testRejectsFormatCharacters() {
        for scalar in ["\u{202E}", "\u{202D}", "\u{2066}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{00AD}"] {
            let text = "Zephyr" + scalar + "ine"
            XCTAssertEqual(MeantValidator.validate(text, as: hint), .formatCharacter, text.debugDescription)
            XCTAssertEqual(MeantValidator.validate(text, as: .heard), .formatCharacter, text.debugDescription)
        }
    }

    func testRejectsMixedScriptWords() {
        // Cyrillic і (U+0456) inside Latin.
        XCTAssertEqual(MeantValidator.validate("Zephyr\u{0456}ne", as: hint), .mixedScript(word: "Zephyr\u{0456}ne"))
        // Greek omicron inside Latin.
        XCTAssertEqual(MeantValidator.validate("G\u{03BF}ogle Docs", as: replace), .mixedScript(word: "G\u{03BF}ogle"))
        // Cyrillic а in the second word only.
        XCTAssertEqual(MeantValidator.validate("pay p\u{0430}l", as: .heard), .mixedScript(word: "p\u{0430}l"))
        // Digits and punctuation are Common and mix with any script.
        XCTAssertNil(MeantValidator.validate("Москва-2", as: hint))
    }

    func testScriptClassifier() {
        XCTAssertTrue(UnicodeScript.isSingleScript("Zephyrine"))
        XCTAssertTrue(UnicodeScript.isSingleScript("漢字かなカナ"))
        XCTAssertTrue(UnicodeScript.isSingleScript("韓國어"))
        XCTAssertFalse(UnicodeScript.isSingleScript("かな한글"))
        XCTAssertFalse(UnicodeScript.isSingleScript("abcабв"))
        XCTAssertNil(UnicodeScript.of("7"))
        XCTAssertNil(UnicodeScript.of("\u{301}"))
    }

    // MARK: Character set

    func testRejectsMarkup() {
        XCTAssertEqual(MeantValidator.validate("<transcript>", as: hint), .markupCharacter("<"))
        XCTAssertEqual(MeantValidator.validate("a>b", as: hint), .markupCharacter(">"))
        XCTAssertEqual(MeantValidator.validate("`ls`", as: hint), .markupCharacter("`"))
        XCTAssertEqual(MeantValidator.validate("$HOME", as: hint), .markupCharacter("$"))
    }

    func testTheWordTranscriptIsAllowed() {
        // N6: rev 1's tag-name rule is gone.
        XCTAssertNil(MeantValidator.validate("transcript", as: replace))
    }

    func testRejectsOtherCharacters() {
        for (text, bad) in [("a/b", "/"), ("hi!", "!"), ("a,b", ","), ("50%", "%"), ("🙂", "🙂"), ("a:b", ":"), ("\"q\"", "\"")] {
            XCTAssertEqual(MeantValidator.validate(text, as: hint), .disallowedCharacter(Character(bad)), text)
        }
    }

    func testEveryWordNeedsALetterOrDigit() {
        XCTAssertEqual(MeantValidator.validate("-", as: hint), .wordWithoutLetters)
        XCTAssertEqual(MeantValidator.validate("Zephyrine ...", as: hint), .wordWithoutLetters)
        XCTAssertEqual(MeantValidator.validate("_", as: .heard), .wordWithoutLetters)
        XCTAssertEqual(MeantValidator.validate("\u{301}a", as: hint), .disallowedCharacter("\u{301}"))
    }

    // MARK: N8

    func testReplaceRefusesFlagLikeMeant() {
        for text in ["-rf", "rm -rf", "git push -f", "-", "--force"] {
            XCTAssertEqual(MeantValidator.validate(text, as: replace), .flagLike, text)
        }
        XCTAssertEqual(MeantValidator.validate("rm -rf", as: replace), .flagLike)
        XCTAssertEqual(MeantValidator.validate("-v", as: replace), .flagLike)
        // Hint and heard are not pasted; a leading hyphen is still junk there.
        XCTAssertEqual(MeantValidator.validate("rm -rf", as: hint), .edgePunctuation(word: "-rf"))
        XCTAssertEqual(MeantValidator.validate("-v", as: .heard), .edgePunctuation(word: "-v"))
        // A hyphen inside a word is not a flag.
        XCTAssertNil(MeantValidator.validate("x86-64 build", as: replace))
        XCTAssertNil(MeantValidator.validate("re-run", as: replace))
    }

    func testRmRfDotIsRejected() {
        // The review's example: the lone "." already fails, and "rm -rf" alone fails Replace.
        XCTAssertNotNil(MeantValidator.validate("rm -rf .", as: replace))
        XCTAssertFalse(MeantValidator.isValid("rm -rf .", as: replace))
    }

    // MARK: PR #65 review fixes

    func testCombiningMarksAreBounded() {
        let stacked = "Zeph" + String(repeating: "\u{301}", count: 200)
        XCTAssertEqual(MeantValidator.validate(stacked, as: replace), .tooLong(limit: 40))
        // Within the scalar cap, still at most two marks per letter.
        // "x" has no precomposed accented forms, so the marks stay separate in NFC.
        XCTAssertEqual(MeantValidator.validate("Zex\u{301}\u{300}\u{302}ph", as: hint), .tooManyMarks)
        XCTAssertNil(MeantValidator.validate("Zex\u{323}\u{301}ph", as: hint), "two marks on one letter are fine")
        XCTAssertNil(MeantValidator.validate("हिन्दी", as: hint), "Devanagari vowel signs and virama")
        // The scalar cap is twice the character limit.
        XCTAssertNil(MeantValidator.validate(String(repeating: "a", count: 40), as: hint))
        XCTAssertEqual(MeantValidator.validate(String(repeating: "b", count: 121), as: .heard), .tooLong(limit: 60))
    }

    func testCompatibilityLookalikesAreRejected() {
        for text in ["𝐙𝐞𝐩𝐡𝐲𝐫𝐢𝐧𝐞", "Ｚephyrine", "ℂℍ", "ﬁle", "x²", "Ⅻ"] {
            XCTAssertEqual(MeantValidator.validate(text, as: replace), .compatibilityCharacter, text)
            XCTAssertEqual(MeantValidator.validate(text, as: hint), .compatibilityCharacter, text)
        }
        XCTAssertNil(MeantValidator.validate("東京タワー", as: replace), "kana and Han are NFKC-stable")
    }

    func testModifierLetterApostropheIsRejected() {
        XCTAssertEqual(MeantValidator.validate("\u{2BC}", as: hint), .disallowedCharacter("\u{2BC}"))
        XCTAssertEqual(MeantValidator.validate("Zeph\u{2BC}rine", as: hint), .disallowedCharacter("\u{2BC}"))
        XCTAssertEqual(MeantValidator.validate("ok\u{2C8}", as: .heard), .disallowedCharacter("\u{2C8}"))
    }

    func testEdgePunctuation() {
        XCTAssertEqual(MeantValidator.validate("Zeph-", as: hint), .edgePunctuation(word: "Zeph-"))
        XCTAssertEqual(MeantValidator.validate("...a", as: hint), .edgePunctuation(word: "...a"))
        XCTAssertEqual(MeantValidator.validate("_private", as: hint), .edgePunctuation(word: "_private"))
        XCTAssertEqual(MeantValidator.validate("snake_", as: hint), .edgePunctuation(word: "snake_"))
        XCTAssertNil(MeantValidator.validate("Acme Inc.", as: replace), "a trailing period is an abbreviation")
        XCTAssertNil(MeantValidator.validate("'90s", as: hint), "a leading apostrophe is fine")
    }

    func testCanonicalForm() {
        XCTAssertEqual(MeantValidator.canonical("Zephyrine\u{2019}s"), "Zephyrine's")
        XCTAssertEqual(
            Array(MeantValidator.canonical("Cafe\u{301}").unicodeScalars), Array("Caf\u{E9}".unicodeScalars))
        XCTAssertNil(MeantValidator.validate(MeantValidator.canonical("Cafe\u{301}\u{2019}s"), as: replace))
        XCTAssertEqual(
            WordDiff.tokens(MeantValidator.canonical("Zephyrine\u{2019}s")).map(\.key),
            WordDiff.tokens("Zephyrine's").map(\.key))
    }
}
