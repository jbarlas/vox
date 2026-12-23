import XCTest

@testable import VoxKit

/// Lane 1a: flagging, the issues store and export. Synthetic sessions and
/// audio bytes only, in a throwaway VOX_HOME.
final class IssueStoreTests: XCTestCase {
    private var home: URL!
    private var paths: VoxPaths!
    private var files: PrivateDataFiles { paths.privateData }
    private var violations: [String] = []
    private var savedHandler: (([String], String) -> Void)?

    /// The synthetic Notion-style drop: Smooth removed a whole sentence, no cue.
    private let raw = "I'm not sure we need the pricing page yet. If we keep the pricing page, it should link straight to the FAQ."
    private let output = "If we keep the pricing page, it should link straight to the FAQ."

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vox-issues-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        paths = VoxPaths(supportDirectory: home)
        savedHandler = StoreLock.onNestingViolation
        StoreLock.onNestingViolation = { [weak self] held, requested in self?.violations.append("\(held) -> \(requested)") }
    }

    override func tearDownWithError() throws {
        if let savedHandler { StoreLock.onNestingViolation = savedHandler }
        XCTAssertTrue(violations.isEmpty, "\(violations)")
        try? FileManager.default.removeItem(at: home)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    @discardableResult
    private func addSession(raw: String? = nil, output: String? = nil, recording: Bool = false, words: WordsSidecar? = nil) throws -> UUID {
        let entry = SessionEntry(
            startedAt: Date(timeIntervalSince1970: 1_800_000_000), transcript: output ?? self.output,
            rawTranscript: raw ?? self.raw, mode: "Smooth", modeKind: .llm, model: "small.en"
        )
        try SessionHistory(paths: paths, limit: nil).append(entry, words: words)
        if recording {
            let source = home.appendingPathComponent("source-\(entry.id).aac")
            try Data("synthetic audio \(entry.id)".utf8).write(to: source)
            try RecordingStore(paths: paths).importFile(at: source, id: entry.id)
        }
        return entry.id
    }

    // MARK: Snapshot and instant check

    func testFlagSnapshotsTheSessionAndRunsTheInstantCheck() throws {
        let sidecar = WordsSidecar(
            raw: raw, words: [TimedWord(wordIndex: 0, t0Ms: 0, t1Ms: 300, p: 0.9)],
            prompt: PromptBuilder.Prompt(text: "Glossary: Zefferin.", includedTerms: ["Zefferin"], offeredTerms: 1)
        )
        let id = try addSession(words: sidecar)
        let result = try XCTUnwrap(try IssueStore(paths: paths).flag(id, app: "com.example.notes"))
        let snapshot = result.issue.snapshot
        XCTAssertEqual(snapshot.raw, raw)
        XCTAssertEqual(snapshot.output, output)
        XCTAssertEqual(snapshot.rHash, TranscriptHash.rHash(raw))
        XCTAssertEqual(snapshot.prompt, "Glossary: Zefferin.")
        XCTAssertEqual(snapshot.mode, "Smooth")
        XCTAssertEqual(snapshot.modeKind, .llm)
        XCTAssertEqual(snapshot.model, "small.en")
        XCTAssertEqual(snapshot.app, "com.example.notes")
        XCTAssertEqual(snapshot.startedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(result.issue.instant?.smoothSuspect, true)
        XCTAssertEqual(result.issue.instant?.deleted, ["I'm not sure we need the pricing page yet."])
        XCTAssertFalse(result.updated)
        XCTAssertEqual(IssueStore(paths: paths).flaggedIDs(), [id])
        XCTAssertEqual(mode(files.issuesFile), 0o600)
        XCTAssertEqual(mode(files.issuesDirectory), 0o700)
    }

    func testASelfCorrectionIsNotSmoothSuspect() throws {
        let id = try addSession(
            raw: "ship it on Monday, scratch that, ship it Tuesday",
            output: "Ship it Tuesday."
        )
        let issue = try XCTUnwrap(try IssueStore(paths: paths).flag(id)).issue
        XCTAssertEqual(issue.instant?.smoothSuspect, false)
    }

    func testAPromptFromAStaleSidecarIsNotSnapshotted() throws {
        let stale = WordsSidecar(raw: "something else entirely", words: [], prompt: PromptBuilder.Prompt(text: "x", includedTerms: [], offeredTerms: 0))
        let id = try addSession(words: stale)
        XCTAssertNil(try XCTUnwrap(try IssueStore(paths: paths).flag(id)).issue.snapshot.prompt)
    }

    func testOnlySessionsInHistoryCanBeFlagged() throws {
        // FR-7.1: an excluded app's dictation is never in history.
        XCTAssertThrowsError(try IssueStore(paths: paths).flag(UUID())) { error in
            guard case .notInHistory = error as? IssueError else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(exists(files.issuesFile))
    }

    func testTheSnapshotSurvivesHistoryTrimAndRetranscription() throws {
        let id = try addSession()
        try IssueStore(paths: paths).flag(id)
        try SessionHistory(paths: paths, limit: nil).update(id: id) { $0.rawTranscript = "re-transcribed text" }
        XCTAssertEqual(IssueStore(paths: paths).issue(id)?.snapshot.raw, raw)
        let small = SessionHistory(paths: paths, limit: 1)
        try small.append(SessionEntry(transcript: "newer", mode: "Raw", model: "base.en"))
        XCTAssertFalse(try SessionHistory(paths: paths, limit: nil).entries().contains { $0.id == id })
        XCTAssertEqual(IssueStore(paths: paths).issue(id)?.snapshot.output, output)
    }

    // MARK: Ground truth

    func testWhatYouSaidIsAFlagCorrectionNeverARule() throws {
        let id = try addSession()
        let store = IssueStore(paths: paths)
        let issue = try XCTUnwrap(try store.flag(id, said: "  I'm not sure we need the pricing page yet.  ")).issue
        XCTAssertEqual(store.truth(for: issue), "I'm not sure we need the pricing page yet.")
        let event = try XCTUnwrap(files.correctionLog.entries().first)
        XCTAssertEqual(event.entry, .flag)
        XCTAssertEqual(event.session, id)
        XCTAssertEqual(event.before, output)
        XCTAssertEqual(event.beforeIs, "output")
        XCTAssertEqual(event.spans, [])
        XCTAssertEqual(event.rHash, TranscriptHash.rHash(raw))
        XCTAssertEqual(issue.correction, event.id)
        XCTAssertFalse(exists(files.rulesFile))
        XCTAssertEqual(mode(files.correctionsLog), 0o600)
        let line = try String(contentsOf: files.correctionsLog, encoding: .utf8)
        XCTAssertTrue(line.contains("\"entry\":\"flag\"") && line.contains("\"before_is\":\"output\""))
    }

    func testFlaggingAgainUpdatesTheAnswerAndNote() throws {
        let id = try addSession()
        let store = IssueStore(paths: paths)
        let first = try XCTUnwrap(try store.flag(id))
        let second = try XCTUnwrap(try store.flag(id, said: "what I said", note: "dropped a sentence"))
        XCTAssertTrue(second.updated)
        XCTAssertEqual(second.issue.flaggedAt, first.issue.flaggedAt)
        XCTAssertEqual(store.issues().count, 1)
        XCTAssertEqual(store.truth(for: second.issue), "what I said")
        XCTAssertEqual(second.issue.note, "dropped a sentence")
        // An empty answer keeps the earlier one.
        try store.flag(id, said: "")
        XCTAssertEqual(store.truth(for: store.issue(id)!), "what I said")
    }

    // MARK: Flagged clips

    func testTheClipIsCopiedAndOutlivesRecordingExpiry() throws {
        let id = try addSession(recording: true)
        let store = IssueStore(paths: paths)
        let result = try XCTUnwrap(try store.flag(id))
        XCTAssertTrue(result.keptClip)
        XCTAssertEqual(result.issue.snapshot.audio, "issues/audio/\(id.uuidString).aac")
        let clip = store.audioURL(for: id)
        XCTAssertEqual(try Data(contentsOf: clip), Data("synthetic audio \(id)".utf8))
        XCTAssertEqual(mode(clip), 0o600)
        XCTAssertEqual(mode(files.issuesAudioDirectory), 0o700)
        XCTAssertEqual(store.audioUsage().count, 1)
        // Retention expires the recording; the flagged copy stays.
        RecordingStore(paths: paths).sweep(retention: .sevenDays, sessions: [:], now: Date().addingTimeInterval(30 * 86_400))
        XCTAssertFalse(RecordingStore(paths: paths).hasRecording(id))
        XCTAssertTrue(exists(clip))
    }

    func testAFlagWithoutAKeptRecordingIsStillLogged() throws {
        let id = try addSession()
        let result = try XCTUnwrap(try IssueStore(paths: paths).flag(id))
        XCTAssertFalse(result.keptClip)
        XCTAssertNil(result.issue.snapshot.audio)
        XCTAssertFalse(exists(files.issuesAudioDirectory))
    }

    /// Review B4 acceptance: an erase between a flag's read and its copy.
    func testRecordingsDeletedDuringAFlagDropsTheCopyButKeepsTheIssue() throws {
        let id = try addSession(recording: true)
        let store = IssueStore(paths: paths)
        store.beforeCommit = { RecordingStore(paths: self.paths).deleteAll() }
        let result = try XCTUnwrap(try store.flag(id))
        XCTAssertFalse(result.keptClip)
        XCTAssertNil(result.issue.snapshot.audio)
        XCTAssertEqual(store.audioUsage().count, 0)
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(atPath: files.issuesAudioDirectory.path)), [])
    }

    func testHistoryClearedDuringAFlagDropsEverything() throws {
        let id = try addSession(recording: true)
        let store = IssueStore(paths: paths)
        store.beforeCommit = { try? SessionHistory(paths: self.paths, limit: nil).clear() }
        XCTAssertNil(try store.flag(id, said: "what I said"))
        XCTAssertTrue(store.issues().isEmpty)
        XCTAssertEqual(store.audioUsage().count, 0)
        XCTAssertFalse(exists(files.issuesFile))
    }

    func testHistoryClearErasesIssuesAndClips() throws {
        let id = try addSession(recording: true)
        try IssueStore(paths: paths).flag(id, said: "x")
        try SessionHistory(paths: paths, limit: nil).clear()
        XCTAssertTrue(IssueStore(paths: paths).issues().isEmpty)
        XCTAssertEqual(IssueStore(paths: paths).audioUsage().count, 0)
        XCTAssertFalse(exists(files.correctionsLog))
    }

    func testUnflagRemovesTheIssueAndItsClip() throws {
        let id = try addSession(recording: true)
        let store = IssueStore(paths: paths)
        try store.flag(id)
        try store.unflag(id)
        XCTAssertNil(store.issue(id))
        XCTAssertFalse(exists(store.audioURL(for: id)))
        XCTAssertThrowsError(try store.unflag(id)) { XCTAssertEqual($0 as? IssueError, .notFlagged(id)) }
    }

    func testDeleteFlaggedClipsKeepsTheIssuesAndBumpsTheAudioGeneration() throws {
        let a = try addSession(recording: true)
        let b = try addSession(recording: true)
        let store = IssueStore(paths: paths)
        try store.flag(a)
        try store.flag(b)
        let before = EraseGeneration(paths: paths).capture()
        XCTAssertEqual(try store.deleteFlaggedClips(), 2)
        XCTAssertEqual(store.audioUsage().count, 0)
        XCTAssertEqual(store.issues().count, 2)
        XCTAssertTrue(store.issues().allSatisfy { $0.snapshot.audio == nil })
        let after = EraseGeneration(paths: paths).capture()
        XCTAssertEqual(after.audio, before.audio + 1)
        XCTAssertEqual(after.history, before.history)
    }

    func testTheSweepDeletesOrphanClipsAndOldPartials() throws {
        let id = try addSession(recording: true)
        let store = IssueStore(paths: paths)
        try store.flag(id)
        let orphan = store.audioURL(for: UUID())
        let oldPartial = store.partialURL(for: UUID())
        let newPartial = store.partialURL(for: UUID())
        for url in [orphan, oldPartial, newPartial] { try Data("x".utf8).write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: oldPartial.path)
        RecordingStore(paths: paths).sweep(retention: .forever, sessions: [:])
        XCTAssertFalse(exists(orphan))
        XCTAssertFalse(exists(oldPartial))
        XCTAssertTrue(exists(newPartial))
        XCTAssertTrue(exists(store.audioURL(for: id)))
    }

    func testAnUnreadableIssuesFileDeletesNoClips() throws {
        let id = try addSession(recording: true)
        let store = IssueStore(paths: paths)
        try store.flag(id)
        try Data("{not json".utf8).write(to: files.issuesFile)
        XCTAssertEqual(store.sweepOrphanAudio(), 0)
        XCTAssertTrue(exists(store.audioURL(for: id)))
        XCTAssertThrowsError(try store.flag(id))
    }

    // MARK: Compatibility

    func testFlaggingNeverRewritesSessionsJSON() throws {
        let id = try addSession(recording: true)
        let before = try Data(contentsOf: paths.sessionsFile)
        let store = IssueStore(paths: paths)
        try store.flag(id, said: "x", note: "y")
        try store.unflag(id)
        XCTAssertEqual(try Data(contentsOf: paths.sessionsFile), before)
        // An older SessionEntry shape (the five original fields) still reads it.
        struct OldEntry: Decodable { var id: UUID; var transcript: String; var mode: String; var model: String; var createdAt: Date }
        XCTAssertEqual(try VoxJSON.decoder().decode([OldEntry].self, from: before).map(\.id), [id])
    }

    func testANewerIssuesFileIsReadOnly() throws {
        let id = try addSession()
        try SecureFile.writeAtomically(Data(#"{"version": 2, "entries": []}"#.utf8), to: files.issuesFile)
        XCTAssertThrowsError(try IssueStore(paths: paths).flag(id, said: "what I said")) { XCTAssertEqual($0 as? IssueError, .readOnly) }
        // The refused flag left no ground truth behind.
        XCTAssertFalse(exists(files.correctionsLog))
    }

    func testADiagnosisFromANewerBuildSurvivesARewrite() throws {
        let id = try addSession()
        let store = IssueStore(paths: paths)
        try store.flag(id)
        var text = try String(contentsOf: files.issuesFile, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"flagged_at\"", with: "\"diagnosis\" : {\"verdict\" : \"smooth\"}, \"flagged_at\"")
        try Data(text.utf8).write(to: files.issuesFile)
        try store.flag(id, note: "again")
        XCTAssertTrue(try String(contentsOf: files.issuesFile, encoding: .utf8).contains("\"verdict\" : \"smooth\""))
    }

    func testTheIssueCapIsEnforced() throws {
        var entries: [String] = []
        for _ in 0..<IssueStore.maxIssues {
            entries.append(#"{"session":"\#(UUID().uuidString)","flagged_at":"2027-01-01T00:00:00Z","snapshot":{"output":"x","mode":"Raw","model":"base.en"}}"#)
        }
        try SecureFile.createDirectory(at: files.issuesDirectory)
        try Data(#"{"version":1,"entries":[\#(entries.joined(separator: ","))]}"#.utf8).write(to: files.issuesFile)
        let id = try addSession()
        XCTAssertThrowsError(try IssueStore(paths: paths).flag(id, said: "x")) { XCTAssertEqual($0 as? IssueError, .tooMany(IssueStore.maxIssues)) }
        XCTAssertEqual(IssueStore(paths: paths).issues().count, IssueStore.maxIssues)
        // Nothing was written for the refused flag.
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.correctionsLog.path))
    }
}

final class IssueExportTests: XCTestCase {
    private var root: URL!
    private var paths: VoxPaths!
    private var fakeHome: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-export-\(UUID().uuidString)").resolvingSymlinksInPath()
        paths = VoxPaths(supportDirectory: root.appendingPathComponent("home"))
        fakeHome = root.appendingPathComponent("user")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var exporter: IssueExporter { IssueExporter(paths: paths, home: fakeHome) }

    private func flagOne(said: String? = "what I said") throws -> UUID {
        let entry = SessionEntry(transcript: "pasted text", rawTranscript: "heard text", mode: "Smooth", modeKind: .llm, model: "small.en")
        try SessionHistory(paths: paths, limit: nil).append(entry)
        let source = root.appendingPathComponent("clip.aac")
        try Data("synthetic".utf8).write(to: source)
        try RecordingStore(paths: paths).importFile(at: source, id: entry.id)
        try IssueStore(paths: paths).flag(entry.id, said: said)
        return entry.id
    }

    func testExportWritesAManifestAndClipsOwnerOnly() throws {
        let id = try flagOne()
        let destination = root.appendingPathComponent("out/export")
        let summary = try exporter.export(to: destination)
        XCTAssertEqual(summary, IssueExporter.Summary(issues: 1, clips: 1))
        let attributes = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int }
        XCTAssertEqual(attributes(destination), 0o700)
        let manifest = destination.appendingPathComponent("manifest.jsonl")
        XCTAssertEqual(attributes(manifest), 0o600)
        let clip = destination.appendingPathComponent("audio/\(id.uuidString).aac")
        XCTAssertEqual(attributes(clip), 0o600)
        let line = try VoxJSON.decoder().decode(IssueExporter.ManifestLine.self, from: Data(contentsOf: manifest))
        XCTAssertEqual(line.id, id)
        XCTAssertEqual(line.audio, "audio/\(id.uuidString).aac")
        XCTAssertEqual(line.said, "what I said")
        XCTAssertEqual(line.heard, "heard text")
        XCTAssertEqual(line.pasted, "pasted text")
    }

    func testExportRefusesAGitWorkTreeUnlessAllowed() throws {
        _ = try flagOne()
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let destination = repo.appendingPathComponent("nested/export")
        XCTAssertThrowsError(try exporter.export(to: destination)) { error in
            guard case .gitWorkTree = error as? IssueExporter.Refusal else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNoThrow(try exporter.export(to: destination, allowRepo: true))
    }

    func testExportRefusesALinkIntoARepo() throws {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let link = root.appendingPathComponent("innocent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)
        XCTAssertThrowsError(try exporter.check(link.appendingPathComponent("export")))
    }

    func testExportRefusesSyncedFoldersUnlessAllowed() throws {
        for relative in ["Library/Mobile Documents/com~apple~CloudDocs/x", "Library/CloudStorage/Dropbox/x"] {
            XCTAssertThrowsError(try exporter.check(fakeHome.appendingPathComponent(relative)), relative) { error in
                guard case .synced = error as? IssueExporter.Refusal else { return XCTFail("\(error)") }
            }
            XCTAssertNoThrow(try exporter.check(fakeHome.appendingPathComponent(relative), allowSynced: true))
        }
    }

    func testDesktopAndDocumentsCountAsSyncedOnlyWhenICloudSyncsThem() throws {
        let desktop = fakeHome.appendingPathComponent("Desktop/export")
        XCTAssertNoThrow(try exporter.check(desktop))
        try FileManager.default.createDirectory(
            at: fakeHome.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Desktop"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try exporter.check(desktop))
        XCTAssertNoThrow(try exporter.check(fakeHome.appendingPathComponent("Documents/export")))
    }

    func testExportRefusesANetworkVolumeUnlessAllowed() throws {
        let remote = IssueExporter(paths: paths, home: fakeHome, isLocalVolume: { _ in false })
        let destination = root.appendingPathComponent("smb/export")
        XCTAssertThrowsError(try remote.export(to: destination)) { error in
            guard case .network = error as? IssueExporter.Refusal else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNoThrow(try remote.check(destination, allowNetwork: true))
    }

    func testExportRefusesOlderSyncClientFolders() throws {
        for relative in ["Dropbox/x", "Dropbox (Team)/x", "OneDrive/x", "OneDrive - Example Co/x", "Google Drive/x", "Sync/x", "Resilio Sync/x"] {
            XCTAssertThrowsError(try exporter.check(fakeHome.appendingPathComponent(relative)), relative) { error in
                guard case .synced = error as? IssueExporter.Refusal else { return XCTFail("\(relative): \(error)") }
            }
            XCTAssertNoThrow(try exporter.check(fakeHome.appendingPathComponent(relative), allowSynced: true), relative)
        }
        for relative in ["Synced notes/x", "Dropboxes/x", "exports/x"] {
            XCTAssertNoThrow(try exporter.check(fakeHome.appendingPathComponent(relative)), relative)
        }
    }

    func testExportRefusesAnythingBelowASyncRootMarker() throws {
        for marker in [".stfolder", ".dropbox", ".sync/ID"] {
            let base = root.appendingPathComponent("elsewhere-\(UUID().uuidString)")
            let markerURL = base.appendingPathComponent(marker)
            try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: markerURL)
            XCTAssertThrowsError(try exporter.check(base.appendingPathComponent("deep/export")), marker) { error in
                guard case .synced = error as? IssueExporter.Refusal else { return XCTFail("\(marker): \(error)") }
            }
        }
        // A bare .sync folder (no Resilio ID) isn't a sync root.
        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain.appendingPathComponent(".sync"), withIntermediateDirectories: true)
        XCTAssertNoThrow(try exporter.check(plain.appendingPathComponent("export")))
    }

    func testAnEraseDuringExportRemovesThePartialExport() throws {
        _ = try flagOne()
        var exporter = self.exporter
        exporter.afterCopy = { try? SessionHistory(paths: self.paths, limit: nil).clear() }
        let destination = root.appendingPathComponent("raced")
        XCTAssertThrowsError(try exporter.export(to: destination)) { XCTAssertTrue($0 is IssueExporter.ErasedDuringExport, "\($0)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        // Into an existing empty folder: emptied again, the folder kept.
        _ = try flagOne()
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        exporter.afterCopy = { RecordingStore(paths: self.paths).deleteAll() }
        XCTAssertThrowsError(try exporter.export(to: destination))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testExportRefusesANonEmptyFolder() throws {
        let destination = root.appendingPathComponent("full")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: destination.appendingPathComponent("a"))
        XCTAssertThrowsError(try exporter.check(destination)) { error in
            guard case .notEmpty = error as? IssueExporter.Refusal else { return XCTFail("\(error)") }
        }
    }
}
