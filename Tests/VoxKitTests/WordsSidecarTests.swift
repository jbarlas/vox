import XCTest

@testable import VoxKit

/// The words sidecar (`words/<session-id>.json`), its store and its
/// lifetime inside `SessionHistory`, `DeliveryReceipt`, `r_hash`, and the
/// clip arithmetic. Synthetic transcripts in a throwaway VOX_HOME.
final class WordsSidecarTests: XCTestCase {
    private var home: URL!
    private var paths: VoxPaths!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vox-words-\(UUID().uuidString)")
        paths = VoxPaths(environment: ["VOX_HOME": home.path])
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private let raw = "Ask Zefferin about the light switch."
    private var words: [TimedWord] {
        [
            TimedWord(wordIndex: 0, t0Ms: 120, t1Ms: 400, p: 0.98),
            TimedWord(wordIndex: 1, t0Ms: 450, t1Ms: 900, p: 0.31),
            TimedWord(wordIndex: 2, t0Ms: 950, t1Ms: 1200, p: 0.9),
            // index 3 ("the") has no timing
            TimedWord(wordIndex: 4, t0Ms: 1400, t1Ms: 1650, p: 0.86),
            TimedWord(wordIndex: 5, t0Ms: 1650, t1Ms: 2100, p: 0.5),
        ]
    }
    private let prompt = PromptBuilder.Prompt(text: "Glossary: Zephyrine, Lightswitch.", includedTerms: ["Zephyrine", "Lightswitch"], offeredTerms: 2)

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    // MARK: - r_hash

    func testRHashIsFNV1a64() {
        XCTAssertEqual(TranscriptHash.rHash(""), "fnv1a64:cbf29ce484222325")
        XCTAssertEqual(TranscriptHash.rHash("a"), "fnv1a64:af63dc4c8601ec8c")
        XCTAssertEqual(TranscriptHash.rHash("foobar"), "fnv1a64:85944171f73967e8")
        XCTAssertNotEqual(TranscriptHash.rHash("light switch"), TranscriptHash.rHash("Lightswitch"))
    }

    // MARK: - Sidecar

    func testRoundTripKeepsTimesToTheCentisecondAndMarksUntimedWords() throws {
        let sidecar = WordsSidecar(raw: raw, words: words, prompt: prompt)
        XCTAssertEqual(sidecar.n, 6)
        XCTAssertEqual(sidecar.cs[0], [12, 28])
        XCTAssertEqual(sidecar.cs[1], [5, 45], "gap from the previous word's end")
        XCTAssertEqual(sidecar.cs[3], WordsSidecar.unknownTiming)
        XCTAssertEqual(sidecar.cs[4], [20, 25], "gap runs from the last timed word")
        XCTAssertEqual(Data(base64Encoded: sidecar.p)?[3], WordsSidecar.unknownConfidence)

        let decoded = try VoxJSON.decoder().decode(WordsSidecar.self, from: VoxJSON.encoder().encode(sidecar))
        let timed = try XCTUnwrap(decoded.timedWords(for: raw))
        XCTAssertEqual(timed.count, 6)
        XCTAssertNil(timed[3])
        for word in words {
            let back = try XCTUnwrap(timed[word.wordIndex])
            XCTAssertEqual(back.t0Ms, word.t0Ms)
            XCTAssertEqual(back.t1Ms, word.t1Ms)
            XCTAssertEqual(back.p, word.p, accuracy: 1.0 / 255)
        }
    }

