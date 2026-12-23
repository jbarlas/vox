import Foundation

/// The diagnosis verdict for a flagged dictation (FR-6.6, TECH-DESIGN §5.8),
/// from word error rates against the owner's ground truth G.
public enum VerdictRules {
    public enum Verdict: String, Codable, Sendable, Equatable, CaseIterable {
        /// Vox heard it right and Smooth broke it.
        case smooth
        /// No G, but the instant check found an uncovered deletion.
        case smoothSuspect = "smooth_suspect"
        /// The same model does better without the vocabulary prompt.
        case promptHurt = "prompt_hurt"
        /// The best model gets it right only with the prompt.
        case vocabWouldFix = "vocab_would_fix"
        /// A better speech model gets it right.
        case speechModel = "speech_model"
        /// Every variant is far off.
        case hardAudio = "hard_audio"
        case unclear
    }

    /// Word error rates against G. A variant is nil when it didn't run (no
    /// audio, no installed model, `insufficient_memory`, too long).
    public struct Rates: Sendable, Equatable {
        public var raw: Double
        public var output: Double
        /// D with the dictation's prompt (reproduces R).
        public var v1: Double?
        /// B1 with the dictation's prompt.
        public var v2: Double?
        /// B1 with no prompt.
        public var v3: Double?
        /// B2 with the dictation's prompt.
        public var v4: Double?

        public init(raw: Double, output: Double, v1: Double? = nil, v2: Double? = nil, v3: Double? = nil, v4: Double? = nil) {
            self.raw = raw
            self.output = output
            self.v1 = v1
            self.v2 = v2
            self.v3 = v3
            self.v4 = v4
        }

        public var variants: [Double] { [v1, v2, v3, v4].compactMap { $0 } }
    }

    public struct Outcome: Sendable, Equatable {
        public var verdict: Verdict
        /// The comparison that decided it, for the issue's `evidence`.
        public var evidence: String
    }

    /// Comparisons allow for floating-point noise: 0.15 − 0.05 must still be
    /// "≥ 0.10".
    static let tolerance = 1e-9
    static func atMost(_ lhs: Double, _ rhs: Double) -> Bool { lhs <= rhs + tolerance }
    static func atLeast(_ lhs: Double, _ rhs: Double) -> Bool { lhs + tolerance >= rhs }
    static func above(_ lhs: Double, _ rhs: Double) -> Bool { lhs > rhs + tolerance }

    public static let rawMatchedEvidence = "Vox's transcript matched what you said"

    /// Without G only the instant check can say anything.
    public static func decide(withoutGroundTruth smoothSuspect: Bool, reason: String = "no ground truth") -> Outcome {
        smoothSuspect
            ? Outcome(verdict: .smoothSuspect, evidence: "instant check: Smooth deleted words with no self-correction cue")
            : Outcome(verdict: .unclear, evidence: reason)
    }

    /// The rules in order; the first that holds wins.
    public static func decide(_ rates: Rates) -> Outcome {
        func f(_ value: Double) -> String { String(format: "%.2f", value) }

        // 1. smooth
        if atMost(rates.raw, 0.05), atLeast(rates.output, rates.raw + 0.10) {
            return Outcome(verdict: .smooth, evidence: "w(R) \(f(rates.raw)) ≤ 0.05, w(O) \(f(rates.output)) ≥ w(R) + 0.10")
        }
        // Rules 2-5 judge the speech models. When R already matched G and
        // Smooth didn't break it, nothing in this dictation went wrong, and
        // another model doing worse isn't a finding (a gap in §5.8 as
        // written, raised in the PR #65 review).
        guard above(rates.raw, 0.05) else {
            return Outcome(verdict: .unclear, evidence: "\(rawMatchedEvidence): w(R) \(f(rates.raw)) ≤ 0.05")
        }
        // 2. prompt_hurt
        if let v2 = rates.v2, let v3 = rates.v3, atMost(v3 + 0.10, v2) {
            return Outcome(verdict: .promptHurt, evidence: "w(V3) \(f(v3)) + 0.10 ≤ w(V2) \(f(v2))")
        }
        // 3. vocab_would_fix
        if let v2 = rates.v2, let v3 = rates.v3, atMost(v2, 0.05), above(v3, 0.05) {
            return Outcome(verdict: .vocabWouldFix, evidence: "w(V2) \(f(v2)) ≤ 0.05, w(V3) \(f(v3)) > 0.05")
        }
        // 4. speech_model
        if let v1 = rates.v1, above(v1, 0.10) {
            let better = [rates.v2, rates.v4].compactMap { $0 }.min()
            if let better, atMost(better, v1 - 0.10) {
                return Outcome(
                    verdict: .speechModel, evidence: "w(V1) \(f(v1)) > 0.10, min(w(V2), w(V4)) \(f(better)) ≤ w(V1) − 0.10")
            }
        }
        // 5. hard_audio: needs at least one variant to have run.
        let variants = rates.variants
        if !variants.isEmpty, variants.allSatisfy({ above($0, 0.25) }) {
            return Outcome(verdict: .hardAudio, evidence: "every variant above 0.25 (\(variants.map(f).joined(separator: ", ")))")
        }
        return Outcome(verdict: .unclear, evidence: "no rule matched")
    }

    /// Convenience: WERs computed with `WordDiff` against `groundTruth`. A
    /// missing G, or one with no words, takes the no-G path with
    /// `smoothSuspect` rather than scoring against an empty reference.
    public static func decide(
        groundTruth: String?, smoothSuspect: Bool = false, raw: String, output: String,
        v1: String? = nil, v2: String? = nil, v3: String? = nil, v4: String? = nil
    ) -> Outcome {
        guard let groundTruth else { return decide(withoutGroundTruth: smoothSuspect) }
        guard !WordDiff.tokens(groundTruth).isEmpty else {
            return decide(withoutGroundTruth: smoothSuspect, reason: "empty ground truth")
        }
        func wer(_ text: String?) -> Double? {
            text.map { WordDiff.score(reference: groundTruth, hypothesis: $0).wer }
        }
        return decide(Rates(raw: wer(raw)!, output: wer(output)!, v1: wer(v1), v2: wer(v2), v3: wer(v3), v4: wer(v4)))
    }
}
