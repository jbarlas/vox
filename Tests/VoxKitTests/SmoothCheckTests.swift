import XCTest

@testable import VoxKit

/// All text here is synthetic.
final class SmoothCheckTests: XCTestCase {
    // MARK: The backtracking suite (TECH-DESIGN §5.8, R2-S3)

    /// Smooth's ideal output for every case resolves the speaker's own
    /// correction; none of them may read as a Smooth drop.
    func testEveryBacktrackingCaseIsCoveredByACue() {
        for testCase in BacktrackingSuite.cases {
            let result = SmoothCheck.check(raw: testCase.input, output: testCase.expected)
            XCTAssertFalse(
                result.smoothSuspect,
                "\(testCase.id): uncovered deletion \(result.deleted)")
        }
    }

    /// The suite really exercises the check: corrections delete runs long
    /// enough to judge, and each is excused by a named cue.
    func testSuiteCorrectionsProduceCoveredRuns() {
        let covered = BacktrackingSuite.cases.flatMap {
            SmoothCheck.check(raw: $0.input, output: $0.expected).runs
        }
        XCTAssertGreaterThanOrEqual(covered.count, 20)
        XCTAssertTrue(covered.allSatisfy { $0.cue != nil })
    }

    /// §5.8's original list alone fails the suite: that is why it was extended.
    func testSpecifiedCuesAloneMissSuiteCases() {
        let narrow = SelfCorrectionCues(phrases: SelfCorrectionCues.specified, clauseNo: false)
        let missed = BacktrackingSuite.cases.filter {
            SmoothCheck.check(raw: $0.input, output: $0.expected, cues: narrow).smoothSuspect
        }
        XCTAssertFalse(missed.isEmpty)
    }

    func testStandardListContainsSpecifiedAndReviewCues() {
        let phrases = Set(SelfCorrectionCues.standard.phrases)
        for cue in ["i mean", "actually", "no wait", "wait", "sorry", "scratch that", "make it", "rather"] {
            XCTAssertTrue(phrases.contains(cue), cue)
        }
        for cue in ["never mind", "forget it", "hold on", "let me rephrase", "maybe not", "or actually", "oh actually", "or rather"] {
            XCTAssertTrue(phrases.contains(cue), cue)
        }
        XCTAssertFalse(phrases.contains("or maybe"), "kept-3: 'or maybe' lists options")
        XCTAssertFalse(phrases.contains("no"), "a bare 'no' is clause-gated")
        XCTAssertTrue(SelfCorrectionCues.standard.clauseNo)
    }

    /// Each R2-S3 cue, on its own, excuses a synthetic correction.
    func testEachExtendedCueCoversACorrection() {
        let cases: [(cue: String, raw: String, output: String)] = [
            ("never mind", "paint the shed a deep forest green, never mind, paint it grey", "Paint it grey."),
            ("forget it", "order the large walnut bookshelf today forget it, order the pine one", "Order the pine one."),
            ("hold on", "the train leaves platform nine at noon, hold on, it leaves at one", "The train leaves at one."),
            ("let me rephrase", "the garden plan needs more tomatoes, let me rephrase, it needs more beans", "The garden plan needs more beans."),
            ("maybe not", "move the piano into the north study, hmm, maybe not, leave it here", "Leave it here."),
            ("or actually", "book the harbour view room upstairs, or actually the garden room", "Book the garden room."),
            ("oh actually", "invite Orla and Bram and Tove, oh actually just Orla", "Invite just Orla."),
            ("or rather", "the workshop opens on the Tuesday morning, or rather the Wednesday", "The workshop opens the Wednesday."),
        ]
        for item in cases {
            let only = SelfCorrectionCues(phrases: [item.cue], clauseNo: false)
            let result = SmoothCheck.check(raw: item.raw, output: item.output, cues: only)
            XCTAssertFalse(result.runs.isEmpty, item.cue)
            XCTAssertFalse(result.smoothSuspect, "\(item.cue): \(result.deleted)")
            let none = SelfCorrectionCues(phrases: [], clauseNo: false)
            XCTAssertTrue(SmoothCheck.check(raw: item.raw, output: item.output, cues: none).smoothSuspect, item.cue)
        }
    }

