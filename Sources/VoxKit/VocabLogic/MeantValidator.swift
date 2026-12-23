import Foundation

/// Which text is being validated, and for what (TECH-DESIGN §7.4).
public enum ValidatedText: Sendable, Equatable {
    /// The spelling Vox would write: a candidate's or rule's `meant`.
    case meant(MeantValidator.Strategy)
    /// The phrase a rule matches in the transcript. Up to 60 characters.
    case heard
}

/// The gate every `meant` (and a rule's `heard`) must pass before it can
/// become a candidate or a rule (FR-1.4, §5.6 step 5, TECH-DESIGN §7.4 with
/// review notes N7 and N8). The strings end up in whisper.cpp prompts, LLM
/// glossaries and, for Replace, in text pasted into any app, so the allowed
/// alphabet is narrow and the checks are on Unicode scalars, not on what a
/// string looks like.
public enum MeantValidator {
    public enum Strategy: Sendable, Equatable {
        /// `meant` only biases transcription (prompt or glossary).
        case hint
        /// `meant` is written over the heard phrase in the delivered text.
        case replace
    }

    public enum Rejection: Error, Sendable, Equatable {
        case empty
        /// Not in Unicode Normalization Form C (N7). Normalize with
        /// `precomposedStringWithCanonicalMapping` and validate again.
        case notNFC
        case tooLong(limit: Int)
        case tooManyWords(limit: Int)
        /// Leading, trailing or doubled spaces.
        case badSpacing
        /// A control character (`Cc`): newline, tab, escape, NUL.
        case controlCharacter
        /// A format character (`Cf`): bidi override, zero-width space or joiner (N7).
        case formatCharacter
        /// `<`, `>`, a backtick or `$`.
        case markupCharacter(Character)
        /// Anything outside letters, digits, space, `-`, `'`, `.`, `_`.
        case disallowedCharacter(Character)
        /// A word with no letter or digit ("-", "...").
        case wordWithoutLetters
        /// A word whose letters come from more than one script, like a
        /// Cyrillic "і" inside a Latin "Zephyrіne" (N7).
        case mixedScript(word: String)
        /// Replace only: `meant` starts with "-" or contains " -", so it could
        /// read as a command-line flag if pasted into a terminal (N8).
        case flagLike
    }

    public static let meantCharacterLimit = 40
    public static let heardCharacterLimit = 60
    public static let wordLimit = 4

    /// Allowed punctuation. U+2019 is the apostrophe macOS's smart quotes
    /// type ("Zephyrine’s"); it is treated exactly like `'`.
    static let allowedPunctuation: Set<Unicode.Scalar> = ["-", "'", "\u{2019}", ".", "_"]
    static let markup: Set<Unicode.Scalar> = ["<", ">", "`", "$"]

    /// nil when `text` is acceptable as `kind`.
    public static func validate(_ text: String, as kind: ValidatedText) -> Rejection? {
        guard !text.isEmpty else { return .empty }
        // Characters that are never allowed are reported before NFC, so a
        // zero-width joiner is named for what it is.
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control: return .controlCharacter
            case .format: return .formatCharacter
            default: break
            }
            if markup.contains(scalar) { return .markupCharacter(Character(scalar)) }
        }
        // Scalars, not `==`: Swift's String equality is canonical equivalence,
        // so "e\u{301}" == "é" and a plain comparison would accept NFD.
        guard text.unicodeScalars.elementsEqual(text.precomposedStringWithCanonicalMapping.unicodeScalars) else {
            return .notNFC
        }

        let limit = kind == .heard ? heardCharacterLimit : meantCharacterLimit
        guard text.count <= limit else { return .tooLong(limit: limit) }

        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        guard !words.contains(where: \.isEmpty) else { return .badSpacing }
        guard words.count <= wordLimit else { return .tooManyWords(limit: wordLimit) }

        for word in words {
            var hasLetterOrDigit = false
            var previousWasLetter = false
            for scalar in word.unicodeScalars {
                let category = scalar.properties.generalCategory
                if isLetter(category) || category == .decimalNumber {
                    hasLetterOrDigit = true
                    previousWasLetter = isLetter(category)
                } else if isCombiningMark(category), previousWasLetter {
                    continue  // A vowel sign or accent on a letter (NFC can't always compose it).
                } else if allowedPunctuation.contains(scalar) {
                    previousWasLetter = false
                } else {
                    return .disallowedCharacter(Character(scalar))
                }
            }
            guard hasLetterOrDigit else { return .wordWithoutLetters }
            guard UnicodeScript.isSingleScript(String(word)) else { return .mixedScript(word: String(word)) }
        }

        if case .meant(.replace) = kind, text.hasPrefix("-") || text.contains(" -") {
            return .flagLike
        }
        return nil
    }

    public static func isValid(_ text: String, as kind: ValidatedText) -> Bool {
        validate(text, as: kind) == nil
    }

    private static func isLetter(_ category: Unicode.GeneralCategory) -> Bool {
        switch category {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    private static func isCombiningMark(_ category: Unicode.GeneralCategory) -> Bool {
        category == .nonspacingMark || category == .spacingMark
    }
}

/// A coarse Unicode script classifier for the mixed-script check. Swift's
/// standard library has no Script property, so letters are classified by
/// block. Only the distinction matters: digits, punctuation and combining
/// marks are Common or Inherited and never conflict, and Han may mix with
/// kana (Japanese) or Hangul (Korean), as UTS #39 allows.
enum UnicodeScript: Hashable {
    case latin, greek, cyrillic, armenian, hebrew, arabic, devanagari, bengali, thai, georgian
    case hangul, hiragana, katakana, han
    /// A letter from a block this table doesn't name.
    case other

    static func of(_ scalar: Unicode.Scalar) -> UnicodeScript? {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: break
        default: return nil  // Common or Inherited.
        }
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A, 0xAA, 0xBA, 0xC0...0x24F, 0x250...0x2AF, 0x1D00...0x1D7F,
            0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F, 0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return .latin
        case 0x2B0...0x2FF: return nil  // Spacing modifier letters: Common.
        case 0x370...0x3FF, 0x1F00...0x1FFF: return .greek
        case 0x400...0x52F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F: return .cyrillic
        case 0x530...0x58F: return .armenian
        case 0x590...0x5FF: return .hebrew
        case 0x600...0x6FF, 0x750...0x77F, 0x8A0...0x8FF: return .arabic
        case 0x900...0x97F: return .devanagari
        case 0x980...0x9FF: return .bengali
        case 0xE00...0xE7F: return .thai
        case 0x10A0...0x10FF, 0x1C90...0x1CBF: return .georgian
        case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: return .hangul
        case 0x3040...0x309F: return .hiragana
        case 0x30A0...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: return .katakana
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F: return .han
        default: return .other
        }
    }

    /// Whether every letter in `word` comes from one script (or a
    /// conventional combination of Han with kana or Hangul).
    static func isSingleScript(_ word: String) -> Bool {
        let scripts = Set(word.unicodeScalars.compactMap(of))
        if scripts.count <= 1 { return true }
        let japanese: Set<UnicodeScript> = [.han, .hiragana, .katakana]
        let korean: Set<UnicodeScript> = [.han, .hangul]
        return scripts.isSubset(of: japanese) || scripts.isSubset(of: korean)
    }
}