    func testJSONShapeHasNoTranscriptText() throws {
        let sidecar = WordsSidecar(raw: raw, words: words, prompt: prompt)
        let json = try VoxJSON.string(sidecar)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["v", "r_hash", "n", "cs", "p", "prompt", "prompt_terms"])
        XCTAssertEqual(object["v"] as? Int, 1)
        XCTAssertEqual(object["prompt"] as? String, prompt.text)
        XCTAssertFalse(json.contains("Zefferin"), "R's words are never stored")
        XCTAssertFalse(json.contains("light"))
    }

    func testTruncatedPromptRecordsWhereItWasCut() {
        let cut = PromptBuilder.Prompt(text: "Glossary: A.", includedTerms: ["A"], offeredTerms: 37)
        let sidecar = WordsSidecar(raw: raw, words: [], prompt: cut)
        XCTAssertEqual(sidecar.promptTerms, 37)
        XCTAssertEqual(sidecar.promptTruncatedAt, 1)
        XCTAssertNil(WordsSidecar(raw: raw, words: [], prompt: prompt).promptTruncatedAt)
    }

    func testASidecarForADifferentTranscriptIsIgnored() {
        let sidecar = WordsSidecar(raw: raw, words: words, prompt: prompt)
        XCTAssertNotNil(sidecar.timedWords(for: raw))
        // Same word count, different text: r_hash mismatch.
        XCTAssertNil(sidecar.timedWords(for: "Ask Zephyrine about the light switch."))
        // Different word count.
        XCTAssertNil(sidecar.timedWords(for: "Ask Zephyrine about the Lightswitch."))
        var tampered = sidecar
        tampered.n = 5
        XCTAssertNil(tampered.timedWords(for: raw), "n must equal the word count")
        var newer = sidecar
        newer.v = 2
        XCTAssertNil(newer.timedWords(for: raw))
        var short = sidecar
        short.cs.removeLast()
        XCTAssertNil(short.timedWords(for: raw))
    }

    func testOutOfRangeWordIndicesAreDropped() {
        let sidecar = WordsSidecar(raw: "one two", words: [TimedWord(wordIndex: 7, t0Ms: 0, t1Ms: 10, p: 1)], prompt: nil)
        XCTAssertEqual(sidecar.cs, [WordsSidecar.unknownTiming, WordsSidecar.unknownTiming])
        XCTAssertNil(sidecar.prompt)
    }

    func testANaNConfidenceIsStoredAsUnknownInsteadOfTrapping() throws {
        let sidecar = WordsSidecar(raw: "one two", words: [
            TimedWord(wordIndex: 0, t0Ms: 0, t1Ms: 100, p: .nan),
            TimedWord(wordIndex: 1, t0Ms: 100, t1Ms: 200, p: .infinity),
        ], prompt: nil)
        XCTAssertEqual(Data(base64Encoded: sidecar.p).map(Array.init), [WordsSidecar.unknownConfidence, WordsSidecar.unknownConfidence])
        XCTAssertNotNil(sidecar.timedWords(for: "one two")?[0], "the times are still kept")
    }

    func testAnExactPromptRecordsNoTermCount() {
        let exact = PromptBuilder.Prompt(text: "Glossary: Zephyrine.", includedTerms: [], offeredTerms: 0)
        let sidecar = WordsSidecar(raw: raw, words: [], prompt: exact)
        XCTAssertEqual(sidecar.prompt, "Glossary: Zephyrine.")
        XCTAssertNil(sidecar.promptTerms, "nil, not a claim of zero terms")
        XCTAssertNil(sidecar.promptTruncatedAt)
    }

    // MARK: - Store and history lifetime

    private func entry(_ text: String = "Ask Zefferin about the light switch.") -> SessionEntry {
        SessionEntry(transcript: text, rawTranscript: text, mode: "Raw", model: "small.en")
    }

    func testAppendWritesTheSidecarOwnerOnly() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        let store = WordsStore(paths: paths)
        let first = entry()
        try history.append(first, words: WordsSidecar(raw: raw, words: words, prompt: prompt))
        XCTAssertEqual(try mode(store.directory), 0o700)
        XCTAssertEqual(try mode(store.url(for: first.id)), 0o600)
        XCTAssertNotNil(store.timedWords(id: first.id, raw: raw))
        // Still 0600 after a rewrite.
        try store.write(WordsSidecar(raw: raw, words: [], prompt: nil), id: first.id)
        XCTAssertEqual(try mode(store.url(for: first.id)), 0o600)
        // No temporary files left behind.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [first.id.uuidString.lowercased() + ".json"])
        // An append without words writes nothing.
        let second = entry()
        try history.append(second)
        XCTAssertNil(store.read(id: second.id))
    }

    func testTrimDeletesTheTrimmedEntrysSidecar() throws {
        let history = SessionHistory(paths: paths, limit: 2)
        let store = WordsStore(paths: paths)
        let entries = (0..<3).map { _ in entry() }
        for item in entries { try history.append(item, words: WordsSidecar(raw: raw, words: words, prompt: nil)) }
        XCTAssertNil(store.read(id: entries[0].id), "trimmed with its entry")
        XCTAssertNotNil(store.read(id: entries[1].id))
        XCTAssertNotNil(store.read(id: entries[2].id))
    }

    func testClearDeletesEverySidecar() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(entry(), words: WordsSidecar(raw: raw, words: words, prompt: prompt))
        try history.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: WordsStore(paths: paths).directory.path))
    }

    func testReplaceOriginalRewritesOrDropsTheSidecar() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        let store = WordsStore(paths: paths)
        let item = entry()
        try history.append(item, words: WordsSidecar(raw: raw, words: words, prompt: prompt))

        // A sidecar for the new text replaces the old one.
        let newRaw = "Ask Zephyrine about the Lightswitch."
        let replacement = WordsSidecar(raw: newRaw, words: [TimedWord(wordIndex: 1, t0Ms: 400, t1Ms: 900, p: 0.7)], prompt: prompt)
        XCTAssertTrue(try history.update(id: item.id, words: replacement) { $0.rawTranscript = newRaw })
        XCTAssertEqual(store.read(id: item.id), replacement)

        // A new text with no (or a mismatched) sidecar: the stale one goes.
        XCTAssertTrue(try history.update(id: item.id, words: replacement) { $0.rawTranscript = "Something else entirely." })
        XCTAssertNil(store.read(id: item.id))

        // Changing anything but the raw transcript leaves it alone.
        try store.write(WordsSidecar(raw: "Something else entirely.", words: [], prompt: nil), id: item.id)
        XCTAssertTrue(try history.update(id: item.id) { $0.retranscribedWith = "large-v3" })
        XCTAssertNotNil(store.read(id: item.id))
    }

    func testOrphanSweepRemovesOnlySidecarsWithNoEntry() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        let store = WordsStore(paths: paths)
        let kept = entry()
        try history.append(kept, words: WordsSidecar(raw: raw, words: words, prompt: nil))
        let orphan = UUID()
        try store.write(WordsSidecar(raw: raw, words: words, prompt: nil), id: orphan)
        let temporary = store.directory.appendingPathComponent(".leftover.tmp")
        FileManager.default.createFile(atPath: temporary.path, contents: Data())
        let unrelated = store.directory.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: unrelated.path, contents: Data())

        XCTAssertEqual(history.sweepOrphanWords(), 2)
        XCTAssertNotNil(store.read(id: kept.id))
        XCTAssertNil(store.read(id: orphan))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "never deletes what it didn't write")
    }

    func testOrphanSweepWorksOnASharedInstance() throws {
        // Same lock order as append (in-process lock, then the file lock):
        // the instance that appends can also sweep, from several threads.
        let history = SessionHistory(paths: paths, limit: nil)
        let store = WordsStore(paths: paths)
        try store.write(WordsSidecar(raw: raw, words: words, prompt: nil), id: UUID())
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            if index % 2 == 0 {
                try? history.append(self.entry(), words: WordsSidecar(raw: self.raw, words: self.words, prompt: nil))
            } else {
                history.sweepOrphanWords()
            }
        }
        let ids = Set(try history.entries().map(\.id))
        XCTAssertEqual(store.ids(), ids, "every entry kept its sidecar; the orphan went")
    }

    func testDeletingCorruptBackupsSweepsTheirSidecars() throws {
        let store = WordsStore(paths: paths)
        let stranded = UUID()
        try store.write(WordsSidecar(raw: raw, words: words, prompt: nil), id: stranded)
        try paths.createSupportDirectories()
        try Data("not json".utf8).write(to: paths.sessionsFile)
        let history = SessionHistory(paths: paths, limit: nil)
        let fresh = entry()
        try history.append(fresh, words: WordsSidecar(raw: raw, words: words, prompt: nil))  // sets the corrupt file aside
        XCTAssertEqual(history.corruptBackups().count, 1)
        XCTAssertEqual(history.sweepOrphanWords(), 0, "not while a backup may own it")
        XCTAssertEqual(history.deleteCorruptBackups(), 1)
        XCTAssertNil(store.read(id: stranded), "swept with its backup")
        XCTAssertNotNil(store.read(id: fresh.id))
    }

    func testOrphanSweepDeletesNothingWhenHistoryCantBeTrusted() throws {
        let store = WordsStore(paths: paths)
        let orphan = UUID()
        try store.write(WordsSidecar(raw: raw, words: words, prompt: nil), id: orphan)
        XCTAssertEqual(store.sweepOrphans(sessions: nil), 0)
        // A corrupt history set aside: its entries' sidecars aren't orphans.
        try paths.createSupportDirectories()
        try Data("not json".utf8).write(to: paths.sessionsFile)
        XCTAssertEqual(SessionHistory(paths: paths, limit: nil).sweepOrphanWords(), 0)
        XCTAssertNotNil(store.read(id: orphan))
    }

    // MARK: - Receipt and envelope

    func testReceiptHasAnIDOnlyWhenPersisted() {
        let id = UUID()
        XCTAssertEqual(DeliveryReceipt(entryID: id, persisted: true).entryID, id)
        XCTAssertNil(DeliveryReceipt(entryID: id, persisted: false).entryID)
        XCTAssertEqual(DeliveryReceipt(entryID: id, persisted: false, output: "{}").output, "{}")
    }

    func testRecordEnvelopeIsUnchangedByWordsAndPrompt() throws {
        let started = ISO8601.date(from: "2026-08-31T14:02:11Z")!
        var result = RecordResult(
            transcript: raw, rawTranscript: raw, mode: "Raw", modeKind: .raw, model: "small.en", language: "en",
            durationMs: 2000, audioDurationMs: 1800, stopReason: .silence, startedAt: started,
            finishedAt: started.addingTimeInterval(2), timings: RecordTimings()
        )
        let plain = try VoxJSON.string(RecordEnvelope(result: result))
        result.words = words
        result.prompt = prompt
        let withWords = try VoxJSON.string(RecordEnvelope(result: result))
        XCTAssertEqual(plain, withWords, "--output json is unchanged")
        let decoded = try VoxJSON.decoder().decode(RecordEnvelope.self, from: Data(withWords.utf8))
        XCTAssertNil(decoded.result?.words)
        XCTAssertNil(decoded.result?.prompt)
    }

    // MARK: - Clips

    func testClipSampleRangeIsClampedToTheRecording() {
        XCTAssertEqual(AudioClip.sampleRange(milliseconds: 500..<1500, sampleRate: 16_000, sampleCount: 48_000), 8_000..<24_000)
        XCTAssertEqual(AudioClip.sampleRange(milliseconds: -1000..<1000, sampleRate: 16_000, sampleCount: 48_000), 0..<16_000)
        XCTAssertEqual(AudioClip.sampleRange(milliseconds: 2500..<9000, sampleRate: 16_000, sampleCount: 48_000), 40_000..<48_000)
        XCTAssertTrue(AudioClip.sampleRange(milliseconds: 5000..<6000, sampleRate: 16_000, sampleCount: 48_000).isEmpty)
    }

    func testClipWordTimesMoveOntoTheRecordingTimeline() {
        let shifted = AudioClip.shift([TimedWord(wordIndex: 0, t0Ms: 100, t1Ms: 300, p: 0.5)], byMs: 2000)
        XCTAssertEqual(shifted, [TimedWord(wordIndex: 0, t0Ms: 2100, t1Ms: 2300, p: 0.5)])
    }
}