    // MARK: Real drops

    /// The Notion-style failure: Smooth drops a whole clause because a later
    /// sentence repeats its noun.
    func testDroppedClauseWhenALaterSentenceRepeatsTheNoun() {
        let raw = "I'm not sure we need the pricing page yet. If we keep the pricing page, it should link straight to the FAQ."
        let output = "If we keep the pricing page, it should link straight to the FAQ."
        let result = SmoothCheck.check(raw: raw, output: output)
        XCTAssertTrue(result.smoothSuspect)
        XCTAssertEqual(result.deleted, ["I'm not sure we need the pricing page yet."])
        XCTAssertEqual(result.runs.first?.wordRange, 0...8)
    }

    func testDroppedMidSentenceClauseWithRepeatedNoun() {
        let raw = "The kiln firing moves to Thursday because the glaze supplier missed the delivery. The glaze supplier says Friday is firm."
        let output = "The kiln firing moves to Thursday. The glaze supplier says Friday is firm."
        let result = SmoothCheck.check(raw: raw, output: output)
        XCTAssertTrue(result.smoothSuspect)
        XCTAssertEqual(result.deleted, ["because the glaze supplier missed the delivery."])
    }

    func testIdenticalOutputHasNoRuns() {
        let text = "Lunch with Ines on Friday, then the pottery class at six."
        XCTAssertEqual(SmoothCheck.check(raw: text, output: text).runs, [])
        XCTAssertEqual(SmoothCheck.check(raw: "", output: "").runs, [])
    }

    func testEverythingDroppedIsSuspect() {
        let result = SmoothCheck.check(raw: "please water the ferns on the balcony", output: "")
        XCTAssertTrue(result.smoothSuspect)
        XCTAssertEqual(result.deleted, ["please water the ferns on the balcony"])
    }

    // MARK: Run length and fillers

    func testShortRunsAreIgnored() {
        let raw = "so basically the plan is to repaint the fence this weekend"
        let output = "The plan is to repaint the fence."
        // "so basically" and "this weekend" are 2-word runs.
        XCTAssertEqual(SmoothCheck.check(raw: raw, output: output).runs, [])
    }

    func testFillersDoNotCountTowardTheRunLength() {
        let threeWords = SmoothCheck.check(raw: "um uh bring the red umbrella, uh, hmm, please", output: "Bring please.")
        XCTAssertEqual(threeWords.runs, [], "only 'the red umbrella' are real words")
        let fourWords = SmoothCheck.check(raw: "um bring the big red umbrella uh please", output: "Bring please.")
        XCTAssertTrue(fourWords.smoothSuspect)
        XCTAssertEqual(fourWords.deleted, ["the big red umbrella uh"])
    }

    func testExactlyFourWordsIsJudged() {
        let result = SmoothCheck.check(raw: "call the plumber about the leaking tap", output: "Call the plumber.")
        XCTAssertEqual(result.deleted, ["about the leaking tap"])
    }

    func testAMatchedWordSplitsRuns() {
        // Two 3-word runs separated by a kept word: neither is judged.
        let raw = "alpha bravo charlie delta echo foxtrot golf"
        let output = "delta"
        XCTAssertEqual(SmoothCheck.check(raw: raw, output: output).runs, [])
    }

    // MARK: The cue window

    func testCueWithinTwelveWordsAfterTheRunCovers() {
        // Run: "set the oven to two hundred" (6 words, indices 0-5); "sorry" at 5 + 12 = 17.
        let filler12 = "one two three four five six seven eight nine ten eleven"
        let raw = "set the oven to two hundred \(filler12) sorry, done"
        let output = "\(filler12) sorry, done"
        let result = SmoothCheck.check(raw: raw, output: output)
        XCTAssertEqual(result.runs.count, 1)
        XCTAssertEqual(result.runs.first?.cue, "sorry")
    }

