import XCTest

@testable import VoxKit

/// Synthetic entries only; every test runs in a throwaway VOX_HOME.
private struct Candidate: Codable, Equatable {
    var heard: String
    var meant: String
    var seenAt: Date?
}

private func mode(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

class StoreKitTestCase: XCTestCase {
    var home: URL!
    var paths: VoxPaths!
    var files: PrivateDataFiles { paths.privateData }
    var violations: [(held: [String], requested: String)] = []
    private var savedHandler: (([String], String) -> Void)?

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vox-storekit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        paths = VoxPaths(supportDirectory: home)
        violations = []
        savedHandler = StoreLock.onNestingViolation
        // Record nesting instead of trapping; tests that don't expect any
        // assert the list is empty.
        StoreLock.onNestingViolation = { [weak self] held, requested in
            self?.violations.append((held, requested))
        }
    }

    override func tearDownWithError() throws {
        if let savedHandler { StoreLock.onNestingViolation = savedHandler }
        try? FileManager.default.removeItem(at: home)
    }

    func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}

// MARK: - SecureFile

final class SecureFileTests: StoreKitTestCase {
    func testAtomicWriteIs0600AfterASecondWrite() throws {
        let previous = umask(0o022)
        defer { umask(previous) }
        let url = home.appendingPathComponent("vocab/suggestions.json")
        try SecureFile.writeAtomically(Data("one".utf8), to: url)
        XCTAssertEqual(mode(url), 0o600)
        try SecureFile.writeAtomically(Data("two".utf8), to: url)
        XCTAssertEqual(mode(url), 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "two")
    }

    func testAtomicWriteTightensAnExisting0644File() throws {
        let url = home.appendingPathComponent("rules.json")
        try write("old", to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try SecureFile.writeAtomically(Data("new".utf8), to: url)
        XCTAssertEqual(mode(url), 0o600)
    }

    func testAtomicWriteLeavesNoStagingFile() throws {
        let url = home.appendingPathComponent("a.json")
        try SecureFile.writeAtomically(Data("x".utf8), to: url)
        try SecureFile.writeAtomically(Data("y".utf8), to: url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["a.json"])
    }

    func testMissingParentIsCreated0700() throws {
        let url = home.appendingPathComponent("issues/audio/x.aac")
        try SecureFile.writeAtomically(Data(), to: url)
        XCTAssertEqual(mode(home.appendingPathComponent("issues/audio")), 0o700)
        XCTAssertEqual(mode(home.appendingPathComponent("issues")), 0o700)
    }

    func testExistingParentIsLeftAsItIs() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)
        try SecureFile.writeAtomically(Data(), to: home.appendingPathComponent("erase.generation"))
        XCTAssertEqual(mode(home), 0o755)
    }

    func testCreateDirectoryTightensAnExistingOne() throws {
        let directory = home.appendingPathComponent("vocab")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try SecureFile.createDirectory(at: directory)
        XCTAssertEqual(mode(directory), 0o700)
    }

    func testCreateDirectoryRefusesASymlink() throws {
        let elsewhere = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let link = home.appendingPathComponent("words")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try SecureFile.createDirectory(at: link))
    }

    func testAppendIs0600AndTightensAnExistingFile() throws {
        let url = home.appendingPathComponent("vocab/decisions.jsonl")
        try SecureFile.append(Data("a\n".utf8), to: url)
        XCTAssertEqual(mode(url), 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try SecureFile.append(Data("b\n".utf8), to: url)
        XCTAssertEqual(mode(url), 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "a\nb\n")
    }
}

// MARK: - Lock policy

final class StoreLockTests: StoreKitTestCase {
    func testNestingTwoStoreLocksIsAViolation() throws {
        try StoreLock.withLock(at: files.correctionsLockFile) {
            try StoreLock.withLock(at: files.rulesLockFile) {}
        }
        XCTAssertEqual(violations.count, 1)
        XCTAssertEqual(violations.first?.held, [files.correctionsLockFile.standardizedFileURL.path])
        XCTAssertEqual(violations.first?.requested, files.rulesLockFile.standardizedFileURL.path)
    }

