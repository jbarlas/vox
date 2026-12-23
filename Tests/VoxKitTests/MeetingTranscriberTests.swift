import XCTest

@testable import VoxKit

/// Meetings core: merge, renderers, speaker labels and the transcriber,
/// with a fake recognizer and a fake diarizer. All text is synthetic.
final class MeetingTranscriberTests: XCTestCase {
    // MARK: Fakes

    struct FakeRecognizer: MeetingSpeechRecognizer {
        var transcript: TimedTranscript
        func transcribe(samples: [Float], sampleRate: Double, progress: (@Sendable (Double) -> Void)?) async throws -> TimedTranscript {
            progress?(0.5)
            progress?(1)
            return transcript
        }
    }

    struct FakeDiarizer: Diarizer {
        var turns: [SpeakerTurn]
        var error: Error?
        var name: String { "fake" }
        final class Seen: @unchecked Sendable { var count: Int?? = nil }
        var seen = Seen()
        func diarize(_ request: DiarizationRequest, progress: (@Sendable (Double) -> Void)?) async throws -> [SpeakerTurn] {
            seen.count = .some(request.speakerCount)
            if let error { throw error }
            return turns
        }
    }

    /// A transcript whose words are evenly timed: `words` per segment, each
    /// word `wordMs` long, segments back to back.
    private func timed(_ segments: [(String, Int)], wordMs: Int = 300) -> TimedTranscript {
        var timedSegments: [TimedSegment] = []
        var words: [TimedWord] = []
        var index = 0
        for (text, start) in segments {
            let count = WordDiff.words(text).count
            for offset in 0..<count {
                let t0 = start + offset * wordMs
                words.append(TimedWord(wordIndex: index, t0Ms: t0, t1Ms: t0 + wordMs, p: 0.9))
                index += 1
            }
            timedSegments.append(TimedSegment(text: text, startMs: start, endMs: start + count * wordMs))
        }
        return TimedTranscript(text: segments.map(\.0).joined(separator: " "), segments: timedSegments, words: words, language: "en")
    }

    // MARK: Merge

