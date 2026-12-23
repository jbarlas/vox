import XCTest
@testable import VoxKit

final class GoldStoreTests: XCTestCase {
    private var home: URL!
    private var paths: VoxPaths!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vox-gold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        paths = VoxPaths(supportDirectory: home)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func session(_ raw: String = "um send it tuesday sorry wednesday", output: String = "Send it Wednesday.") -> SessionEntry {
        SessionEntry(transcript: output, rawTranscript: raw, mode: "smooth", modeKind: .llm, model: "base.en", llmModel: "gemma4:26b")
    }

    private var stamp: EraseStamp { EraseGeneration(paths: paths).capture() }

    func testMarkSavesTheDeliveredOutput() throws {
        let entry = session()
        let gold = try XCTUnwrap(GoldCase(session: entry, ideal: entry.transcript, source: .marked, app: AppRef(bundleID: "com.example.chat", name: "Chat")))
        let store = GoldStore(paths: paths)
        guard case .added(let saved) = try store.save(gold, begunAt: stamp) else { return XCTFail("not added") }
        XCTAssertEqual(saved.revision, 1)
        XCTAssertEqual(saved.raw, "um send it tuesday sorry wednesday")
        XCTAssertEqual(saved.ideal, "Send it Wednesday.")
        XCTAssertEqual(saved.modelAtCapture, "gemma4:26b")
        XCTAssertEqual(saved.scenario, "smooth · Chat")
        XCTAssertEqual(store.ids(), [entry.id])
        XCTAssertEqual(store.events().map(\.action), [.added])
    }

    func testSavingAgainRevisesAndBumpsTheVersion() throws {
        let entry = session()
        let store = GoldStore(paths: paths)
        try store.save(XCTUnwrap(GoldCase(session: entry, ideal: "Send it Wednesday.", source: .marked)), begunAt: stamp)
        let v1 = GoldStore.version(of: store.cases())
        XCTAssertEqual(try store.save(XCTUnwrap(GoldCase(session: entry, ideal: "Send it Wednesday.", source: .marked)), begunAt: stamp),
                       .unchanged(store.cases()[0]))
        guard case .revised(let revised) = try store.save(XCTUnwrap(GoldCase(session: entry, ideal: "  Send it on Wednesday. ", source: .edited)), begunAt: stamp) else {
            return XCTFail("not revised")
        }
        XCTAssertEqual(revised.revision, 2)
        XCTAssertEqual(revised.ideal, "Send it on Wednesday.", "trimmed")
        XCTAssertEqual(revised.source, .edited)
        XCTAssertEqual(store.cases().count, 1)
        XCTAssertNotEqual(GoldStore.version(of: store.cases()), v1)
        XCTAssertEqual(store.events().map(\.action), [.added, .revised])
    }

    func testVersionIgnoresOrder() throws {
        let a = GoldCase(id: UUID(), raw: "a", ideal: "A", source: .cli, mode: "smooth")
        let b = GoldCase(id: UUID(), raw: "b", ideal: "B", source: .cli, mode: "smooth")
        XCTAssertEqual(GoldStore.version(of: [a, b]), GoldStore.version(of: [b, a]))
        XCTAssertEqual(GoldStore.version(of: [a]).count, 8)
    }

    func testEmptyIdealIsRefused() throws {
        let entry = session()
        XCTAssertThrowsError(try GoldStore(paths: paths).save(XCTUnwrap(GoldCase(session: entry, ideal: "  \n", source: .edited)), begunAt: stamp))
        XCTAssertTrue(GoldStore(paths: paths).cases().isEmpty)
    }

    func testFailedOrEmptySessionsCantBeIdeals() {
        var failed = session()
        failed.success = false
        XCTAssertNil(GoldCase(session: failed, ideal: "x", source: .marked))
        XCTAssertNil(GoldCase(session: session("   ", output: ""), ideal: "x", source: .marked))
        // A raw-mode session has no rawTranscript: its transcript is the input.
        let rawMode = SessionEntry(transcript: "hello there", mode: "raw", model: "base.en")
        XCTAssertEqual(GoldCase(session: rawMode, ideal: "Hello there.", source: .edited, mode: "smooth")?.raw, "hello there")
    }

    func testRemoveAndRemoveAll() throws {
        let store = GoldStore(paths: paths)
        let first = session(), second = session("b", output: "B")
        try store.save(XCTUnwrap(GoldCase(session: first, ideal: "A", source: .marked)), begunAt: stamp)
        try store.save(XCTUnwrap(GoldCase(session: second, ideal: "B", source: .marked)), begunAt: stamp)
        XCTAssertTrue(try store.remove(first.id))
        XCTAssertFalse(try store.remove(first.id))
        XCTAssertEqual(store.ids(), [second.id])
        XCTAssertEqual(try store.removeAll(), 1)
        XCTAssertTrue(store.cases().isEmpty)
        XCTAssertTrue(store.events().isEmpty, "Delete all also drops the change log")
    }

    func testClearingHistoryErasesTheCorpus() throws {
        let history = SessionHistory(paths: paths, limit: nil)
        let entry = session()
        try history.append(entry)
        try GoldStore(paths: paths).save(XCTUnwrap(GoldCase(session: entry, ideal: "Send it Wednesday.", source: .marked)), begunAt: stamp)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.privateData.goldFile.path))
        try history.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.privateData.goldFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.privateData.goldLog.path))
    }

    func testAWriteThatBeganBeforeAClearIsDropped() throws {
        let entry = session()
        let before = stamp
        try PrivateDataEraser(paths: paths).erase(.historyCleared)
        XCTAssertEqual(try GoldStore(paths: paths).save(XCTUnwrap(GoldCase(session: entry, ideal: "x", source: .marked)), begunAt: before), .notSaved)
        XCTAssertTrue(GoldStore(paths: paths).cases().isEmpty)
    }

    func testFileIsPrivate() throws {
        let entry = session()
        try GoldStore(paths: paths).save(XCTUnwrap(GoldCase(session: entry, ideal: "x", source: .marked)), begunAt: stamp)
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.privateData.goldFile.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dir = try FileManager.default.attributesOfItem(atPath: paths.privateData.evalsDirectory.path)
        XCTAssertEqual((dir[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testOnDiskShapeIsSnakeCase() throws {
        let entry = session()
        try GoldStore(paths: paths).save(XCTUnwrap(GoldCase(session: entry, ideal: "x", source: .marked)), begunAt: stamp)
        let text = try String(contentsOf: paths.privateData.goldFile, encoding: .utf8)
        XCTAssertTrue(text.contains("\"model_at_capture\""), text)
        XCTAssertTrue(text.contains("\"version\""), text)
    }
}