    func testReenteringTheSameLockIsFine() throws {
        let reached = try StoreLock.withLock(at: files.rulesLockFile) {
            try StoreLock.withLock(at: files.rulesLockFile) { true }
        }
        XCTAssertTrue(reached)
        XCTAssertTrue(violations.isEmpty)
    }

    func testSequentialLocksAreFineAndReleasedAfterAThrow() throws {
        struct Boom: Error {}
        XCTAssertThrowsError(try StoreLock.withLock(at: files.rulesLockFile) { throw Boom() })
        XCTAssertTrue(StoreLock.heldOnCurrentThread.isEmpty)
        try StoreLock.withLock(at: files.suggestionsLockFile) {}
        try StoreLock.withLock(at: files.decisionsLockFile) {}
        XCTAssertTrue(violations.isEmpty)
    }

    func testHeldLocksArePerThread() throws {
        let other = expectation(description: "other thread")
        try StoreLock.withLock(at: files.rulesLockFile) {
            Thread.detachNewThread {
                XCTAssertTrue(StoreLock.heldOnCurrentThread.isEmpty)
                other.fulfill()
            }
            wait(for: [other], timeout: 5)
        }
        XCTAssertTrue(violations.isEmpty)
    }
}

// MARK: - Erase generation

final class EraseGenerationTests: StoreKitTestCase {
    func testStartsAtZeroAndCountsPerScope() throws {
        let generation = EraseGeneration(paths: paths)
        XCTAssertEqual(generation.capture(), EraseStamp(history: 0, audio: 0))
        XCTAssertEqual(try generation.bump([.history]), EraseStamp(history: 1, audio: 0))
        XCTAssertEqual(try generation.bump([.audio]), EraseStamp(history: 1, audio: 1))
        XCTAssertEqual(try generation.bump([.history, .audio]), EraseStamp(history: 2, audio: 2))
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 2, audio: 2))
        XCTAssertEqual(mode(files.eraseGenerationFile(.history)), 0o600)
        XCTAssertEqual(files.eraseGenerationFile(.history).lastPathComponent, "erase.history")
        XCTAssertEqual(files.eraseGenerationFile(.audio).lastPathComponent, "erase.audio")
    }

    func testPermitsWriteChecksOnlyTheGivenScopes() throws {
        let generation = EraseGeneration(paths: paths)
        let stamp = generation.capture()
        try generation.bump([.audio])
        XCTAssertTrue(generation.permitsWrite(begunAt: stamp, scopes: [.history]))
        XCTAssertFalse(generation.permitsWrite(begunAt: stamp, scopes: [.audio]))
        XCTAssertFalse(generation.permitsWrite(begunAt: stamp, scopes: [.history, .audio]))
        try generation.bump([.history])
        XCTAssertFalse(generation.permitsWrite(begunAt: stamp, scopes: [.history]))
    }

    func testConcurrentBumpsAreNotLost() {
        let generation = EraseGeneration(paths: paths)
        DispatchQueue.concurrentPerform(iterations: 24) { _ in _ = try? generation.bump([.history]) }
        XCTAssertEqual(generation.current(.history), 24)
        XCTAssertEqual(generation.current(.audio), 0)
    }
}

// MARK: - VersionedStore

final class VersionedStoreTests: StoreKitTestCase {
    private var store: VersionedStore<Candidate> {
        VersionedStore(file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 1, paths: paths)
    }

    private func begun() -> EraseStamp { EraseGeneration(paths: paths).capture() }

    func testMissingFileIsEmptyAndWritable() throws {
        let contents = try store.load()
        XCTAssertTrue(contents.entries.isEmpty)
        XCTAssertFalse(contents.isReadOnly)
        let outcome = try store.update(begunAt: begun()) { $0.append(Candidate(heard: "cube control", meant: "kubectl")) }
        XCTAssertTrue(outcome.didWrite)
        XCTAssertEqual(store.entries(), [Candidate(heard: "cube control", meant: "kubectl")])
        let top = try JSONSerialization.jsonObject(with: Data(contentsOf: files.suggestionsFile)) as? [String: Any]
        XCTAssertEqual(top?["version"] as? Int, 1)
        XCTAssertEqual(mode(files.vocabDirectory), 0o700)
    }

    func testSnakeCaseAndDatesRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try store.update(begunAt: begun()) { $0 = [Candidate(heard: "light switch", meant: "Lightswitch", seenAt: date)] }
        let text = try String(contentsOf: files.suggestionsFile, encoding: .utf8)
        XCTAssertTrue(text.contains("\"seen_at\""))
        XCTAssertEqual(store.entries().first?.seenAt, date)
    }

    func testModeIs0600AfterASecondWrite() throws {
        let previous = umask(0o022)
        defer { umask(previous) }
        try store.update(begunAt: begun()) { $0.append(Candidate(heard: "a", meant: "b")) }
        try store.update(begunAt: begun()) { $0.append(Candidate(heard: "c", meant: "d")) }
        XCTAssertEqual(mode(files.suggestionsFile), 0o600)
    }

    func testUnknownEntriesAndKeysSurviveARoundTrip() throws {
        try write("""
            {"version": 1, "calibration": {"suggest_at": 1.5},
             "entries": [
               {"heard": "cube control", "meant": "kubectl"},
               {"heard": 42},
               "not an object",
               {"heard": "pie torch", "meant": "PyTorch", "future_field": [1, 2]}
             ]}
            """, to: files.suggestionsFile)
        let contents = try store.load()
        XCTAssertEqual(contents.entries.map(\.meant), ["kubectl", "PyTorch"])
        XCTAssertEqual(contents.unknownEntries.count, 2)

        try store.update(begunAt: begun()) { $0.removeAll { $0.meant == "kubectl" } }

        let top = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: files.suggestionsFile)) as? [String: Any])
        XCTAssertEqual((top["calibration"] as? [String: Any])?["suggest_at"] as? Double, 1.5)
        let entries = try XCTUnwrap(top["entries"] as? [Any])
        XCTAssertEqual(entries.count, 3)
        XCTAssertTrue(entries.contains { ($0 as? [String: Any])?["heard"] as? Int == 42 })
        XCTAssertTrue(entries.contains { $0 as? String == "not an object" })
        let reread = try store.load()
        XCTAssertEqual(reread.entries.map(\.meant), ["PyTorch"])
        XCTAssertEqual(reread.unknownEntries.count, 2)
    }

    func testNewerVersionIsReadOnly() throws {
        let text = """
            {"version": 2, "entries": [{"heard": "cube control", "meant": "kubectl"}]}
            """
        try write(text, to: files.suggestionsFile)
        let contents = try store.load()
        XCTAssertTrue(contents.isReadOnly)
        XCTAssertEqual(contents.entries.map(\.meant), ["kubectl"])

        var ran = false
        let outcome = try store.update(begunAt: begun()) { _ in ran = true }
        guard case .readOnly = outcome else { return XCTFail("expected readOnly, got \(outcome)") }
        XCTAssertFalse(ran)
        XCTAssertEqual(try String(contentsOf: files.suggestionsFile, encoding: .utf8), text)
    }

    func testOlderVersionIsRewrittenAtThisVersion() throws {
        try write(#"{"version": 0, "entries": []}"#, to: files.suggestionsFile)
        let newer = VersionedStore<Candidate>(file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 3, paths: paths)
        try newer.update(begunAt: begun()) { $0.append(Candidate(heard: "a", meant: "b")) }
        let top = try JSONSerialization.jsonObject(with: Data(contentsOf: files.suggestionsFile)) as? [String: Any]
        XCTAssertEqual(top?["version"] as? Int, 3)
    }

    func testUnreadableFileIsNeverWrittenOver() throws {
        for text in ["{not json", "[1, 2]", #"{"entries": []}"#, #"{"version": true, "entries": []}"#, #"{"version": 1, "entries": 7}"#] {
            try write(text, to: files.suggestionsFile)
            XCTAssertThrowsError(try store.load(), text)
            XCTAssertThrowsError(try store.update(begunAt: begun()) { $0 = [] }, text) { error in
                XCTAssertTrue(error is UnreadableStoreError, text)
            }
            XCTAssertEqual(try String(contentsOf: files.suggestionsFile, encoding: .utf8), text)
            XCTAssertTrue(store.entries().isEmpty)
        }
    }

    func testAThrowingBodyWritesNothing() throws {
        struct Boom: Error {}
        try store.update(begunAt: begun()) { $0.append(Candidate(heard: "a", meant: "b")) }
        let before = try Data(contentsOf: files.suggestionsFile)
        XCTAssertThrowsError(try store.update(begunAt: begun()) { entries -> Void in
            entries = []
            throw Boom()
        })
        XCTAssertEqual(try Data(contentsOf: files.suggestionsFile), before)
    }

    /// FR-7.3: an erase between a read and its write drops the write.
    func testEraseBetweenReadAndWriteDropsTheWrite() throws {
        let generationAtRead = begun()
        // ... the miner reads a session here; meanwhile history is cleared:
        try SessionHistory(paths: paths, limit: nil).clear()
        var ran = false
        let outcome = try store.update(begunAt: generationAtRead) { entries -> Void in
            ran = true
            entries.append(Candidate(heard: "cube control", meant: "kubectl"))
        }
        guard case .droppedAfterErase = outcome else { return XCTFail("expected droppedAfterErase, got \(outcome)") }
        XCTAssertFalse(ran)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.suggestionsFile.path))
        XCTAssertTrue(try store.update(begunAt: begun()) { _ in }.didWrite)
        XCTAssertTrue(violations.isEmpty)
    }

    func testConcurrentUpdatesAreSerialized() {
        DispatchQueue.concurrentPerform(iterations: 20) { index in
            _ = try? store.update(begunAt: EraseStamp()) { $0.append(Candidate(heard: "h\(index)", meant: "m\(index)")) }
        }
        XCTAssertEqual(store.entries().count, 20)
    }
}

