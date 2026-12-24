import AVFoundation
import AppKit
import SwiftUI
import VoxCore
import VoxKit

/// Offscreen renders of Vox window › Meetings from synthetic meetings
/// (`InsightsSnapshot`'s `--meetings`): the list and a meeting with named
/// and unnamed speakers, playback on one line, a transcription in progress,
/// a one-speaker meeting with its warning, the empty pane, and the
/// speaker-detection download sheet, light and dark. The demo
/// "recording" is a sine tone; all text is made up.
@MainActor
enum MeetingsSnapshot {
    static func render(paths: VoxPaths, to output: URL) {
        VoxTheme.offscreenRender = true
        defer { VoxTheme.offscreenRender = false }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = MeetingStore(paths: paths)
        try? store.deleteAll()
        let state = AppState(paths: paths, tracksApps: false)

        func shoot(_ name: String, section: VoxSection = .meetings, size: CGSize = VoxWindow.defaultSize) {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let scheme = appearance == .darkAqua ? "dark" : "light"
                let url = output.appendingPathComponent("meetings-\(name)-\(scheme).png")
                InsightsSnapshot.render(
                    VoxWindowView(state: state, pinned: section), size: size, appearance: appearance,
                    to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
            }
        }

        // No meetings yet; speaker detection not installed.
        state.meetings.refresh()
        shoot("empty")

        // Download… asks first: the size, what it's for, and the models'
        // credits with their links; Details collapsed and open.
        for expanded in [false, true] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let scheme = appearance == .darkAqua ? "dark" : "light"
                let url = output.appendingPathComponent("meetings-download-sheet\(expanded ? "-details" : "")-\(scheme).png")
                // The owner's folder as it would read (shown, never touched),
                // not the scratch home's /private/tmp path.
                let folder = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/Vox/models/diarization/speaker-diarization-coreml")
                let sheet = SpeakerDetectionDownloadSheet(folder: folder, showsDetails: expanded, download: {}, cancel: {})
                let probe = NSHostingView(rootView: sheet)
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                InsightsSnapshot.render(sheet, size: CGSize(width: 440, height: probe.fittingSize.height), appearance: appearance, to: url)
                print(url.path)
            }
        }

        let main = seed(store: store, paths: paths)
        state.meetings.refresh()
        state.meetings.selectedID = main
        state.meetings.setPlayheadForRender(meeting: main, ms: 8_500)
        shoot("detail")
        shoot("detail-minimum", size: VoxWindow.minimumSize)
        shoot("detail-full", size: CGSize(width: VoxWindow.defaultSize.width, height: 1100))

        state.meetings.update(main) {
            $0.transcript.notes = MeetingNotes(
                text: """
                    Summary:
                    - The north-side flashing is pulling away; it is the source of the leak.
                    - Speaker 2 will quote the repair, gutters included.
                    Action items:
                    - Speaker 2: send the quote (Friday).
                    - Sam: add the gutters to the quote.
                    """,
                mode: MeetingNotesWriter.modeName, llmModel: "phi4-mini", createdAt: Date()
            )
        }
        shoot("notes-full", size: CGSize(width: VoxWindow.defaultSize.width, height: 1300))
        state.meetings.update(main) { $0.transcript.notes = nil }

        state.meetings.showJobForRender(title: "Design review", progress: .transcribing(0.42))
        state.meetings.errorMessage = nil
        shoot("transcribing")

        if let single = state.meetings.meetings.first(where: { $0.transcript.engine.diarizer == "none" }) {
            state.meetings.selectedID = single.id
            shoot("one-speaker")
        }

        // macOS 14: no download, no speaker count, the requirement instead.
        state.meetings.showJobForRender(title: nil, progress: nil)
        state.meetings.unsupportedForRender = .model("Speaker detection needs macOS 15 or later", detail: "A Core ML bug in macOS 14 crashes it (FluidAudio issue #878).")
        shoot("macos14")
        state.meetings.unsupportedForRender = nil

        // Search. Find (⌘F) in the meeting: every match marked, the current
        // one stronger, "2 of 2"; at the minimum size too.
        let find = state.meetings.find
        state.meetings.selectedID = main
        state.meetings.stopPlayback()
        find.open(query: "quote", at: 6)
        settle { find.countText == "2 of 2" }
        shoot("find", size: CGSize(width: VoxWindow.defaultSize.width, height: 1300))
        shoot("find-minimum", size: VoxWindow.minimumSize)
        // Only Matching Lines, one speaker turned off: the hidden lines
        // between matches fold to "··· N lines".
        find.open(query: "the", at: 0)
        find.onlyMatching = true
        find.toggle(speaker: "S1", among: ["S1", "S2", "S3"])
        settle { find.speakers == ["S2", "S3"] && !find.matches.isEmpty && find.matches.allSatisfy { $0.segment != 0 } }
        shoot("find-only-matching", size: CGSize(width: VoxWindow.defaultSize.width, height: 1300))
        // Increase Contrast: the speaker chips (on and off) get solid edges.
        VoxTheme.forceIncreasedContrast = true
        shoot("find-only-matching-contrast")
        VoxTheme.forceIncreasedContrast = false
        find.close()

        // The list's search field: titles, transcript lines and speaker
        // names, with snippets.
        state.meetings.listSearch.query = "quote"
        settle { state.meetings.listSearch.hits?.isEmpty == false }
        shoot("list-search")
        state.meetings.listSearch.query = "sam"
        settle { state.meetings.listSearch.hits?.first?.snippets.first?.labelMatched == true }
        shoot("list-search-speaker")
        state.meetings.listSearch.query = "zebra"
        settle { state.meetings.listSearch.hits?.isEmpty == true }
        shoot("list-search-none")
        state.meetings.listSearch.query = ""
    }

    /// Lets the debounced, off-main search finish (up to 3 s) and the views
    /// catch up.
    private static func settle(_ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !done() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        if !done() { FileHandle.standardError.write(Data("meetings render: search didn't settle\n".utf8)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    /// Three synthetic meetings; returns the one to show.
    private static func seed(store: MeetingStore, paths: VoxPaths) -> UUID {
        let now = Date()
        let lines: [(String, Int, String)] = [
            ("S1", 0, "Hey, thanks for calling back."),
            ("S2", 2_000, "No problem, I was out at the north site this morning."),
            ("S1", 6_000, "How does it look?"),
            ("S2", 8_000, "Honestly the flashing on the north side is pulling away, and that's where the leak is coming from."),
            ("S1", 15_000, "Okay. Can you send me a quote for that?"),
            ("S2", 18_000, "I can have it to you by Friday."),
            ("S1", 20_000, "Great, and while you're up there can you check the gutters too?"),
            ("S3", 24_500, "I'll add the gutters to the quote."),
        ]
        let segments = lines.enumerated().map { index, line in
            SpeakerTranscript.Segment(
                speaker: line.0, startMs: line.1,
                endMs: index + 1 < lines.count ? lines[index + 1].1 - 200 : line.1 + 3_000, text: line.2
            )
        }
        let main = MeetingRecord(
            createdAt: now,
            audioFile: nil,
            transcript: SpeakerTranscript(
                title: "Roof quote call", startedAt: now.addingTimeInterval(-3_600), durationMs: 760_000,
                sourceFile: "Roof quote call.m4a", language: "en",
                engine: .init(model: "large-v3-turbo", diarizer: "fluidaudio"),
                speakers: [.init(id: "S1", name: "Me"), .init(id: "S2"), .init(id: "S3", name: "Sam")],
                segments: segments
            )
        )
        var withAudio = main
        // A short sine tone stands in for the recording (Play, click-to-seek).
        let tone = PCMAudio(samples: (0..<Int(PCMAudio.sampleRate * 2)).map { Float(sin(Double($0) * 2 * .pi * 440 / PCMAudio.sampleRate) * 0.1) })
        let wav = paths.supportDirectory.appendingPathComponent("demo-tone.wav")
        if (try? AudioNormalizer.writeWAV(tone, to: wav)) != nil {
            withAudio.audioFile = try? store.importAudio(from: wav, id: main.id)
            try? FileManager.default.removeItem(at: wav)
        }
        try? store.save(withAudio)

        let planning = MeetingRecord(
            createdAt: now.addingTimeInterval(-86_400 * 2),
            audioFile: nil,
            transcript: SpeakerTranscript(
                title: "Team planning", startedAt: now.addingTimeInterval(-86_400 * 2), durationMs: 2_462_000,
                engine: .init(model: "large-v3-turbo", diarizer: "fluidaudio"),
                speakers: (1...4).map { .init(id: "S\($0)") },
                segments: (1...4).map { .init(speaker: "S\($0)", startMs: $0 * 1000, endMs: $0 * 1000 + 900, text: "Synthetic line \($0).") }
            )
        )
        try? store.save(planning)
        let memo = MeetingRecord(
            createdAt: now.addingTimeInterval(-86_400 * 4),
            audioFile: nil,
            transcript: SpeakerTranscript(
                title: "Voice memo", startedAt: now.addingTimeInterval(-86_400 * 4), durationMs: 195_000,
                engine: .init(model: "small.en", diarizer: "none"),
                speakers: [.init(id: "S1")],
                segments: [
                    .init(speaker: "S1", startMs: 0, endMs: 4_000, text: "Notes to self about the spring schedule."),
                    .init(speaker: "S1", startMs: 4_500, endMs: 9_000, text: "Call the supplier on Monday."),
                ],
                diarizationError: DiarizationModels(paths: paths).notInstalledError.message
            )
        )
        try? store.save(memo)
        return main.id
    }
}

extension MeetingsSnapshot {
    /// `--check-meetings-import <audio>`: drives the real `MeetingsModel`
    /// import (copy, transcribe, diarize, save) on a file, offscreen, then
    /// renames a speaker, renders both exports and deletes the meeting.
    /// Needs a scratch `VOX_HOME` with the configured whisper model.
    static func checkImport(paths: VoxPaths, file: URL) -> Bool {
        let model = MeetingsModel(paths: paths, loadConfig: { (try? ConfigStore(paths: paths).load()) ?? VoxConfig() }, isDictating: { false })
        var ok = true
        func expect(_ condition: Bool, _ what: String) {
            if !condition { ok = false }
            print("\(condition ? "ok  " : "FAIL") \(what)")
        }
        model.importFile(file)
        expect(model.job != nil, "import starts a job")
        var fractions: [Double] = []
        let deadline = Date().addingTimeInterval(300)
        while model.job != nil, Date() < deadline {
            if let fraction = model.job?.progress.fraction, fraction != fractions.last { fractions.append(fraction) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        expect(model.job == nil, "job finished")
        expect(fractions == fractions.sorted(), "progress never goes backwards (\(fractions.count) steps)")
        expect(model.errorMessage == nil, "no error (\(model.errorMessage ?? "-"))")
        guard let record = model.selected else {
            expect(false, "the new meeting is selected")
            return false
        }
        print("     speakers: \(record.transcript.speakers.count), segments: \(record.transcript.segments.count), diarizer: \(record.transcript.engine.diarizer)")
        expect(record.transcript.title == file.deletingPathExtension().lastPathComponent, "title from the imported file")
        expect(model.hasAudio(record), "Vox keeps its own copy of the recording")
        expect(model.store.playbackURL(for: record).map { (try? AVAudioPlayer(contentsOf: $0)) != nil } ?? false,
               "the recording plays\(record.playbackFile.map { " (from \($0))" } ?? "")")
        model.rename("S1", to: "Alex", in: record.id)
        expect(MeetingStore(paths: paths).list().first { $0.id == record.id }?.transcript.speakers.first?.name == nil,
               "a rename waits for the typing to stop before it's written")
        model.flushPendingSaves()  // what quit (or the half-second pause) does
        let reloaded = MeetingStore(paths: paths).list().first { $0.id == record.id }
        expect(reloaded?.transcript.speakers.first?.name == "Alex", "a rename is saved")
        let text = reloaded.flatMap { model.rendered($0, as: .txt) } ?? ""
        expect(text.contains("Alex:"), "the txt export uses the name")
        let json = reloaded.flatMap { model.rendered($0, as: .json) } ?? ""
        expect((try? SpeakerTranscriptFile.read(Data(json.utf8))) == reloaded?.transcript, "the json export reads back")
        print(text)
        model.delete(record.id)
        expect(!FileManager.default.fileExists(atPath: MeetingStore(paths: paths).folder(for: record.id).path), "delete removes the folder")
        return ok
    }
}