    func testSegmentsGoToTheTurnTheyOverlapAndVoicesAreNumberedByFirstSpeech() {
        let transcript = timed([("Hey thanks for calling back.", 0), ("No problem at all.", 3000)])
        let turns = [SpeakerTurn(speaker: "B", startMs: 0, endMs: 2500), SpeakerTurn(speaker: "A", startMs: 2900, endMs: 5000)]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.speakers.map(\.id), ["S1", "S2"])
        XCTAssertEqual(merged.segments.map(\.speaker), ["S1", "S2"])
        XCTAssertEqual(merged.segments.map(\.text), ["Hey thanks for calling back.", "No problem at all."])
        XCTAssertEqual(merged.segments[1].startMs, 3000)
    }

    func testAWhisperSegmentSpanningASpeakerChangeIsSplitAtTheWord() {
        // One whisper segment, six words of 300 ms: the voice changes at 900 ms.
        let transcript = timed([("How are you? Fine, thanks.", 0)])
        let turns = [SpeakerTurn(speaker: "a", startMs: 0, endMs: 900), SpeakerTurn(speaker: "b", startMs: 900, endMs: 1500)]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.map(\.text), ["How are you?", "Fine, thanks."])
        XCTAssertEqual(merged.segments.map(\.speaker), ["S1", "S2"])
        XCTAssertEqual(merged.segments[1].startMs, 900)
    }

    func testALoneWordBetweenTwoRunsOfOneVoiceIsJitter() {
        let transcript = timed([("one two three four five", 0)])
        // "three" (600–900) falls mostly in a 200 ms sliver of another voice.
        let turns = [
            SpeakerTurn(speaker: "a", startMs: 0, endMs: 600), SpeakerTurn(speaker: "b", startMs: 600, endMs: 800),
            SpeakerTurn(speaker: "a", startMs: 800, endMs: 1500),
        ]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.count, 1)
        XCTAssertEqual(merged.speakers.count, 1)
        XCTAssertEqual(merged.segments[0].text, "one two three four five")
    }

    func testAOneWordReplyInATurnOfItsOwnIsKept() {
        // One whisper segment; B says "Yes." in a 500 ms turn of their own.
        let transcript = timed([("Did you finish it? Yes. Then let's ship it.", 0)], wordMs: 300)
        // Words: Did 0, you 300, finish 600, it 900, Yes 1200, Then 1500, …
        let turns = [
            SpeakerTurn(speaker: "a", startMs: 0, endMs: 1200), SpeakerTurn(speaker: "b", startMs: 1200, endMs: 1500),
            SpeakerTurn(speaker: "a", startMs: 1500, endMs: 3000),
        ]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.map(\.text), ["Did you finish it?", "Yes.", "Then let's ship it."])
        XCTAssertEqual(merged.segments.map(\.speaker), ["S1", "S2", "S1"])
    }

    func testTheFirstWordOfANewSegmentGoesWithTheRestOfIt() {
        // Whisper starts a new segment at the turn change, but "Great,"
        // starts early and reaches back into the previous turn.
        let transcript = TimedTranscript(
            text: "That should work. Great, then we can ship it.",
            segments: [TimedSegment(text: "That should work.", startMs: 0, endMs: 900), TimedSegment(text: "Great, then we can ship it.", startMs: 900, endMs: 2700)],
            words: [
                TimedWord(wordIndex: 0, t0Ms: 0, t1Ms: 300, p: 1), TimedWord(wordIndex: 1, t0Ms: 300, t1Ms: 600, p: 1),
                TimedWord(wordIndex: 2, t0Ms: 600, t1Ms: 900, p: 1),
                TimedWord(wordIndex: 3, t0Ms: 900, t1Ms: 1300, p: 1), TimedWord(wordIndex: 4, t0Ms: 1300, t1Ms: 1600, p: 1),
                TimedWord(wordIndex: 5, t0Ms: 1600, t1Ms: 1900, p: 1), TimedWord(wordIndex: 6, t0Ms: 1900, t1Ms: 2200, p: 1),
                TimedWord(wordIndex: 7, t0Ms: 2200, t1Ms: 2500, p: 1), TimedWord(wordIndex: 8, t0Ms: 2500, t1Ms: 2700, p: 1),
            ],
            language: "en"
        )
        let turns = [SpeakerTurn(speaker: "a", startMs: 0, endMs: 1200), SpeakerTurn(speaker: "b", startMs: 1200, endMs: 3000)]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.map(\.text), ["That should work.", "Great, then we can ship it."])
        XCTAssertEqual(merged.segments.map(\.speaker), ["S1", "S2"])
    }

    func testAOneWordAnswerStartingASegmentKeepsItsVoice() {
        let transcript = timed([("Ready?", 0), ("Yes. I am ready now.", 300)])
        let turns = [SpeakerTurn(speaker: "a", startMs: 0, endMs: 600), SpeakerTurn(speaker: "b", startMs: 600, endMs: 2100)]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        // "Yes." (300–600) is a's, and a finished utterance: it stays a's
        // rather than joining the rest of its segment.
        XCTAssertEqual(merged.segments.map(\.text), ["Ready?", "Yes.", "I am ready now."])
        XCTAssertEqual(merged.segments.map(\.speaker), ["S1", "S1", "S2"])
    }

    func testPunctuationBetweenWordsIsNeverDropped() {
        let transcript = timed([("Let me think …", 0), ("— okay, so", 900), ("fine.", 1500)])
        let turns = [SpeakerTurn(speaker: "a", startMs: 0, endMs: 900), SpeakerTurn(speaker: "b", startMs: 900, endMs: 3000)]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.map(\.text), ["Let me think … —", "okay, so fine."])
    }

    func testAnUnfinishedSentenceOfOneVoiceJoinsItsContinuationUnlessTheGapIsLong() {
        let transcript = timed([("So the first", 0), ("thought is done.", 1000), ("A new one.", 2300), ("and then", 4000), ("much later", 10_000)])
        let turns = [SpeakerTurn(speaker: "a", startMs: 0, endMs: 12_000)]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.map(\.text), ["So the first thought is done.", "A new one.", "and then", "much later"])
        XCTAssertEqual(merged.segments[0].endMs, 1900)
        XCTAssertEqual(Set(merged.segments.map(\.speaker)), ["S1"])
    }

    func testAWordInAGapGoesToTheNearestTurn() {
        let transcript = timed([("Hello there.", 5000)])
        let turns = [SpeakerTurn(speaker: "a", startMs: 0, endMs: 1000), SpeakerTurn(speaker: "b", startMs: 6000, endMs: 7000)]
        XCTAssertEqual(DiarizationMerge.merge(transcript, turns: turns).segments.map(\.speaker), ["S1"])
        // S1 is "b" here: the only voice that spoke.
        XCTAssertEqual(DiarizationMerge.speaker(startMs: 5000, endMs: 5300, turns: turns), "b")
    }

    func testWithoutWordTimesWholeSegmentsAreAttributed() {
        var transcript = timed([("Hey there.", 0), ("Hi.", 2000)])
        transcript.words = nil
        let turns = [SpeakerTurn(speaker: "a", startMs: 0, endMs: 1500), SpeakerTurn(speaker: "b", startMs: 1500, endMs: 3000)]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.map(\.speaker), ["S1", "S2"])
        XCTAssertEqual(merged.segments.map(\.text), ["Hey there.", "Hi."])
    }

    func testNoTurnsAtAllIsOneSpeaker() {
        let merged = DiarizationMerge.merge(timed([("Only me", 0), ("still me.", 700)]), turns: [])
        XCTAssertEqual(merged.speakers.map(\.id), ["S1"])
        XCTAssertEqual(merged.segments.map(\.text), ["Only me still me."])
    }

    func testEveryWordSurvivesTheMerge() {
        let transcript = timed([("alpha beta gamma", 0), ("delta - epsilon", 900), ("zeta eta", 1800)])
        let turns = [
            SpeakerTurn(speaker: "x", startMs: 0, endMs: 500), SpeakerTurn(speaker: "y", startMs: 500, endMs: 1400),
            SpeakerTurn(speaker: "x", startMs: 1400, endMs: 3000),
        ]
        let merged = DiarizationMerge.merge(transcript, turns: turns)
        XCTAssertEqual(merged.segments.map(\.text).joined(separator: " "), transcript.text)
        XCTAssertEqual(merged.segments.map(\.startMs), merged.segments.map(\.startMs).sorted())
    }

    // MARK: Renderers

    private var sample: SpeakerTranscript {
        SpeakerTranscript(
            title: "Weekly sync", startedAt: Date(timeIntervalSince1970: 1_766_066_700), durationMs: 3_728_000,
            sourceFile: "sync.m4a", language: "en", engine: .init(model: "base.en", diarizer: "fake"),
            speakers: [.init(id: "S1"), .init(id: "S2", name: "Alex")],
            segments: [
                .init(speaker: "S1", startMs: 0, endMs: 1500, text: "Hey thanks for calling back."),
                .init(speaker: "S2", startMs: 2000, endMs: 4000, text: "No problem."),
                .init(speaker: "S1", startMs: 3_728_000, endMs: 3_729_000, text: "Bye\nnow."),
            ]
        )
    }

    func testLabeledText() {
        let text = SpeakerTranscriptText.render(sample, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(text, """
            Weekly sync
            2025-12-18 14:05

            [0:00] Speaker 1: Hey thanks for calling back.
            [0:02] Alex: No problem.
            [1:02:08] Speaker 1: Bye now.

            """)
    }

    func testLabeledTextWithoutTitleOrDateIsJustTheLines() {
        var transcript = sample
        transcript.title = nil
        transcript.startedAt = nil
        XCTAssertTrue(SpeakerTranscriptText.render(transcript).hasPrefix("[0:00] Speaker 1:"))
    }

    func testNotesAreNeverInTheLabeledText() {
        var transcript = sample
        transcript.notes = MeetingNotes(text: "SECRET SUMMARY", mode: "meeting-notes", llmModel: nil, createdAt: Date())
        XCTAssertFalse(SpeakerTranscriptText.render(transcript).contains("SECRET SUMMARY"))
    }

    func testJSONRoundTripsAndIsSnakeCase() throws {
        let json = try SpeakerTranscriptFormat.json.render(sample)
        XCTAssertTrue(json.contains("\"duration_ms\" : 3728000"))
        XCTAssertTrue(json.contains("\"start_ms\""))
        XCTAssertTrue(json.contains("\"version\" : 1"))
        let decoded = try VoxJSON.decoder().decode(SpeakerTranscript.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, sample)
    }

    func testTimestamps() {
        XCTAssertEqual(SpeakerTranscriptText.timestamp(0), "0:00")
        XCTAssertEqual(SpeakerTranscriptText.timestamp(2999), "0:02")
        XCTAssertEqual(SpeakerTranscriptText.timestamp(760_000), "12:40")
        XCTAssertEqual(SpeakerTranscriptText.timestamp(3_728_000), "1:02:08")
    }

    func testTalkShareAndSegmentAtTime() {
        let share = sample.talkShare
        XCTAssertEqual(share["S2"]!, 2000.0 / 4500.0, accuracy: 0.0001)
        XCTAssertNil(SpeakerTranscript(durationMs: 0, engine: .init(model: nil, diarizer: "x"), speakers: [], segments: []).segmentIndex(at: 5))
        XCTAssertEqual(sample.segmentIndex(at: 2500), 1)
        XCTAssertEqual(sample.segmentIndex(at: 0), 0)
    }

    // MARK: Labels

    func testLabelParsing() throws {
        XCTAssertEqual(try SpeakerLabels.parse("Speaker 1=Alex"), .init(speakerID: "S1", name: "Alex"))
        XCTAssertEqual(try SpeakerLabels.parse("speaker2 = Sam Lee"), .init(speakerID: "S2", name: "Sam Lee"))
        XCTAssertEqual(try SpeakerLabels.parse("3=Jo"), .init(speakerID: "S3", name: "Jo"))
        XCTAssertEqual(try SpeakerLabels.parse("S4="), .init(speakerID: "S4", name: nil))
        XCTAssertEqual(try SpeakerLabels.parse("1=a=b").name, "a=b")
        XCTAssertThrowsError(try SpeakerLabels.parse("Alex"))
        XCTAssertThrowsError(try SpeakerLabels.parse("Bob=Alex"))
        XCTAssertThrowsError(try SpeakerLabels.parse("Speaker 0=Alex"))
    }

    func testApplyingALabelForAMissingSpeakerThrows() throws {
        var transcript = sample
        try SpeakerLabels.apply([.init(speakerID: "S1", name: "Me")], to: &transcript)
        XCTAssertEqual(transcript.speakers[0].label, "Me")
        XCTAssertThrowsError(try SpeakerLabels.apply([.init(speakerID: "S9", name: "X")], to: &transcript))
        XCTAssertEqual(SpeakerTranscript.Speaker(id: "S2", name: "  ").label, "Speaker 2")
    }

    // MARK: Transcriber

    func testTranscriberRunsBothStagesAndReportsProgressInOrder() async throws {
        let recognizer = FakeRecognizer(transcript: timed([("Hello.", 0), ("Hi back.", 1000)]))
        let diarizer = FakeDiarizer(turns: [SpeakerTurn(speaker: "0", startMs: 0, endMs: 900), SpeakerTurn(speaker: "1", startMs: 900, endMs: 2000)])
        final class Log: @unchecked Sendable { var fractions: [Double] = [] }
        let log = Log()
        let result = try await MeetingTranscriber(recognizer: recognizer, diarizer: diarizer).transcribe(
            samples: Array(repeating: 0, count: 32_000), sampleRate: 16_000,
            options: .init(speakerCount: 2, title: "t", model: "base.en")
        ) { log.fractions.append($0.fraction) }
        XCTAssertEqual(result.durationMs, 2000)
        XCTAssertEqual(result.speakers.count, 2)
        XCTAssertEqual(result.engine, .init(model: "base.en", diarizer: "fake"))
        XCTAssertEqual(diarizer.seen.count, .some(2))
        XCTAssertEqual(log.fractions, log.fractions.sorted())
        XCTAssertNil(result.diarizationError)
    }

    func testADiarizationFailureKeepsTheTranscriptAsOneSpeaker() async throws {
        let recognizer = FakeRecognizer(transcript: timed([("Hello.", 0), ("Hi back.", 1000)]))
        let diarizer = FakeDiarizer(turns: [], error: VoxError.model("Diarization models are not installed"))
        let result = try await MeetingTranscriber(recognizer: recognizer, diarizer: diarizer)
            .transcribe(samples: [0, 0], sampleRate: 16_000)
        XCTAssertEqual(result.segments.map(\.text), ["Hello.", "Hi back."])
        XCTAssertEqual(Set(result.segments.map(\.speaker)), ["S1"])
        XCTAssertEqual(result.diarizationError, "Diarization models are not installed")
        XCTAssertEqual(result.engine.diarizer, "none")
    }

    func testOneSpeakerSkipsTheDiarizer() async throws {
        let recognizer = FakeRecognizer(transcript: timed([("Hello.", 0)]))
        let diarizer = FakeDiarizer(turns: [], error: VoxError.model("should not run"))
        let result = try await MeetingTranscriber(recognizer: recognizer, diarizer: diarizer)
            .transcribe(samples: [0], sampleRate: 16_000, options: .init(speakerCount: 1))
        XCTAssertNil(result.diarizationError)
        XCTAssertEqual(result.engine.diarizer, "none")
        XCTAssertNil(diarizer.seen.count)
    }
}