    func testCueThirteenWordsAfterTheRunDoesNotCover() {
        let filler12 = "one two three four five six seven eight nine ten eleven twelve"
        let raw = "set the oven to two hundred \(filler12) sorry, done"
        let output = "\(filler12) sorry, done"
        XCTAssertTrue(SmoothCheck.check(raw: raw, output: output).smoothSuspect)
    }

    func testCueBeforeTheRunDoesNotCover() {
        let raw = "sorry I am late. Please pick up the dry cleaning and the bread."
        let output = "Sorry I am late. Please."
        XCTAssertTrue(SmoothCheck.check(raw: raw, output: output).smoothSuspect)
    }

    func testCueInsideTheRunCovers() {
        let raw = "ship it on Monday, scratch that, ship it Tuesday"
        let result = SmoothCheck.check(raw: raw, output: "Ship it Tuesday.")
        XCTAssertFalse(result.smoothSuspect)
        XCTAssertEqual(result.runs.first?.cue, "scratch that")
    }

    func testCuesMatchWholeWordsIgnoringCaseAndPunctuation() {
        let raw = "Bring the green folder to Ravi. Actually, bring the blue one"
        XCTAssertFalse(SmoothCheck.check(raw: raw, output: "Bring the blue one.").smoothSuspect)
        // "waiting" is not "wait"; "sorrythat" is not "sorry".
        let lookalike = "the courier is waiting outside with the parcel and sorrythat is all"
        XCTAssertTrue(SmoothCheck.check(raw: lookalike, output: "That is all.").smoothSuspect)
    }

    // MARK: The clause-boundary "no" (R2-S3)

    func testNoAfterACommaCovers() {
        let raw = "meet at the old boathouse by the river, no, at the cafe"
        let result = SmoothCheck.check(raw: raw, output: "Meet at the cafe.")
        XCTAssertFalse(result.smoothSuspect)
        XCTAssertEqual(result.runs.first?.cue, SelfCorrectionCues.clauseNoLabel)
    }

    func testNoStartingASentenceCovers() {
        let raw = "the quarterly review is on the fourth floor. No. It is in the annex"
        XCTAssertFalse(SmoothCheck.check(raw: raw, output: "It is in the annex.").smoothSuspect)
        let first = "No the quarterly review moved to the annex today"
        XCTAssertTrue(SelfCorrectionCues.startsClause(WordDiff.tokens(first), at: 0))
    }

    func testNoMidClauseDoesNotCover() {
        let raw = "I don't think we need the pricing page yet. There is no budget for the redesign anyway."
        let output = "There is no budget for the redesign anyway."
        let result = SmoothCheck.check(raw: raw, output: output)
        XCTAssertTrue(result.smoothSuspect)
        XCTAssertEqual(result.deleted, ["I don't think we need the pricing page yet."])
    }

    func testClauseNoCanBeTurnedOff() {
        let raw = "meet at the old boathouse by the river, no, at the cafe"
        let off = SelfCorrectionCues(phrases: [], clauseNo: false)
        XCTAssertTrue(SmoothCheck.check(raw: raw, output: "Meet at the cafe.", cues: off).smoothSuspect)
    }

    // MARK: PR #65 review fixes

    /// §5.8's "hmm no": a filler before "no" marks the clause start, with or
    /// without a comma.
    func testFillerBeforeNoCovers() {
        let raw = "put the meeting on the big shared calendar hmm no on my own one"
        let result = SmoothCheck.check(raw: raw, output: "Put the meeting on my own one.")
        XCTAssertFalse(result.smoothSuspect, "\(result.deleted)")
        XCTAssertEqual(result.runs.first?.cue, SelfCorrectionCues.clauseNoLabel)
        let um = "send the invoice to the old billing address um, no the new one"
        XCTAssertFalse(SmoothCheck.check(raw: um, output: "Send the invoice to the new one.").smoothSuspect)
    }

    /// An ordinary use of a cue word inside a dropped clause doesn't excuse it.
    func testMidClauseCueWordsInsideTheRunDoNotCover() {
        for raw in [
            "I'd rather we keep the pricing page for now. Ship the beta Monday.",
            "we actually need the pricing page for launch. Ship the beta Monday.",
            "let's wait for legal before we publish the pricing page. Ship the beta Monday.",
        ] {
            let result = SmoothCheck.check(raw: raw, output: "Ship the beta Monday.")
            XCTAssertTrue(result.smoothSuspect, raw)
        }
    }

