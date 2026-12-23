import XCTest

@testable import VoxKit

final class MeetingStoreTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-store-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func record(_ title: String, startedAt: Date?, createdAt: Date = Date(timeIntervalSince1970: 0)) -> MeetingRecord {
        MeetingRecord(
            createdAt: createdAt, audioFile: nil,
            transcript: SpeakerTranscript(
                title: title, startedAt: startedAt, durationMs: 1000, engine: .init(model: "m", diarizer: "fake"),
                speakers: [.init(id: "S1")], segments: [.init(speaker: "S1", startMs: 0, endMs: 1000, text: "synthetic")]
            )
        )
    }

    func testSavesListsNewestFirstAndDeletesWholeFolders() throws {
        let store = MeetingStore(paths: VoxPaths(supportDirectory: root))
        let old = record("old", startedAt: Date(timeIntervalSince1970: 100))
        let new = record("new", startedAt: nil, createdAt: Date(timeIntervalSince1970: 200))
        try store.save(old)
        try store.save(new)
        XCTAssertEqual(store.list().map(\.transcript.title), ["new", "old"])

        let source = root.appendingPathComponent("in.M4A")
        try Data("not really audio".utf8).write(to: source)
        var withAudio = old
        withAudio.audioFile = try store.importAudio(from: source, id: old.id)
        try store.save(withAudio)
        XCTAssertEqual(withAudio.audioFile, "audio.m4a")
        XCTAssertNotNil(store.audioURL(for: withAudio))
        let mode = try FileManager.default.attributesOfItem(atPath: store.recordURL(for: old.id).path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)

        try store.delete(old.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(for: old.id).path))
        XCTAssertEqual(store.list().map(\.id), [new.id])
        try store.deleteAll()
        XCTAssertTrue(store.list().isEmpty)
    }

    func testAnUnreadableMeetingHidesOnlyItself() throws {
        let store = MeetingStore(paths: VoxPaths(supportDirectory: root))
        let good = record("good", startedAt: nil)
        try store.save(good)
        let bad = UUID()
        try FileManager.default.createDirectory(at: store.folder(for: bad), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: store.recordURL(for: bad))
        try FileManager.default.createDirectory(at: store.directory.appendingPathComponent("not-a-uuid"), withIntermediateDirectories: true)
        XCTAssertEqual(store.list().map(\.id), [good.id])
    }

    func testAnInterruptedImportIsCleanedUpButRecordsAreKept() throws {
        let store = MeetingStore(paths: VoxPaths(supportDirectory: root))
        let source = root.appendingPathComponent("in.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: source)
        let orphan = UUID()
        _ = try store.importAudio(from: source, id: orphan)        // quit before meeting.json
        let running = UUID()
        _ = try store.importAudio(from: source, id: running)       // the import in progress
        let unreadable = UUID()
        try FileManager.default.createDirectory(at: store.folder(for: unreadable), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: store.recordURL(for: unreadable))
        let good = record("good", startedAt: nil)
        try store.save(good)

        XCTAssertEqual(store.removeIncomplete(keeping: running), [orphan])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(for: orphan).path))
        for kept in [running, unreadable, good.id] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.folder(for: kept).path))
        }
    }

    func testASymlinkedRecordingIsCopiedNotLinked() throws {
        let store = MeetingStore(paths: VoxPaths(supportDirectory: root))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("real.m4a")
        try Data("synthetic audio".utf8).write(to: target)
        let link = root.appendingPathComponent("sync.m4a")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let id = UUID()
        let name = try store.importAudio(from: link, id: id)
        try FileManager.default.removeItem(at: target)               // the original moves away
        let copy = store.folder(for: id).appendingPathComponent(name)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: copy.path)[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual(try Data(contentsOf: copy), Data("synthetic audio".utf8))
        XCTAssertThrowsError(try store.importAudio(from: root, id: UUID()), "a folder is refused")
    }

    func testPlaybackPrefersThePlayableCopy() throws {
        let store = MeetingStore(paths: VoxPaths(supportDirectory: root))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("call.mkv")
        try Data("synthetic".utf8).write(to: source)
        var meeting = record("mkv", startedAt: nil)
        meeting.audioFile = try store.importAudio(from: source, id: meeting.id)
        XCTAssertEqual(store.playbackURL(for: meeting)?.lastPathComponent, "audio.mkv")
        try Data("m4a".utf8).write(to: store.folder(for: meeting.id).appendingPathComponent("playback.m4a"))
        meeting.playbackFile = "playback.m4a"
        XCTAssertEqual(store.playbackURL(for: meeting)?.lastPathComponent, "playback.m4a")
        XCTAssertEqual(store.audioURL(for: meeting)?.lastPathComponent, "audio.mkv")
    }
}
