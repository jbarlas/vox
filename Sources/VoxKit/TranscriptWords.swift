import Foundation

/// One decoded token as whisper.cpp reports it, with token-level timestamps.
public struct WhisperToken: Sendable, Equatable {
    /// The token's bytes, exactly as whisper.cpp returns them. A BPE token
    /// can hold part of a multi-byte UTF-8 character, so these are never
    /// decoded one token at a time.
    public var bytes: [UInt8]
    public var id: Int32
    /// Probability of the token, 0...1.
    public var p: Float
    public var t0Ms: Int
    public var t1Ms: Int
    /// The first token of a whisper.cpp segment: always starts a new word.
    public var startsSegment: Bool

    public init(bytes: [UInt8], id: Int32, p: Float, t0Ms: Int, t1Ms: Int, startsSegment: Bool = false) {
        self.bytes = bytes
        self.id = id
        self.p = p
        self.t0Ms = t0Ms
        self.t1Ms = t1Ms
        self.startsSegment = startsSegment
    }

    public init(text: String, id: Int32, p: Float, t0Ms: Int, t1Ms: Int, startsSegment: Bool = false) {
        self.init(bytes: Array(text.utf8), id: id, p: p, t0Ms: t0Ms, t1Ms: t1Ms, startsSegment: startsSegment)
    }
}

/// When one word of a transcript was spoken, and how sure the model was.
public struct TimedWord: Sendable, Equatable {
    /// Index into `WordDiff.words(rawTranscript)`.
    public var wordIndex: Int
    public var t0Ms: Int
    public var t1Ms: Int
    /// The lowest token probability in the word, 0...1.
    public var p: Float

    public init(wordIndex: Int, t0Ms: Int, t1Ms: Int, p: Float) {
        self.wordIndex = wordIndex
        self.t0Ms = t0Ms
        self.t1Ms = t1Ms
        self.p = p
    }
}

/// Turns whisper.cpp's tokens into per-word times and confidences for the
/// words of R (`WordDiff.words(raw)`): the shared foundation of vocabulary
/// suggestions and click-to-seek.
public enum TranscriptWords {
    /// Annotations whisper.cpp writes as ordinary text, not speech.
    static let annotations: Set<String> = ["[blank_audio]", "[silence]", "(silence)", "[music]", "(music)"]

    /// - Parameters:
    ///   - tokens: every token of every segment, in order.
    ///   - raw: the transcript the tokens produced (R).
    ///   - eot: the model's end-of-text token id; it and every id above it
    ///     (timestamps, language, task tokens) are special and skipped.
    /// - Returns: one entry per word of R that the tokens account for,
    ///   ordered by `wordIndex`. A word of R with no token (rare: text the
    ///   tokens don't spell) is simply absent.
    public static func group(tokens: [WhisperToken], raw: String, eot: Int32) -> [TimedWord] {
        let spoken = spokenWords(tokens: tokens, eot: eot)
        // Each token-built word may itself hold several `WordDiff` words
        // (rare), or none (a lone punctuation token): split each the same way
        // R is split, so the two sides compare like for like.
        var hypothesis: [WordDiff.Word] = []
        var timing: [SpokenWord] = []
        for word in spoken {
            for part in WordDiff.words(word.text) {
                hypothesis.append(part)
                timing.append(word)
            }
        }
        let reference = WordDiff.words(raw)
        // Aligned rather than zipped, so a stray punctuation token or an
        // annotation the transcript leaves out can't shift every later index.
        var result: [TimedWord] = []
        for op in WordDiff.alignIndexed(reference: reference, hypothesis: hypothesis) {
            switch op {
            case .same(let r, let h), .substitute(let r, let h):
                let word = timing[h]
                result.append(TimedWord(wordIndex: r, t0Ms: word.t0Ms, t1Ms: word.t1Ms, p: word.p))
            case .insert, .delete:
                continue
            }
        }
        return result
    }

    struct SpokenWord: Equatable {
        var text: String
        var t0Ms: Int
        var t1Ms: Int
        var p: Float
    }

    /// Tokens grouped into words: a new word at a leading space or a new
    /// segment; bytes concatenated before decoding UTF-8; special tokens
    /// (`id >= eot`, `[_TT_…]`, `[_BEG_]`) and annotations (`[BLANK_AUDIO]`)
    /// left out.
    static func spokenWords(tokens: [WhisperToken], eot: Int32) -> [SpokenWord] {
        var words: [SpokenWord] = []
        var bytes: [UInt8] = []
        var t0 = 0
        var t1 = 0
        var p: Float = 1
        func flush() {
            defer { bytes = [] }
            guard !bytes.isEmpty else { return }
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !annotations.contains(text.lowercased()) else { return }
            words.append(SpokenWord(text: text, t0Ms: t0, t1Ms: t1, p: p))
        }
        // A segment's first token is usually a special one (`[_BEG_]`, a
        // timestamp): the boundary carries over to the first real token.
        var segmentPending = false
        for token in tokens {
            segmentPending = segmentPending || token.startsSegment
            guard token.id < eot, !isSpecialText(token.bytes) else { continue }
            let leadingSpace = token.bytes.first == 0x20
            defer { segmentPending = false }
            if bytes.isEmpty || leadingSpace || segmentPending {
                flush()
                t0 = token.t0Ms
                t1 = max(token.t0Ms, token.t1Ms)
                p = token.p
            } else {
                p = min(p, token.p)
                t1 = max(t1, token.t1Ms)
            }
            bytes.append(contentsOf: token.bytes)
        }
        flush()
        return words
    }

    /// whisper.cpp's printable names for special tokens: `[_TT_123]`,
    /// `[_BEG_]`, `[_SOT_]`… They are only ever produced for ids at or
    /// above `eot`, but a model with an unusual vocabulary is still safe.
    static func isSpecialText(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 3 && bytes[0] == UInt8(ascii: "[") && bytes[1] == UInt8(ascii: "_") && bytes.last == UInt8(ascii: "]")
    }
}