final class SpeakerTranscriptFileTests: XCTestCase {
    func testReadsItsOwnJSONAndRefusesOtherVersions() throws {
        let transcript = SpeakerTranscript(durationMs: 10, engine: .init(model: "m", diarizer: "none"), speakers: [.init(id: "S1")], segments: [.init(speaker: "S1", startMs: 0, endMs: 10, text: "hi")])
        let json = try SpeakerTranscriptFormat.json.render(transcript)
        XCTAssertEqual(try SpeakerTranscriptFile.read(Data(json.utf8)), transcript)
        XCTAssertThrowsError(try SpeakerTranscriptFile.read(Data(json.replacingOccurrences(of: "\"version\" : 1", with: "\"version\" : 2").utf8)))
        XCTAssertThrowsError(try SpeakerTranscriptFile.read(Data("{}".utf8)))
        XCTAssertThrowsError(try SpeakerTranscriptFile.read(Data("nope".utf8)))
    }

    func testDiarizationModelsReportMissingFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let models = DiarizationModels(directory: dir)
        XCTAssertFalse(models.isInstalled)
        XCTAssertEqual(models.missingFiles, DiarizationModels.requiredFiles)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for file in DiarizationModels.requiredFiles { FileManager.default.createFile(atPath: models.url(file).path, contents: Data()) }
        XCTAssertFalse(models.isInstalled, "a folder without the revision marker isn't an install")
        XCTAssertEqual(DiarizationModels(paths: VoxPaths(supportDirectory: dir)).directory.lastPathComponent, "speaker-diarization-coreml")
    }

    func testTheManifestCoversEveryRequiredModelAndTheLicense() {
        let paths = DiarizationModels.files.map(\.path)
        for required in DiarizationModels.requiredFiles {
            XCTAssertTrue(paths.contains { $0 == required || $0.hasPrefix(required + "/") }, required)
        }
        XCTAssertTrue(paths.contains("LICENSE"))
        XCTAssertTrue(DiarizationModels.files.allSatisfy { $0.sha256.count == 64 && $0.bytes > 0 })
        XCTAssertEqual(DiarizationModels.totalBytes, 21_623_423)
        XCTAssertEqual(
            DiarizationModels.downloadURL(for: DiarizationModels.files[0]).absoluteString,
            "https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/7eab74f3463c736418d0eb10296261ae581146c9/Segmentation.mlmodelc/analytics/coremldata.bin"
        )
    }

    private func fakeFiles() -> [DiarizationModels.File] {
        (DiarizationModels.requiredFiles + ["LICENSE"]).map { .init(path: $0, bytes: Int64($0.utf8.count), sha256: String(repeating: "a", count: 64)) }
    }

    /// Writes the file's own path as its content; the fake hash is "a"×64
    /// unless the content says "bad".
    private let fakeFetch: @Sendable (URL, URL) async throws -> Void = { source, destination in
        let path = source.path.components(separatedBy: "/resolve/\(DiarizationModels.revision)/").last ?? ""
        try Data(path.utf8).write(to: destination)
    }

    func testInstallVerifiesEachFileThenMovesTheFolderIntoPlace() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("models")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let models = DiarizationModels(directory: dir)
        final class Log: @unchecked Sendable { var values: [Double] = [] }
        let log = Log()
        try await models.install(fetch: fakeFetch, sha256: { _ in String(repeating: "a", count: 64) }, files: fakeFiles()) { log.values.append($0) }
        XCTAssertTrue(models.isInstalled)
        XCTAssertEqual(log.values.last, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.deletingLastPathComponent().path), ["models"], "no staging folder left")
        try models.remove()
        XCTAssertFalse(models.isInstalled)
    }

    func testAChecksumMismatchInstallsNothingAndKeepsTheOldInstall() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("models")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let models = DiarizationModels(directory: dir)
        try await models.install(fetch: fakeFetch, sha256: { _ in String(repeating: "a", count: 64) }, files: fakeFiles())
        do {
            try await models.install(
                fetch: fakeFetch,
                sha256: { $0.lastPathComponent == "LICENSE" ? String(repeating: "b", count: 64) : String(repeating: "a", count: 64) },
                files: fakeFiles()
            )
            XCTFail("expected a checksum error")
        } catch let error as VoxError {
            XCTAssertTrue(error.message.contains("checksum"))
        }
        XCTAssertTrue(models.isInstalled, "the earlier install is untouched")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.deletingLastPathComponent().path), ["models"])
    }
}