// MARK: - JSONLLog

final class JSONLLogTests: StoreKitTestCase {
    private struct Event: Codable, Equatable {
        var action: String
        var candidate: String
    }

    private var log: JSONLLog<Event> {
        JSONLLog(file: files.decisionsLog, lockFile: files.decisionsLockFile, paths: paths)
    }

    func testAppendAndRead() throws {
        try log.append(Event(action: "accept", candidate: "kubectl"), begunAt: EraseStamp())
        try log.append(Event(action: "dismiss", candidate: "PyTorch"), begunAt: EraseStamp())
        XCTAssertEqual(log.entries().map(\.action), ["accept", "dismiss"])
        let text = try String(contentsOf: files.decisionsLog, encoding: .utf8)
        XCTAssertEqual(text.split(separator: "\n").count, 2)
        XCTAssertTrue(text.hasSuffix("\n"))
        XCTAssertEqual(mode(files.decisionsLog), 0o600)
    }

    func testMissingLogIsEmpty() throws {
        let contents = try log.read()
        XCTAssertEqual(contents.lineCount, 0)
        XCTAssertTrue(contents.entries.isEmpty)
    }

    func testUnknownLinesAreKeptThroughAppendAndRotation() throws {
        try write("""
            {"action":"accept","candidate":"kubectl"}
            {"kind":"future_event","schema":9}
            not json at all

            """, to: files.decisionsLog)
        try log.append(Event(action: "later", candidate: "PyTorch"), begunAt: EraseStamp())
        var contents = try log.read()
        XCTAssertEqual(contents.entries.map(\.action), ["accept", "later"])
        XCTAssertEqual(contents.unknownLines, [#"{"kind":"future_event","schema":9}"#, "not json at all"])

        XCTAssertEqual(try log.rotate(keepingNewest: 3), 1)
        contents = try log.read()
        XCTAssertEqual(contents.lineCount, 3)
        XCTAssertEqual(contents.entries.map(\.action), ["later"])
        XCTAssertEqual(contents.unknownLines, [#"{"kind":"future_event","schema":9}"#, "not json at all"])
    }

    func testRotationKeepsTheNewestLinesAndIs0600() throws {
        let previous = umask(0o022)
        defer { umask(previous) }
        for index in 0..<10 { try log.append(Event(action: "accept", candidate: "c\(index)"), begunAt: EraseStamp()) }
        XCTAssertEqual(try log.rotate(keepingNewest: 4), 6)
        XCTAssertEqual(log.entries().map(\.candidate), ["c6", "c7", "c8", "c9"])
        XCTAssertEqual(mode(files.decisionsLog), 0o600)
        XCTAssertEqual(try log.rotate(keepingNewest: 4), 0)
    }

    func testAppendWithMaxLinesRotatesInTheSameLockScope() throws {
        for index in 0..<5 { try log.append(Event(action: "accept", candidate: "c\(index)"), begunAt: EraseStamp(), maxLines: 3) }
        XCTAssertEqual(log.entries().map(\.candidate), ["c2", "c3", "c4"])
        XCTAssertTrue(violations.isEmpty)
    }

    func testATornLastLineIsKeptAndNotGluedOnto() throws {
        try write(#"{"action":"accept","candidate":"kubectl"}"# + "\n" + #"{"action":"acc"#, to: files.decisionsLog)
        try log.append(Event(action: "dismiss", candidate: "PyTorch"), begunAt: EraseStamp())
        let contents = try log.read()
        XCTAssertEqual(contents.entries.map(\.action), ["accept", "dismiss"])
        XCTAssertEqual(contents.unknownLines, [#"{"action":"acc"#])
    }

    func testEraseDropsAnAppendThatBeganBefore() throws {
        let begunAt = EraseGeneration(paths: paths).capture()
        try log.append(Event(action: "accept", candidate: "kubectl"), begunAt: begunAt)
        PrivateDataEraser(paths: paths).erase(.historyCleared)
        let outcome = try log.append(Event(action: "dismiss", candidate: "PyTorch"), begunAt: begunAt)
        XCTAssertFalse(outcome.didWrite)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.decisionsLog.path))
    }

    func testConcurrentAppendsAreAllKept() {
        DispatchQueue.concurrentPerform(iterations: 30) { index in
            _ = try? log.append(Event(action: "accept", candidate: "c\(index)"), begunAt: EraseStamp())
        }
        XCTAssertEqual(log.entries().count, 30)
    }
}

// MARK: - PrivateDataEraser and its hooks

final class PrivateDataEraserTests: StoreKitTestCase {
    /// Lays out one synthetic file for every store, plus each lock file.
    private func populate() throws {
        for url in [
            files.suggestionsFile, files.rulesFile, files.ruleStatsFile, files.decisionsLog, files.correctionsLog,
            files.wordsDirectory.appendingPathComponent("\(UUID().uuidString).json"),
            files.issuesFile, files.issuesAudioDirectory.appendingPathComponent("\(UUID().uuidString).aac"),
            files.suggestionsLockFile, files.rulesLockFile, files.wordsLockFile, files.issuesLockFile,
        ] {
            try write("synthetic", to: url)
        }
        // A staging file a crash left behind.
        try write("synthetic", to: SecureFile.temporaryURL(for: files.suggestionsFile))
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func audioFiles() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: files.issuesAudioDirectory.path)) ?? []
    }

    func testHistoryClearedErasesDerivedDataButKeepsRulesAndLocks() throws {
        try populate()
        let result = PrivateDataEraser(paths: paths).erase(.historyCleared)
        XCTAssertEqual(result.generation, EraseStamp(history: 1, audio: 1))
        for gone in [files.suggestionsFile, files.ruleStatsFile, files.decisionsLog, files.correctionsLog, files.issuesFile, files.issuesAudioDirectory] {
            XCTAssertFalse(exists(gone), gone.lastPathComponent)
        }
        func nonLocks(_ directory: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasSuffix(".lock") }.sorted()
        }
        XCTAssertEqual(try nonLocks(files.wordsDirectory), [])
        XCTAssertEqual(try nonLocks(files.issuesDirectory), [])
        XCTAssertEqual(try nonLocks(files.vocabDirectory), ["rules.json"])
        // Lock files are never deleted (another process may hold one).
        for lock in [files.suggestionsLockFile, files.rulesLockFile, files.wordsLockFile, files.issuesLockFile] {
            XCTAssertTrue(exists(lock), lock.lastPathComponent)
        }
        XCTAssertTrue(violations.isEmpty)
    }

    func testRecordingsDeletedErasesOnlyIssueAudio() throws {
        try populate()
        PrivateDataEraser(paths: paths).erase(.recordingsDeleted)
        XCTAssertTrue(audioFiles().isEmpty)
        for kept in [files.suggestionsFile, files.issuesFile, files.decisionsLog, files.rulesFile] {
            XCTAssertTrue(exists(kept), kept.lastPathComponent)
        }
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 0, audio: 1))
    }

