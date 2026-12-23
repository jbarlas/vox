import XCTest

@testable import VoxKit

final class VerdictRulesTests: XCTestCase {
    typealias V = VerdictRules
    private func verdict(_ rates: V.Rates) -> V.Verdict { V.decide(rates).verdict }

    func testWithoutGroundTruth() {
        XCTAssertEqual(V.decide(withoutGroundTruth: true).verdict, .smoothSuspect)
        XCTAssertEqual(V.decide(withoutGroundTruth: false).verdict, .unclear)
    }

    // 1. smooth: w(R) ≤ 0.05 and w(O) ≥ w(R) + 0.10
    func testSmooth() {
        XCTAssertEqual(verdict(.init(raw: 0, output: 0.10)), .smooth)
        XCTAssertEqual(verdict(.init(raw: 0.05, output: 0.15)), .smooth, "boundary despite float noise")
        XCTAssertEqual(verdict(.init(raw: 0.05, output: 0.149)), .unclear)
        XCTAssertEqual(verdict(.init(raw: 0.051, output: 0.9)), .unclear)
        XCTAssertEqual(verdict(.init(raw: 0, output: 0.09)), .unclear)
    }

    // 2. prompt_hurt: w(V3) + 0.10 ≤ w(V2)
    func testPromptHurt() {
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v2: 0.3, v3: 0.2)), .promptHurt)
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v2: 0.3, v3: 0.21)), .unclear)
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v2: 0.2)), .unclear, "needs V3")
    }

    // 3. vocab_would_fix: w(V2) ≤ 0.05 and w(V3) > 0.05
    func testVocabWouldFix() {
        XCTAssertEqual(verdict(.init(raw: 0.2, output: 0.2, v2: 0.05, v3: 0.1)), .vocabWouldFix)
        XCTAssertEqual(verdict(.init(raw: 0.2, output: 0.2, v2: 0.0, v3: 0.06)), .vocabWouldFix)
        XCTAssertEqual(verdict(.init(raw: 0.2, output: 0.2, v2: 0.0, v3: 0.05)), .unclear)
        XCTAssertEqual(verdict(.init(raw: 0.2, output: 0.2, v2: 0.06, v3: 0.1)), .unclear)
    }

    // 4. speech_model: w(V1) > 0.10 and min(w(V2), w(V4)) ≤ w(V1) − 0.10
    func testSpeechModel() {
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v1: 0.3, v2: 0.2, v3: 0.25)), .speechModel)
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v1: 0.3, v4: 0.2)), .speechModel, "V4 alone")
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v1: 0.3, v2: 0.25, v3: 0.25, v4: 0.1)), .speechModel)
        XCTAssertEqual(verdict(.init(raw: 0.1, output: 0.1, v1: 0.1, v2: 0.0, v3: 0.0)), .unclear, "V1 must be > 0.10")
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v1: 0.3, v2: 0.21, v3: 0.25)), .unclear)
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v1: 0.2)), .unclear, "needs V2 or V4")
    }

    // 5. hard_audio: every variant above 0.25
    func testHardAudio() {
        XCTAssertEqual(verdict(.init(raw: 0.5, output: 0.5, v1: 0.5, v2: 0.45, v3: 0.5, v4: 0.5)), .hardAudio)
        XCTAssertEqual(verdict(.init(raw: 0.5, output: 0.5, v1: 0.5)), .hardAudio, "only the variants that ran")
        XCTAssertEqual(verdict(.init(raw: 0.5, output: 0.5, v1: 0.3, v2: 0.3, v3: 0.25)), .unclear, "0.25 is not above 0.25")
        XCTAssertEqual(verdict(.init(raw: 0.5, output: 0.5)), .unclear, "no variant ran")
    }

    func testRulesApplyInOrder() {
        // Smooth beats everything.
        XCTAssertEqual(verdict(.init(raw: 0, output: 0.5, v1: 0.5, v2: 0.5, v3: 0.3, v4: 0.5)), .smooth)
        // prompt_hurt beats speech_model and hard_audio.
        XCTAssertEqual(verdict(.init(raw: 0.6, output: 0.6, v1: 0.6, v2: 0.5, v3: 0.3, v4: 0.4)), .promptHurt)
        // vocab_would_fix beats speech_model.
        XCTAssertEqual(verdict(.init(raw: 0.3, output: 0.3, v1: 0.3, v2: 0.0, v3: 0.08)), .vocabWouldFix)
        // speech_model beats hard_audio.
        XCTAssertEqual(verdict(.init(raw: 0.6, output: 0.6, v1: 0.6, v2: 0.45, v3: 0.5, v4: 0.3)), .speechModel)
    }

    func testEvidenceNamesTheComparison() {
        let outcome = V.decide(.init(raw: 0, output: 0.5))
        XCTAssertEqual(outcome.evidence, "w(R) 0.00 ≤ 0.05, w(O) 0.50 ≥ w(R) + 0.10")
    }

    func testFromTexts() {
        let truth = "ask Zephyrine to send the kiln schedule"
        let smooth = V.decide(groundTruth: truth, raw: truth, output: "send the kiln schedule")
        XCTAssertEqual(smooth.verdict, .smooth)

        let vocab = V.decide(
            groundTruth: truth, raw: "ask Zefferin to send the kiln schedule", output: "Ask Zefferin to send the kiln schedule.",
            v1: "ask Zefferin to send the kiln schedule", v2: "Ask Zephyrine to send the kiln schedule.",
            v3: "ask Zefferin to send the kiln schedule")
        XCTAssertEqual(vocab.verdict, .vocabWouldFix)
    }

    func testVerdictRawValuesMatchTheIssueSchema() {
        XCTAssertEqual(V.Verdict.allCases.map(\.rawValue), [
            "smooth", "smooth_suspect", "prompt_hurt", "vocab_would_fix", "speech_model", "hard_audio", "unclear",
        ])
    }

    // MARK: PR #65 review fixes

    /// When R already matched G and Smooth didn't break it, another model
    /// doing worse is not a finding.
    func testRulesTwoToFiveNeedARawError() {
        let promptLike = V.decide(.init(raw: 0, output: 0.05, v1: 0, v2: 0.2, v3: 0.05))
        XCTAssertEqual(promptLike.verdict, .unclear)
        XCTAssertTrue(promptLike.evidence.hasPrefix(V.rawMatchedEvidence))
        XCTAssertEqual(verdict(.init(raw: 0, output: 0, v1: 0, v2: 0.04, v3: 0.3)), .unclear)
        XCTAssertEqual(verdict(.init(raw: 0.05, output: 0.05, v1: 0.3, v2: 0.5, v3: 0.5, v4: 0.5)), .unclear)
        // Just above the line, the rules apply again.
        XCTAssertEqual(verdict(.init(raw: 0.06, output: 0.06, v2: 0.04, v3: 0.3)), .vocabWouldFix)
        // Rule 1 still comes first.
        XCTAssertEqual(verdict(.init(raw: 0, output: 0.2, v2: 0.04, v3: 0.3)), .smooth)
    }

    func testEmptyOrMissingGroundTruthTakesTheNoGPath() {
        let empty = V.decide(groundTruth: "  ", raw: "ship the beta", output: "")
        XCTAssertEqual(empty, V.Outcome(verdict: .unclear, evidence: "empty ground truth"))
        XCTAssertEqual(V.decide(groundTruth: "", smoothSuspect: true, raw: "a b c d", output: "").verdict, .smoothSuspect)
        XCTAssertEqual(V.decide(groundTruth: nil, raw: "x", output: "y").evidence, "no ground truth")
        XCTAssertEqual(V.decide(groundTruth: nil, smoothSuspect: true, raw: "x", output: "y").verdict, .smoothSuspect)
    }
}
