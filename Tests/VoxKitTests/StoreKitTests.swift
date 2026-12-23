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

    func testAnOverCapAppendRotatesToEightyPercentInTheSameLockScope() throws {
        let capped = JSONLLog<Event>(file: files.decisionsLog, lockFile: files.decisionsLockFile, paths: paths, maxLines: 10)
        XCTAssertEqual(capped.rotationTarget, 8)
        for index in 0..<10 { try capped.append(Event(action: "accept", candidate: "c\(index)"), begunAt: EraseStamp()) }
        XCTAssertEqual(capped.entries().count, 10)
        try capped.append(Event(action: "accept", candidate: "c10"), begunAt: EraseStamp())
        XCTAssertEqual(capped.entries().map(\.candidate), (3...10).map { "c\($0)" })
        // At 8 lines, the next two appends don't rewrite: no rotation until past the cap again.
        try capped.append(Event(action: "accept", candidate: "c11"), begunAt: EraseStamp())
        XCTAssertEqual(capped.entries().count, 9)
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
        try PrivateDataEraser(paths: paths).erase(.historyCleared)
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
            files.issuesFile, files.issuesAudioDirectory.appendingPathComponent("\(UUID().uuidString).aac"),
            files.suggestionsLockFile, files.rulesLockFile, files.issuesLockFile,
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
        let result = try PrivateDataEraser(paths: paths).erase(.historyCleared)
        XCTAssertEqual(result.generation, EraseStamp(history: 1, audio: 1))
        for gone in [files.suggestionsFile, files.ruleStatsFile, files.decisionsLog, files.correctionsLog, files.issuesFile, files.issuesAudioDirectory] {
            XCTAssertFalse(exists(gone), gone.lastPathComponent)
        }
        func nonLocks(_ directory: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasSuffix(".lock") }.sorted()
        }
        XCTAssertEqual(try nonLocks(files.issuesDirectory), [])
        XCTAssertEqual(try nonLocks(files.vocabDirectory), ["rules.json"])
        // Lock files are never deleted (another process may hold one).
        for lock in [files.suggestionsLockFile, files.rulesLockFile, files.issuesLockFile] {
            XCTAssertTrue(exists(lock), lock.lastPathComponent)
        }
        XCTAssertTrue(violations.isEmpty)
    }

    func testRecordingsDeletedErasesOnlyIssueAudio() throws {
        try populate()
        try PrivateDataEraser(paths: paths).erase(.recordingsDeleted)
        XCTAssertTrue(audioFiles().isEmpty)
        for kept in [files.suggestionsFile, files.issuesFile, files.decisionsLog, files.rulesFile] {
            XCTAssertTrue(exists(kept), kept.lastPathComponent)
        }
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 0, audio: 1))
    }

    func testEveryCallBumpsEvenWithNothingToErase() throws {
        let eraser = PrivateDataEraser(paths: paths)
        XCTAssertFalse(eraser.hasData(for: .historyCleared))
        try eraser.erase(.historyCleared)
        try eraser.erase(.recordingsDeleted)
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 1, audio: 2))
        // Nothing to delete doesn't create the store directories.
        XCTAssertFalse(exists(files.vocabDirectory))
        XCTAssertFalse(exists(files.issuesDirectory))
    }

    func testASymlinkedDirectoryIsRemovedNotFollowed() throws {
        let outside = home.appendingPathComponent("outside")
        try write("keep me", to: outside.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(at: files.issuesDirectory, withDestinationURL: outside)
        try PrivateDataEraser(paths: paths).erase(.historyCleared)
        XCTAssertFalse(SecureFile.isSymlink(files.issuesDirectory))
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
            try PrivateDataEraser(paths: paths).erase(.historyCleared)
        }
        XCTAssertFalse(violations.isEmpty)
    }
}

// MARK: - Adversarial review fixes (#66)

private struct Rule: Codable, Equatable, Identifiable {
    var id: String
    var heard: String
    var note: String?
}

final class StoreKitHardeningTests: StoreKitTestCase {
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private var suggestions: VersionedStore<Candidate> {
        VersionedStore(file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 1, paths: paths)
    }
    private var eraser: PrivateDataEraser { PrivateDataEraser(paths: paths) }

    // 1. Crash safety and surfaced failures

