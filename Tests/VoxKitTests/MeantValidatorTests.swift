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
        for text in ["-rf", "rm -rf", "git push -f", "-", "--force"] where MeantValidator.validate(text, as: hint) == nil {
            XCTAssertEqual(MeantValidator.validate(text, as: replace), .flagLike, text)
        }
        XCTAssertEqual(MeantValidator.validate("rm -rf", as: replace), .flagLike)
        XCTAssertEqual(MeantValidator.validate("-v", as: replace), .flagLike)
        // Hint and heard are not pasted, so a flag shape is fine there.
        XCTAssertNil(MeantValidator.validate("rm -rf", as: hint))
        XCTAssertNil(MeantValidator.validate("-v", as: .heard))
        // A hyphen inside a word is not a flag.
        XCTAssertNil(MeantValidator.validate("x86-64 build", as: replace))
        XCTAssertNil(MeantValidator.validate("re-run", as: replace))
    }

    func testRmRfDotIsRejected() {
        // The review's example: the lone "." already fails, and "rm -rf" alone fails Replace.
        XCTAssertNotNil(MeantValidator.validate("rm -rf .", as: replace))
        XCTAssertFalse(MeantValidator.isValid("rm -rf .", as: replace))
    }
}
