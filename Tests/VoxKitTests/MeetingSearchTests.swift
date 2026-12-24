import XCTest
@testable import VoxKit

/// Find in a meeting and the list's search across meetings. All text is
/// made up.
final class MeetingSearchTests: XCTestCase {
    private func transcript(_ lines: [(String, String)], names: [String: String] = [:], title: String? = "Planning") -> SpeakerTranscript {
        let ids = Array(Set(lines.map(\.0))).sorted()
        return SpeakerTranscript(
            title: title, durationMs: lines.count * 1000,
            engine: .init(model: "small.en", diarizer: "fluidaudio"),
            speakers: ids.map { .init(id: $0, name: names[$0]) },
            segments: lines.enumerated().map { .init(speaker: $1.0, startMs: $0 * 1000, endMs: $0 * 1000 + 900, text: $1.1) }
        )
    }

    func testMarksIgnoreCaseAndDiacriticsAndPointIntoTheOriginalText() {
        let text = "Café plans: the CAFE opens; a cafe-bar too."
        let marks = MeetingSearch.marks(of: "cafe", in: text)
        XCTAssertEqual(marks.count, 3)
        let characters = Array(text)
        XCTAssertEqual(marks.map { String(characters[$0.start..<($0.start + $0.length)]) }, ["Café", "CAFE", "cafe"])
    }

    func testMarksAfterAWideCharacterKeepTheirOffsets() {
        // Character offsets, not UTF-16: an emoji before the match counts once.
        let text = "👋🏽 hello, hello"
        let marks = MeetingSearch.marks(of: "hello", in: text)
        XCTAssertEqual(marks, [TextMark(start: 2, length: 5), TextMark(start: 9, length: 5)])
    }

    func testFindListsEveryOccurrenceInOrderAndSkipsBlankQueries() {
        let t = transcript([("S1", "The vendor called."), ("S2", "Okay."), ("S1", "Vendor, vendor, vendor.")])
        let folded = FoldedTranscript(t)
        let matches = MeetingSearch.matches(of: "  VENDOR ", in: t, folded: folded)
        XCTAssertEqual(matches.map(\.segment), [0, 2, 2, 2])
        XCTAssertEqual(matches.first?.mark, TextMark(start: 4, length: 6))
        XCTAssertTrue(MeetingSearch.matches(of: "   ", in: t, folded: folded).isEmpty)
        XCTAssertTrue(MeetingSearch.matches(of: "invoice", in: t, folded: folded).isEmpty)
    }

    func testFindKeepsOnlyTheChosenSpeakers() {
        let t = transcript([("S1", "budget one"), ("S2", "budget two"), ("S3", "budget three")])
        let matches = MeetingSearch.matches(of: "budget", in: t, folded: FoldedTranscript(t), speakers: ["S1", "S3"])
        XCTAssertEqual(matches.map(\.segment), [0, 2])
        XCTAssertTrue(MeetingSearch.matches(of: "budget", in: t, folded: FoldedTranscript(t), speakers: []).isEmpty)
    }

    func testOpeningAtALineStartsFromTheMatchThereOrNext() {
        let matches = [0, 4, 4, 9].map { TranscriptMatch(segment: $0, mark: TextMark(start: 0, length: 1)) }
        XCTAssertEqual(MeetingSearch.matchIndex(atOrAfter: 4, in: matches), 1)
        XCTAssertEqual(MeetingSearch.matchIndex(atOrAfter: 5, in: matches), 3)
        XCTAssertEqual(MeetingSearch.matchIndex(atOrAfter: 12, in: matches), 3, "past the last match: the last one")
        XCTAssertNil(MeetingSearch.matchIndex(atOrAfter: 0, in: []))
    }

    func testNextAndPreviousWrapAround() {
        XCTAssertEqual(MeetingSearch.step(2, by: 1, count: 3), 0)
        XCTAssertEqual(MeetingSearch.step(0, by: -1, count: 3), 2)
        XCTAssertEqual(MeetingSearch.step(nil, by: 1, count: 3), 0)
        XCTAssertEqual(MeetingSearch.step(nil, by: -1, count: 3), 2)
        XCTAssertNil(MeetingSearch.step(0, by: 1, count: 0))
    }

    private func searchable(_ t: SpeakerTranscript, title: String) -> MeetingSearch.Searchable {
        MeetingSearch.Searchable(id: UUID(), title: title, transcript: t, folded: FoldedTranscript(t, title: title))
    }