    /// A crash between `clear()` emptying history and the eraser finishing
    /// leaves the marker. Store writes don't retry it (so they're never
    /// dropped by a retry they triggered); the next sweep after the grace
    /// period finishes it, with a full erase and a bump.
    func testAnInterruptedEraseIsFinishedByASweepNotByAWrite() throws {
        try write("{\"version\":1,\"entries\":[]}", to: files.suggestionsFile)
        try write("synthetic\n", to: files.correctionsLog)
        let now = Date()
        _ = try eraser.markPending(.historyCleared, now: now)  // ...and then the process dies.
        XCTAssertEqual(eraser.pendingMarkers().map(\.trigger), [.historyCleared])

        XCTAssertTrue(try suggestions.update(begunAt: EraseGeneration(paths: paths).capture()) { _ in }.didWrite)
        XCTAssertEqual(eraser.pendingMarkers().count, 1)
        // Within the grace period the erase may still be running in its own process.
        RecordingStore(paths: paths).sweep(retention: .forever, sessions: [:], now: now.addingTimeInterval(10))
        XCTAssertTrue(exists(files.correctionsLog))

        RecordingStore(paths: paths).sweep(retention: .forever, sessions: [:], now: now.addingTimeInterval(PrivateDataEraser.freshGrace + 1))
        XCTAssertFalse(exists(files.suggestionsFile))
        XCTAssertFalse(exists(files.correctionsLog))
        XCTAssertTrue(eraser.pendingMarkers().isEmpty)
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), EraseStamp(history: 1, audio: 1))
        XCTAssertTrue(violations.isEmpty)
    }

    func testAnInterruptedEraseIsFinishedByTheNextRecordingsSweep() throws {
        try write("synthetic", to: files.issuesAudioDirectory.appendingPathComponent("\(UUID().uuidString).aac"))
        _ = try eraser.markPending(.recordingsDeleted)
        RecordingStore(paths: paths).sweep(retention: .forever, sessions: [:], now: Date().addingTimeInterval(PrivateDataEraser.freshGrace + 1))
        XCTAssertFalse(eraser.hasData(for: .recordingsDeleted))
        XCTAssertTrue(eraser.pendingMarkers().isEmpty)
    }

    func testAFinishedClearLeavesNoMarker() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(SessionEntry(transcript: "synthetic", mode: "Raw", model: "base.en"))
        try history.clear()
        RecordingStore(paths: paths).deleteAll()
        XCTAssertTrue(eraser.pendingMarkers().isEmpty)
        XCTAssertFalse((try FileManager.default.contentsOfDirectory(atPath: home.path)).contains { $0.hasPrefix("erase.pending.") })
    }

    func testAnEraseRemovesOnlyItsOwnMarker() throws {
        let mine = try eraser.markPending(.historyCleared)
        let theirs = try eraser.markPending(.historyCleared)
        try eraser.erase(.historyCleared, markers: [mine])
        XCTAssertEqual(eraser.pendingMarkers(), [theirs])
    }

    /// The counter can't be written: everything is still deleted, the
    /// marker stays, the error surfaces. A write stamped before the counter
    /// broke is dropped; one stamped since goes through.
    func testAFailedBumpThrowsKeepsTheMarkerAndDoesNotBlockLaterWrites() throws {
        try write("synthetic", to: files.suggestionsFile)
        let before = EraseGeneration(paths: paths).capture()
        // A non-empty directory where the counter file goes: rename fails, and it reads as unreadable.
        try write("x", to: files.eraseGenerationFile(.history).appendingPathComponent("block"))
        let marker = try eraser.markPending(.historyCleared)
        XCTAssertThrowsError(try eraser.erase(.historyCleared, markers: [marker])) { error in
            XCTAssertEqual((error as? EraseIncompleteError)?.trigger, .historyCleared)
        }
        XCTAssertFalse(exists(files.suggestionsFile))
        XCTAssertEqual(eraser.pendingMarkers(), [marker])
        let state = eraser.state(of: marker)
        XCTAssertFalse(state.bumped)
        XCTAssertEqual(state.remaining, [])
        XCTAssertEqual(state.attempts, 1)
        XCTAssertFalse(try suggestions.update(begunAt: before) { $0.append(Candidate(heard: "a", meant: "b")) }.didWrite)
        let since = EraseGeneration(paths: paths).capture()
        XCTAssertEqual(since.history, EraseGeneration.unreadable)
        XCTAssertTrue(try suggestions.update(begunAt: since) { $0.append(Candidate(heard: "a", meant: "b")) }.didWrite)
    }

    func testClearSurfacesAFailedEraseAfterClearingHistory() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(SessionEntry(transcript: "synthetic", mode: "Raw", model: "base.en"))
        try write("x", to: files.eraseGenerationFile(.history).appendingPathComponent("block"))
        XCTAssertThrowsError(try history.clear()) { XCTAssertTrue($0 is EraseIncompleteError) }
        XCTAssertTrue(try history.entries().isEmpty)
        XCTAssertEqual(eraser.pendingMarkers().map(\.trigger), [.historyCleared])
    }

    func testDeleteAllRecordsAFailedErase() throws {
        try write("x", to: files.eraseGenerationFile(.audio).appendingPathComponent("block"))
        let store = RecordingStore(paths: paths)
        store.deleteAll()
        XCTAssertTrue(store.lastEraseError is EraseIncompleteError)
        XCTAssertEqual(eraser.pendingMarkers().map(\.trigger), [.recordingsDeleted])
    }

    func testAnUnreadableCounterDropsOlderStampsButNotNewerOnes() throws {
        let generation = EraseGeneration(paths: paths)
        let old = generation.capture()
        try write("garbage", to: files.eraseGenerationFile(.history))
        let stamp = generation.capture()
        XCTAssertEqual(stamp.history, EraseGeneration.unreadable)
        XCTAssertFalse(generation.permitsWrite(begunAt: old, scopes: [.history]))
        XCTAssertTrue(generation.permitsWrite(begunAt: stamp, scopes: [.history]))
        XCTAssertEqual(try generation.bump([.history]).history, 1)
        XCTAssertFalse(generation.permitsWrite(begunAt: stamp, scopes: [.history]))
    }

    // 1b. Bounded retries (re-review of 6df1152)

    /// An issue folder Vox can't empty (read-only, non-empty): a lasting failure.
    private func makeStuckItem() throws -> URL {
        let stuck = files.issuesDirectory.appendingPathComponent("stuck")
        try write("synthetic", to: stuck.appendingPathComponent("a.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuck.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stuck.path) }
        return stuck
    }

    func testALastingFailureNeitherBlocksNorDropsStoreWrites() throws {
        _ = try makeStuckItem()
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(SessionEntry(transcript: "synthetic", mode: "Raw", model: "base.en"))
        XCTAssertThrowsError(try history.clear())
        let generation = EraseGeneration(paths: paths).capture()
        for index in 0..<3 {
            let stamp = EraseGeneration(paths: paths).capture()
            XCTAssertTrue(try suggestions.update(begunAt: stamp) { $0.append(Candidate(heard: "h\(index)", meant: "m\(index)")) }.didWrite)
        }
        XCTAssertEqual(suggestions.entries().count, 3)
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), generation)
    }

    func testRetriesBackOffRedoOnlyWhatFailedThenGiveUp() throws {
        _ = try makeStuckItem()
        let t0 = Date()
        let marker = try eraser.markPending(.historyCleared, now: t0)
        XCTAssertThrowsError(try eraser.erase(.historyCleared, markers: [marker], now: t0))
        let afterFirst = EraseGeneration(paths: paths).capture()
        XCTAssertEqual(eraser.state(of: marker).remaining, ["issues/stuck"])
        XCTAssertTrue(eraser.state(of: marker).bumped)

        // Data saved after the clear: a retry must not delete it.
        try suggestions.update(begunAt: afterFirst) { $0.append(Candidate(heard: "new", meant: "data")) }
        try write("synthetic", to: files.issuesFile)

        // Not due yet.
        XCTAssertEqual(try eraser.resumePending(now: t0.addingTimeInterval(30)), [])
        XCTAssertEqual(eraser.state(of: marker).attempts, 1)

        var now = t0
        for (index, delay) in PrivateDataEraser.retryDelays.enumerated() {
            now = now.addingTimeInterval(delay + 1)
            XCTAssertThrowsError(try eraser.resumePending(now: now))
            XCTAssertEqual(eraser.state(of: marker).attempts, index + 2)
        }
        let state = eraser.state(of: marker)
        XCTAssertTrue(state.gaveUp)
        XCTAssertEqual(state.attempts, PrivateDataEraser.maxAttempts)
        // Retries never bumped again or touched data saved since.
        XCTAssertEqual(EraseGeneration(paths: paths).capture(), afterFirst)
        XCTAssertEqual(suggestions.entries().map(\.heard), ["new"])
        XCTAssertTrue(exists(files.issuesFile))

        // Given up: no more attempts, and it's reported.
        XCTAssertEqual(try eraser.resumePending(now: now.addingTimeInterval(86_400)), [])
        XCTAssertEqual(eraser.state(of: marker).attempts, PrivateDataEraser.maxAttempts)
        XCTAssertEqual(eraser.persistentFailures().map(\.remaining), [["issues/stuck"]])
        XCTAssertEqual(eraser.persistentFailures().first?.trigger, .historyCleared)
    }

    func testTryAgainAfterTheCauseIsFixedFinishesTheErase() throws {
        let stuck = try makeStuckItem()
        let marker = try eraser.markPending(.historyCleared)
        XCTAssertThrowsError(try eraser.erase(.historyCleared, markers: [marker]))
        eraser.updateState(of: marker) { $0.gaveUp = true; $0.attempts = PrivateDataEraser.maxAttempts }
        XCTAssertEqual(eraser.persistentFailures().count, 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stuck.path)
        XCTAssertEqual(try eraser.retryAbandoned(), [.historyCleared])
        XCTAssertFalse(exists(stuck))
        XCTAssertTrue(eraser.pendingMarkers().isEmpty)
        XCTAssertTrue(eraser.persistentFailures().isEmpty)
    }

    /// After a failed bump, a retry only bumps (nothing was left to delete).
    func testARetryAfterAFailedBumpOnlyBumps() throws {
        let counter = files.eraseGenerationFile(.history)
        try write("x", to: counter.appendingPathComponent("block"))
        let t0 = Date()
        let marker = try eraser.markPending(.historyCleared, now: t0)
        XCTAssertThrowsError(try eraser.erase(.historyCleared, markers: [marker], now: t0))
        try FileManager.default.removeItem(at: counter)
        try write("synthetic", to: files.suggestionsFile)  // saved since: must survive
        XCTAssertEqual(try eraser.resumePending(now: t0.addingTimeInterval(PrivateDataEraser.retryDelays[0] + 1)), [.historyCleared])
        XCTAssertEqual(EraseGeneration(paths: paths).current(.history), 1)
        XCTAssertTrue(exists(files.suggestionsFile))
        XCTAssertTrue(eraser.pendingMarkers().isEmpty)
    }

    /// A recordings-off sweep that fails has no marker of its own: it writes one.
    func testAFailedSweepOffEraseIsRetriedLater() throws {
        let audio = files.issuesAudioDirectory
        try write("synthetic", to: audio.appendingPathComponent("stuck/a.aac"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: audio.appendingPathComponent("stuck").path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: audio.appendingPathComponent("stuck").path) }
        let store = RecordingStore(paths: paths)
        store.sweep(retention: .off, sessions: [:])
        XCTAssertNotNil(store.lastEraseError)
        XCTAssertEqual(eraser.pendingMarkers().map(\.trigger), [.recordingsDeleted])
        XCTAssertEqual(eraser.state(of: eraser.pendingMarkers()[0]).remaining, ["issues/audio/stuck"])
    }

    /// Re-review minor: a clear whose history write fails leaves no marker,
    /// so nothing derived is erased later while history is intact.
    func testAFailedClearLeavesNoMarker() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        try history.append(SessionEntry(transcript: "synthetic", mode: "Raw", model: "base.en"))
        try write("synthetic", to: files.suggestionsFile)
        // Make sessions.json unreplaceable: a non-empty directory in its place.
        try FileManager.default.removeItem(at: paths.sessionsFile)
        try write("x", to: paths.sessionsFile.appendingPathComponent("block"))
        XCTAssertThrowsError(try history.clear())
        XCTAssertTrue(eraser.pendingMarkers().isEmpty)
        // The marker went without taking erase.lock inside sessions.lock.
        XCTAssertTrue(violations.isEmpty, "\(violations)")
        RecordingStore(paths: paths).sweep(retention: .forever, sessions: [:], now: Date().addingTimeInterval(86_400))
        XCTAssertTrue(exists(files.suggestionsFile))
    }

    // 2. Symbolic links

    func testAppendRefusesASymlinkedLogAndLeavesItsTargetAlone() throws {
        let outside = home.appendingPathComponent("outside.txt")
        try write("keep\n", to: outside)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outside.path)
        try SecureFile.createDirectory(at: files.vocabDirectory)
        try FileManager.default.createSymbolicLink(at: files.correctionsLog, withDestinationURL: outside)
        let log = JSONLLog<Candidate>(file: files.correctionsLog, lockFile: files.correctionsLockFile, paths: paths)
        XCTAssertThrowsError(try log.append(Candidate(heard: "a", meant: "b"), begunAt: EraseStamp()))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep\n")
        XCTAssertEqual(mode(outside), 0o644)
    }

    func testStoreWritesRefuseASymlinkedStoreDirectory() throws {
        let outside = home.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: files.vocabDirectory, withDestinationURL: outside)
        XCTAssertThrowsError(try suggestions.update(begunAt: EraseStamp()) { $0.append(Candidate(heard: "a", meant: "b")) })
        let log = JSONLLog<Candidate>(file: files.decisionsLog, lockFile: files.decisionsLockFile, paths: paths)
        XCTAssertThrowsError(try log.append(Candidate(heard: "a", meant: "b"), begunAt: EraseStamp()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    func testStoreLockRefusesASymlinkedLockFile() throws {
        let outside = home.appendingPathComponent("outside.lock")
        try write("", to: outside)
        try SecureFile.createDirectory(at: files.vocabDirectory)
        try FileManager.default.createSymbolicLink(at: files.rulesLockFile, withDestinationURL: outside)
        XCTAssertThrowsError(try StoreLock.withLock(at: files.rulesLockFile) {})
    }

    /// Devin: with `issues` linked elsewhere, clearing recordings must not
    /// delete that folder's `audio/` contents.
    func testTheEraserNeverDeletesThroughALinkedParentDirectory() throws {
        let outside = home.appendingPathComponent("project")
        let memo = outside.appendingPathComponent("audio/memo.aac")
        let notes = outside.appendingPathComponent("suggestions.json")
        try write("not Vox's", to: memo)
        try write("not Vox's", to: notes)
        try FileManager.default.createSymbolicLink(at: files.issuesDirectory, withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: files.vocabDirectory, withDestinationURL: outside)
        try eraser.erase(.recordingsDeleted)
        XCTAssertTrue(exists(memo))
        try eraser.erase(.historyCleared)
        XCTAssertTrue(exists(notes))
        XCTAssertTrue(exists(memo))
    }

    func testFirstSymlinkTrustsTheRootItself() throws {
        let real = home.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real.appendingPathComponent("vocab"), withIntermediateDirectories: true)
        let linkedRoot = home.appendingPathComponent("linked-home")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: real)
        XCTAssertNil(SecureFile.firstSymlink(below: linkedRoot, to: linkedRoot.appendingPathComponent("vocab/x.json")))
        try FileManager.default.createSymbolicLink(at: real.appendingPathComponent("issues"), withDestinationURL: real)
        XCTAssertEqual(
            SecureFile.firstSymlink(below: linkedRoot, to: linkedRoot.appendingPathComponent("issues/audio"))?.lastPathComponent, "issues")
    }

    // 3. Unknown fields of known entries

    func testUnknownFieldsOfAnIdentifiableEntrySurviveARewrite() throws {
        let rules = VersionedStore<Rule>(file: files.rulesFile, lockFile: files.rulesLockFile, version: 1, paths: paths)
        try write("""
            {"version":1,"entries":[
              {"id":"a","heard":"cube control","note":"x","new_field":"keep me","weights":{"p":0.5}},
              {"id":"b","heard":"pie torch"}]}
            """, to: files.rulesFile)
        try rules.update(begunAt: EraseStamp()) { entries in
            entries[0].heard = "cube ctl"
            entries[0].note = nil  // a known field cleared: must not come back
            entries.reverse()
        }
        let top = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: files.rulesFile)) as? [String: Any])
        let entries = try XCTUnwrap(top["entries"] as? [[String: Any]])
        let a = try XCTUnwrap(entries.first { $0["id"] as? String == "a" })
        XCTAssertEqual(a["heard"] as? String, "cube ctl")
        XCTAssertEqual(a["new_field"] as? String, "keep me")
        XCTAssertEqual((a["weights"] as? [String: Any])?["p"] as? Double, 0.5)
        XCTAssertNil(a["note"])
        XCTAssertEqual(entries.first { $0["id"] as? String == "b" }?.count, 2)
    }

    /// Documented: without `Identifiable`, a new field needs a version bump.
    func testANonIdentifiableEntryDoesNotCarryUnknownFields() throws {
        try write(#"{"version":1,"entries":[{"heard":"a","meant":"b","new_field":1}]}"#, to: files.suggestionsFile)
        try suggestions.update(begunAt: EraseStamp()) { _ in }
        XCTAssertFalse(try String(contentsOf: files.suggestionsFile, encoding: .utf8).contains("new_field"))
    }

    // 4. Logs are bounded by default

    func testLogsHaveADefaultCap() {
        let log = JSONLLog<Candidate>(file: files.decisionsLog, lockFile: files.decisionsLockFile, paths: paths)
        XCTAssertEqual(log.maxLines, 2_000)
        XCTAssertEqual(log.rotationTarget, 1_600)
        XCTAssertEqual(JSONLLog<Candidate>(file: files.decisionsLog, lockFile: files.decisionsLockFile, paths: paths, maxLines: 0).maxLines, 1)
    }

    func testRotationKeepsInvalidUTF8LinesByteForByte() throws {
        var bytes = Data("{\"heard\":\"a\",\"meant\":\"b\"}\n".utf8)
        let invalid = Data([0x7B, 0xFF, 0xFE, 0x7D])
        bytes.append(invalid)
        bytes.append(0x0A)
        try write("", to: files.decisionsLog)
        try bytes.write(to: files.decisionsLog)
        let log = JSONLLog<Candidate>(file: files.decisionsLog, lockFile: files.decisionsLockFile, paths: paths)
        try log.append(Candidate(heard: "c", meant: "d"), begunAt: EraseStamp())
        XCTAssertEqual(try log.rotate(keepingNewest: 2), 1)
        let data = try Data(contentsOf: files.decisionsLog)
        XCTAssertTrue(data.starts(with: invalid + Data([0x0A])))
    }

    // 5. Migration hook

    func testAnOlderFileGoesThroughTheMigrationHook() throws {
        try write(#"{"version":1,"entries":[{"heard_text":"cube control","meant":"kubectl"}]}"#, to: files.suggestionsFile)
        var calls: [Int] = []
        let v2 = VersionedStore<Candidate>(
            file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 2, paths: paths,
            migrate: { from, entries in
                calls.append(from)
                return try entries.map { data in
                    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    object["heard"] = object.removeValue(forKey: "heard_text")
                    return try JSONSerialization.data(withJSONObject: object)
                }
            })
        XCTAssertEqual(v2.entries(), [Candidate(heard: "cube control", meant: "kubectl")])
        try v2.update(begunAt: EraseStamp()) { _ in }
        XCTAssertEqual(calls, [1, 1])
        // Now at version 2: the hook no longer runs.
        XCTAssertEqual(v2.entries().count, 1)
        XCTAssertEqual(calls, [1, 1])
        let top = try JSONSerialization.jsonObject(with: Data(contentsOf: files.suggestionsFile)) as? [String: Any]
        XCTAssertEqual(top?["version"] as? Int, 2)
    }

    func testTheMigrationHookNeverRunsForTheSameOrNewerVersion() throws {
        var ran = false
        let store = VersionedStore<Candidate>(
            file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 2, paths: paths,
            migrate: { _, entries in ran = true; return entries })
        for version in [2, 3] {
            try write(#"{"version":\#(version),"entries":[{"heard":"a","meant":"b"}]}"#, to: files.suggestionsFile)
            XCTAssertEqual(store.entries().count, 1)
        }
        XCTAssertFalse(ran)
    }

    func testAFailingMigrationLeavesTheFileUnwritten() throws {
        struct Boom: Error {}
        let text = #"{"version":1,"entries":[{"heard":"a","meant":"b"}]}"#
        try write(text, to: files.suggestionsFile)
        let store = VersionedStore<Candidate>(
            file: files.suggestionsFile, lockFile: files.suggestionsLockFile, version: 2, paths: paths,
            migrate: { _, _ in throw Boom() })
        XCTAssertThrowsError(try store.update(begunAt: EraseStamp()) { _ in }) { XCTAssertTrue($0 is UnreadableStoreError) }
        XCTAssertEqual(try String(contentsOf: files.suggestionsFile, encoding: .utf8), text)
    }

    // 6. words/ is not the eraser's

    /// A sidecar saved after `clear()` released the history lock (a `vox record`
    /// finishing during the clear) belongs to a live session and survives.
    func testTheEraserLeavesWordsSidecarsAlone() throws {
        let sidecar = paths.wordsDirectory.appendingPathComponent("\(UUID().uuidString.lowercased()).json")
        try write("{}", to: sidecar)
        try eraser.erase(.historyCleared)
        XCTAssertTrue(exists(sidecar))
        XCTAssertFalse(eraser.targets(for: .historyCleared).contains { $0.url.path.hasPrefix(paths.wordsDirectory.path) })
    }
}