    func testCueWordAfterTheRunMidClauseDoesNotCover() {
        let raw = "I'm not sure we need the pricing page yet. We would rather ship the beta."
        XCTAssertTrue(SmoothCheck.check(raw: raw, output: "We would rather ship the beta.").smoothSuspect)
    }

    func testCueFollowedByACommaCovers() {
        let raw = "move the standup to the big room upstairs sorry, to the small room"
        XCTAssertFalse(SmoothCheck.check(raw: raw, output: "Move the standup to the small room.").smoothSuspect)
    }

    /// "No one", "No problem" and friends start sentences, not corrections.
    func testSentenceStartNoIdiomsDoNotCover() {
        let raw = "I'm not sure we need the pricing page yet. If we keep the pricing page, update it. No one reads the FAQ."
        let output = "If we keep the pricing page, update it. No one reads the FAQ."
        let result = SmoothCheck.check(raw: raw, output: output)
        XCTAssertTrue(result.smoothSuspect)
        XCTAssertEqual(result.deleted, ["I'm not sure we need the pricing page yet."])
        for idiom in ["No problem", "No matter", "No longer", "No idea", "No way", "No more"] {
            let text = "the courier left the parcel at the wrong house. \(idiom) at all."
            XCTAssertTrue(SmoothCheck.check(raw: text, output: "\(idiom) at all.").smoothSuspect, idiom)
        }
    }

    func testCorrectionNoShapes() {
        func isNo(_ text: String, _ index: Int) -> Bool {
            SelfCorrectionCues.isCorrectionNo(WordDiff.tokens(text), at: index)
        }
        XCTAssertTrue(isNo("blue, no, black", 1))
        XCTAssertTrue(isNo("blue. No. Black", 1))
        XCTAssertTrue(isNo("blue, no the black", 1))
        XCTAssertTrue(isNo("blue hmm no black", 2))
        XCTAssertTrue(isNo("No, one more thing", 0), "its own comma makes it a correction")
        XCTAssertFalse(isNo("blue. No one", 1))
        XCTAssertFalse(isNo("blue, no black", 1), "no comma, no filler, no correction word")
        XCTAssertFalse(isNo("there is no the", 2), "mid-clause")
    }

    // MARK: PR #65 delta review: a cue must retract something earlier

    /// A cue word opening real content, with nothing dropped or changed
    /// before it, doesn't excuse the drop.
    func testSentenceInitialCueOpeningTheDroppedContentDoesNotCover() {
        let probes: [(raw: String, output: String)] = [
            ("Actually, I'm not sure we need the pricing page yet. Ship the beta Monday.", "Ship the beta Monday."),
            ("Ship the beta Monday. Sorry, I don't think we need the pricing page yet. Thanks everyone.",
             "Ship the beta Monday. Thanks everyone."),
            ("Ship the beta Monday. Actually I think the pricing page can wait a month. Thanks.",
             "Ship the beta Monday. Thanks."),
        ]
        for probe in probes {
            let result = SmoothCheck.check(raw: probe.raw, output: probe.output)
            XCTAssertTrue(result.smoothSuspect, "\(probe.raw) → \(result.runs)")
        }
    }

    /// A single-word cue after the run needs its own comma: "Wait until
    /// legal replies" starts content, it doesn't retract.
    func testSentenceStartSingleWordCueAfterTheRunDoesNotCover() {
        let raw = "We should keep the pricing page for enterprise buyers. Wait until legal replies before launch."
        let result = SmoothCheck.check(raw: raw, output: "Wait until legal replies before launch.")
        XCTAssertTrue(result.smoothSuspect)
        XCTAssertEqual(result.deleted, ["We should keep the pricing page for enterprise buyers."])
        // With its own comma it is a retraction.
        let retracted = "We should keep the pricing page for enterprise buyers. Wait, drop it before launch."
        XCTAssertFalse(SmoothCheck.check(raw: retracted, output: "Drop it before launch.").smoothSuspect)
    }