    func testListSearchMatchesTitlesTextAndSpeakerNames() {
        let roof = searchable(transcript([("S1", "Can you send a quote?"), ("S2", "By Friday.")], names: ["S2": "Priya"]), title: "Roof quote call")
        let standup = searchable(transcript([("S1", "No blockers."), ("S2", "Shipping today.")]), title: "Standup")
        let design = searchable(transcript([("S1", "Priya's mockups look good.")]), title: "Design review")

        let byTitle = MeetingSearch.search("roof", in: [roof, standup, design])
        XCTAssertEqual(byTitle.map(\.id), [roof.id])
        XCTAssertEqual(byTitle.first?.titleMarks, [TextMark(start: 0, length: 4)])
        XCTAssertEqual(byTitle.first?.lineCount, 0)

        let byText = MeetingSearch.search("quote", in: [roof, standup, design])
        XCTAssertEqual(byText.first?.lineCount, 1)
        XCTAssertEqual(byText.first?.snippets.first?.marks, [TextMark(start: 15, length: 5)])

        // A speaker's name finds their lines (label highlighted) and lines
        // that mention them.
        let byName = MeetingSearch.search("priya", in: [roof, standup, design])
        XCTAssertEqual(byName.map(\.id), [roof.id, design.id])
        let roofSnippet = byName[0].snippets.first
        XCTAssertEqual(roofSnippet?.label, "Priya")
        XCTAssertEqual(roofSnippet?.labelMatched, true)
        XCTAssertEqual(roofSnippet?.marks, [])
        XCTAssertEqual(byName[1].snippets.first?.labelMatched, false)
        XCTAssertEqual(byName[1].snippets.first?.marks, [TextMark(start: 0, length: 5)])

        XCTAssertTrue(MeetingSearch.search(" ", in: [roof]).isEmpty)
    }

    func testListSearchCountsEveryLineButShowsAFewSnippets() {
        let lines = (0..<10).map { ("S1", $0.isMultiple(of: 2) ? "budget item \($0)" : "other") }
        let hit = MeetingSearch.search("budget", in: [searchable(transcript(lines), title: "Q4")], snippetLimit: 2).first
        XCTAssertEqual(hit?.lineCount, 5)
        XCTAssertEqual(hit?.snippets.map(\.segment), [0, 2])
        XCTAssertEqual(hit?.snippets.map(\.startMs), [0, 2000])
    }

    func testLongLinesAreShortenedAroundTheMatch() {
        let text = String(repeating: "filler words here ", count: 10) + "the vendor quote" + String(repeating: " and more filler", count: 10)
        let (short, marks) = MeetingSearch.shortened(text, around: MeetingSearch.marks(of: "vendor", in: text), length: 60)
        XCTAssertTrue(short.hasPrefix("…"))
        XCTAssertTrue(short.hasSuffix("…"))
        XCTAssertEqual(marks.count, 1)
        let characters = Array(short)
        XCTAssertEqual(String(characters[marks[0].start..<(marks[0].start + marks[0].length)]), "vendor")
        XCTAssertEqual(MeetingSearch.shortened("short line", around: [], length: 60).0, "short line")
    }

    func testFoldedTranscriptFollowsRenames() {
        var t = transcript([("S1", "Hi")])
        XCTAssertEqual(FoldedTranscript(t).labels["S1"], "speaker 1")
        t.speakers[0].name = "Zoë"
        XCTAssertEqual(FoldedTranscript(t).labels["S1"], "zoe")
    }

    func testSixHundredLinesSearchQuickly() {
        let words = ["vendor", "budget", "okay", "schedule", "export", "hiring"]
        let t = transcript((0..<600).map { ("S\($0 % 5 + 1)", "Line \($0) about the \(words[$0 % words.count]) and some more words to make it long.") })
        let folded = FoldedTranscript(t)
        measure {
            for query in ["v", "ve", "ven", "vend", "vendo", "vendor"] {
                _ = MeetingSearch.matches(of: query, in: t, folded: folded)
            }
        }
    }
}

final class TranscriptItemTests: XCTestCase {
    func testEveryLineWithoutAFilter() {
        XCTAssertEqual(TranscriptItem.items(count: 3, visible: nil), [.line(0), .line(1), .line(2)])
    }

    func testHiddenRunsBetweenBeforeAndAfterTheMatchingLines() {
        XCTAssertEqual(
            TranscriptItem.items(count: 10, visible: [2, 3, 7]),
            [.hidden(after: -1, count: 2), .line(2), .line(3), .hidden(after: 3, count: 3), .line(7), .hidden(after: 7, count: 2)]
        )
        XCTAssertEqual(TranscriptItem.items(count: 2, visible: [0, 1]), [.line(0), .line(1)])
    }