    func testEveryCallBumpsEvenWithNothingToErase() {
        let eraser = PrivateDataEraser(paths: paths)
        XCTAssertFalse(eraser.hasData(for: .historyCleared))
        eraser.erase(.historyCleared)
        eraser.erase(.recordingsDeleted)
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 1, audio: 2))
        // Nothing to delete doesn't create the store directories.
        XCTAssertFalse(exists(files.vocabDirectory))
        XCTAssertFalse(exists(files.issuesDirectory))
    }

    func testASymlinkedDirectoryIsRemovedNotFollowed() throws {
        let outside = home.appendingPathComponent("outside")
        try write("keep me", to: outside.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(at: files.wordsDirectory, withDestinationURL: outside)
        PrivateDataEraser(paths: paths).erase(.historyCleared)
        XCTAssertFalse(SecureFile.isSymlink(files.wordsDirectory))
        XCTAssertTrue(exists(outside.appendingPathComponent("a.txt")))
    }

    func testSessionHistoryClearRunsTheEraser() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(SessionEntry(transcript: "synthetic", mode: "Raw", model: "base.en"))
        try populate()
        try history.clear()
        XCTAssertTrue(try history.entries().isEmpty)
        XCTAssertFalse(exists(files.suggestionsFile))
        XCTAssertFalse(exists(files.issuesFile))
        XCTAssertTrue(audioFiles().isEmpty)
        XCTAssertTrue(exists(files.rulesFile))
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: files.wordsDirectory.path)) ?? []).isEmpty)
        // Words sidecars are written and deleted inside the history lock (`WordsStore`).
        XCTAssertEqual(files.wordsLockFile, paths.sessionsLockFile)
        // One erase: the history clear covers issue audio itself.
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 1, audio: 1))
        XCTAssertTrue(violations.isEmpty)
    }

    func testRecordingsDeleteAllRunsTheEraser() throws {
        try populate()
        RecordingStore(paths: paths).deleteAll()
        XCTAssertTrue(audioFiles().isEmpty)
        XCTAssertTrue(exists(files.suggestionsFile))
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 0, audio: 1))
        XCTAssertTrue(violations.isEmpty)
    }

    func testSweepOffErasesIssueAudio() throws {
        try populate()
        RecordingStore(paths: paths).sweep(retention: .off, sessions: [:])
        XCTAssertTrue(audioFiles().isEmpty)
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 0, audio: 1))
    }

    func testSweepOffWithNothingToDeleteDoesNotBump() {
        let store = RecordingStore(paths: paths)
        store.sweep(retention: .off, sessions: [:])
        store.sweep(retention: .off, sessions: [:])
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp())
    }

    func testSweepWithRecordingsOnKeepsIssueAudio() throws {
        try populate()
        for retention in [RecordingRetention.sevenDays, .thirtyDays, .forever, RecordingRetention(rawValue: "90d")] {
            RecordingStore(paths: paths).sweep(retention: retention, sessions: [:])
        }
        RecordingStore(paths: paths).sweep(retention: nil, sessions: [:])
        XCTAssertEqual(audioFiles().count, 1)
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp())
    }

    /// The flag-time audio copy pattern: capture, copy, commit under the
    /// issues lock only if no erase ran since.
    func testEraseBetweenAFlagReadAndItsCopyDropsTheCopy() throws {
        let generation = EraseGeneration(paths: paths)
        let begunAt = generation.capture()
        // ... the flag reads recordings/<id>.aac here; meanwhile recordings are deleted:
        RecordingStore(paths: paths).deleteAll()
        let destination = files.issuesAudioDirectory.appendingPathComponent("\(UUID().uuidString).aac")
        let copied = try StoreLock.withLock(at: files.issuesLockFile) { () -> Bool in
            guard generation.permitsWrite(begunAt: begunAt, scopes: [.history, .audio]) else { return false }
            try SecureFile.writeAtomically(Data("synthetic".utf8), to: destination)
            return true
        }
        XCTAssertFalse(copied)
        XCTAssertTrue(audioFiles().isEmpty)
    }

    /// Review R2-B1: with recordings off, every `vox record` sweeps. 50 no-op
    /// sweeps while a miner batch is in flight must not drop its write.
    func testFiftyNoOpSweepsOffDoNotDropAnInFlightWrite() throws {
        let store = VersionedStore<Candidate>(file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 1, paths: paths)
        let log = JSONLLog<Candidate>(file: files.correctionsLog, lockFile: files.correctionsLockFile, paths: paths)
        let audioCopy = EraseGeneration(paths: paths)
        let begunAt = EraseGeneration(paths: paths).capture()
        let recordings = RecordingStore(paths: paths)
        for _ in 0..<50 { recordings.sweep(retention: .off, sessions: [:]) }
        XCTAssertTrue(try store.update(begunAt: begunAt) { $0.append(Candidate(heard: "cube control", meant: "kubectl")) }.didWrite)
        XCTAssertTrue(try log.append(Candidate(heard: "pie torch", meant: "PyTorch"), begunAt: begunAt).didWrite)
        XCTAssertTrue(audioCopy.permitsWrite(begunAt: begunAt, scopes: [.history, .audio]))
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp())
    }

    /// Deleting kept audio bumps only the audio scope: a history-derived
    /// write that began before it still commits, but an audio copy doesn't.
    func testDeletingRecordingsDoesNotDropAHistoryWrite() throws {
        let store = VersionedStore<Candidate>(file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 1, paths: paths)
        let begunAt = EraseGeneration(paths: paths).capture()
        try write("synthetic", to: files.issuesAudioDirectory.appendingPathComponent("\(UUID().uuidString).aac"))
        RecordingStore(paths: paths).deleteAll()
        RecordingStore(paths: paths).sweep(retention: .off, sessions: [:])
        XCTAssertTrue(try store.update(begunAt: begunAt) { $0.append(Candidate(heard: "a", meant: "b")) }.didWrite)
        XCTAssertFalse(EraseGeneration(paths: paths).permitsWrite(begunAt: begunAt, scopes: [.history, .audio]))
    }

    /// A sweep that does delete recordings is a real erase of audio.
    func testSweepOffThatDeletesRecordingsBumpsAudio() throws {
        let recordings = RecordingStore(paths: paths)
        let source = home.appendingPathComponent("synthetic.aac")
        try write("synthetic", to: source)
        try recordings.importFile(at: source, id: UUID())
        let result = recordings.sweep(retention: .off, sessions: [:])
        XCTAssertEqual(result.expired, 1)
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 0, audio: 1))
    }

    /// Review R2-S1: the eraser runs after `SessionHistory.clear` releases
    /// `sessions.lock`, so no store lock is taken while the history lock is
    /// held (the nesting assertion would fire otherwise).
    func testClearRunsTheEraserOutsideTheHistoryLock() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(SessionEntry(transcript: "synthetic", mode: "Raw", model: "base.en"))
        try populate()
        try history.clear()
        RecordingStore(paths: paths).deleteAll()
        RecordingStore(paths: paths).sweep(retention: .off, sessions: [:])
        XCTAssertTrue(violations.isEmpty, "\(violations)")
        XCTAssertTrue(StoreLock.heldOnCurrentThread.isEmpty)
    }

    /// The eraser itself, called while a store lock is held, is reported:
    /// that is the nesting the policy forbids.
    func testErasingWhileHoldingAStoreLockIsAViolation() throws {
        try populate()
        _ = try StoreLock.withLock(at: files.rulesLockFile) {
            PrivateDataEraser(paths: paths).erase(.historyCleared)
        }
        XCTAssertFalse(violations.isEmpty)
    }
}