    /// A cue at the very start of a run still counts when a word shortly
    /// before the run was changed (numbers-2: "the ninth, wait, …"; coding-4:
    /// "thirty seconds, actually make it sixty").
    func testCueOpeningTheRunCountsAfterAChangedWord() {
        let raw = "book the table for Friday the ninth, wait, Friday is the tenth, so Friday the tenth at seven"
        let output = "Book the table for Friday the 10th at seven."
        let result = SmoothCheck.check(raw: raw, output: output)
        XCTAssertFalse(result.smoothSuspect, "\(result.runs)")
        XCTAssertEqual(result.runs.first?.cue, "wait")
        let later = "set the oven to two hundred degrees, actually make it one eighty, for the bread"
        XCTAssertFalse(SmoothCheck.check(raw: later, output: "Set the oven to 180 degrees for the bread.").smoothSuspect)
    }

    /// A clause-start "no" opening the dropped content doesn't count either.
    func testClauseNoOpeningTheDroppedContentDoesNotCover() {
        let raw = "Ship the beta Monday. No, I don't think we need the pricing page yet. Thanks everyone."
        XCTAssertTrue(SmoothCheck.check(raw: raw, output: "Ship the beta Monday. Thanks everyone.").smoothSuspect)
    }

    // MARK: PR #65 final delta: tidy edits don't count as "changed before"

    /// Routine tidying before a sentence-initial cue must not excuse a drop.
    func testTidyEditsBeforeTheRunDoNotExcuseIt() {
        let probes: [(raw: String, output: String)] = [
            ("Ship the beta um Monday. Actually, I'm not sure we need the pricing page yet. Thanks.",
             "Ship the beta Monday. Thanks."),
            ("So ship the beta Monday. Sorry, I don't think we need the pricing page yet. Thanks.",
             "Ship the beta Monday. Thanks."),
            ("Ship the beta on Monday the third. Actually, I'm not sure we need the pricing page yet. Thanks.",
             "Ship the beta on Monday the 3rd. Thanks."),
            ("We do not ship on Monday. Sorry, I think we need the pricing page first. Thanks.",
             "We don't ship on Monday. Thanks."),
            ("The rent is nineteen fifty. Actually, we should ask about the parking space too. Thanks.",
             "The rent is $1,950. Thanks."),
        ]
        for probe in probes {
            let result = SmoothCheck.check(raw: probe.raw, output: probe.output)
            XCTAssertTrue(result.smoothSuspect, "\(probe.raw) → \(result.runs)")
        }
    }

    /// A real change in an earlier sentence doesn't make a cue opening the
    /// next sentence a correction.
    func testARealChangeInAnEarlierSentenceDoesNotCount() {
        let raw = "Ship the beta Tuesday. Actually, I'm not sure we need the pricing page yet. Thanks."
        XCTAssertTrue(SmoothCheck.check(raw: raw, output: "Ship the beta Monday. Thanks.").smoothSuspect)
    }

    func testTidyEditClassification() {
        let raw = "um so we do not ship the third, you know"
        let ops = WordDiff.align(reference: raw, hypothesis: "We don't ship the 3rd.")
        XCTAssertEqual(SmoothCheck.realChanges(ops: ops, rawTokens: WordDiff.tokens(raw)), [])
        let real = "we ship on Tuesday"
        let realOps = WordDiff.align(reference: real, hypothesis: "We ship on Monday.")
        XCTAssertEqual(SmoothCheck.realChanges(ops: realOps, rawTokens: WordDiff.tokens(real)).map(\.refIndex), [3])
        XCTAssertEqual(SmoothCheck.tidyForm("nineteen fifty"), SmoothCheck.tidyForm("$1,950."))
        XCTAssertEqual(SmoothCheck.expandingContractions("Don't"), "do not")
        XCTAssertEqual(SmoothCheck.expandingContractions("won\u{2019}t"), "will not")
        XCTAssertEqual(SmoothCheck.expandingContractions("Zephyrine"), "Zephyrine")
    }
}