    func testNoMatchingLinesShowsNothing() {
        XCTAssertEqual(TranscriptItem.items(count: 5, visible: []), [])
    }

    func testLinesPastTheTranscriptOrRepeatedAreIgnored() {
        // Another meeting's line numbers must never index this transcript.
        XCTAssertEqual(TranscriptItem.items(count: 3, visible: [1, 1, 9]), [.hidden(after: -1, count: 1), .line(1), .hidden(after: 1, count: 1)])
    }
}

final class MeetingSearchEdgeTests: XCTestCase {
    private func transcript(_ texts: [String]) -> SpeakerTranscript {
        SpeakerTranscript(
            title: "Edge", durationMs: texts.count * 1000,
            engine: .init(model: "small.en", diarizer: "fluidaudio"),
            speakers: [.init(id: "S1")],
            segments: texts.enumerated().map { .init(speaker: "S1", startMs: $0 * 1000, endMs: $0 * 1000 + 900, text: $1) }
        )
    }

    func testAPartlyTypedSyllableIsNotRuledOut() {
        let t = transcript(["สวัสดีครับ"])
        XCTAssertFalse(MeetingSearch.matches(of: "สว", in: t, folded: FoldedTranscript(t)).isEmpty)
    }

    func testALongQueryStillMarksItsSnippet() {
        let needle = String(repeating: "abcdefghij ", count: 7).trimmingCharacters(in: .whitespaces)
        let text = String(repeating: "filler ", count: 20) + needle + String(repeating: " tail", count: 20)
        let t = transcript([text])
        let hit = MeetingSearch.search(needle, in: [MeetingSearch.Searchable(id: UUID(), title: "x", transcript: t, folded: FoldedTranscript(t))]).first
        XCTAssertEqual(hit?.lineCount, 1)
        XCTAssertFalse(hit?.snippets.first?.marks.isEmpty ?? true, "a text match is never shown as a name-only match")
    }

    func testAMarkRunningPastTheCutIsClipped() {
        let text = String(repeating: "x", count: 100) + "vendor" + String(repeating: "y", count: 100)
        let (short, marks) = MeetingSearch.shortened(text, around: [TextMark(start: 100, length: 6)], length: 4)
        XCTAssertEqual(marks.count, 1)
        let characters = Array(short)
        XCTAssertEqual(String(characters[marks[0].start..<(marks[0].start + marks[0].length)]), "vend")
    }
}

final class MeetingSearchScriptTests: XCTestCase {
    private func transcript(_ text: String, title: String) -> SpeakerTranscript {
        SpeakerTranscript(
            title: title, durationMs: 1000, engine: .init(model: "small.en", diarizer: "fluidaudio"),
            speakers: [.init(id: "S1")], segments: [.init(speaker: "S1", startMs: 0, endMs: 900, text: text)]
        )
    }

    private func hit(_ query: String, text: String, title: String = "Meeting") -> MeetingSearch.MeetingHit? {
        let t = transcript(text, title: title)
        return MeetingSearch.search(query, in: [MeetingSearch.Searchable(id: UUID(), title: title, transcript: t, folded: FoldedTranscript(t, title: title))]).first
    }

    func testDecomposedTitlesAndTextMatchATypedQuery() {
        // File names come back decomposed (NFD) on macOS; queries are typed NFC.
        let title = "회의록 がぎ".decomposedStringWithCanonicalMapping
        let text = "오늘 회의는 짧았다".decomposedStringWithCanonicalMapping
        let found = hit("회의", text: text, title: title)
        XCTAssertFalse(found?.titleMarks.isEmpty ?? true)
        XCTAssertEqual(found?.lineCount, 1)
        XCTAssertFalse(hit("が", text: "x", title: title)?.titleMarks.isEmpty ?? true)
        let t = transcript(text, title: title)
        XCTAssertEqual(MeetingSearch.matches(of: "회의", in: t, folded: FoldedTranscript(t)).count, 1)
    }

    func testArabicAndHebrewVowelMarksAreIgnored() {
        XCTAssertEqual(hit("كتب", text: "كَتَبَ الرسالة")?.lineCount, 1)
        XCTAssertEqual(hit("שלום", text: "שָׁלוֹם לכולם")?.lineCount, 1)
    }
}
