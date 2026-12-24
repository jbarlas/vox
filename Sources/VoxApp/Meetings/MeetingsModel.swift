import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxCore
import VoxKit

/// Vox window › Meetings: imported recordings, their speaker transcripts,
/// playback with click-to-seek, naming speakers, export, and the speaker
/// detection models.
///
/// Transcription runs on its own `WhisperEngine` (like Insights'
/// re-transcription), refuses to start mid-dictation, and frees the model
/// when done. Everything stays in `VOX_HOME/meetings/`.
@MainActor
final class MeetingsModel: ObservableObject {
    struct Job: Equatable {
        var id: UUID
        var title: String
        var progress: MeetingProgress
    }

    @Published private(set) var meetings: [MeetingRecord] = [] {
        didSet {
            listSearch.update(meetings)
            syncFind()
        }
    }
    @Published var selectedID: UUID? {
        didSet { if selectedID != oldValue { syncFind() } }
    }
    /// Folded transcripts for both searches, built once per transcript.
    let foldCache: MeetingFoldCache
    /// ⌘F in the open meeting.
    let find: MeetingFind
    /// The field above the list.
    let listSearch: MeetingListSearch
    @Published private(set) var job: Job?
    /// A failed import or export, shown above the list until dismissed.
    @Published var errorMessage: String?
    /// How many speakers to tell the diarizer about; `nil` is automatic.
    @Published var speakerCount: Int?

    @Published private(set) var modelsInstalled: Bool
    /// 0...1 while the speaker detection models download.
    @Published private(set) var modelDownload: Double?

    /// The meeting whose notes are being written, and how far along.
    @Published private(set) var notesJob: (id: UUID, progress: Double)?
    /// A failed notes run, per meeting, shown in its notes card.
    @Published var notesErrors: [UUID: String] = [:]

    @Published private(set) var playingID: UUID?
    /// Where playback is, in ms, while a meeting plays (or was last left).
    /// Not published: the ticker moves it five times a second, and a long
    /// transcript re-rendered on every tick made playback (and scrolling
    /// while playing) stutter. The rows follow `playhead`, which changes
    /// only when the highlighted line does.
    private(set) var playheadMs: Int = 0
    /// The highlighted line, observed by the transcript's rows alone.
    let playhead = MeetingPlayhead()

    let paths: VoxPaths
    let store: MeetingStore
    let models: DiarizationModels
    private let loadConfig: () -> VoxConfig
    private let isDictating: () -> Bool
    private let engine = WhisperEngine()
    private var task: Task<Void, Never>?
    private var cancelToken: WhisperEngine.CancelToken?
    private var player: AVAudioPlayer?
    private var playerDelegate: MeetingPlayerDelegate?
    private var ticker: Timer?

    /// Whether speaker detection can run here at all: this build has a
    /// backend and this macOS can run it (the same check the backend makes,
    /// so the pane never offers a download that can't help).
    var hasSpeakerDetection: Bool { unsupportedForRender == nil && MeetingDiarizers.unsupportedHere == nil }
    /// Why not, when a backend exists but this macOS can't run it.
    var speakerDetectionUnsupported: VoxError? {
        unsupportedForRender ?? (MeetingDiarizers.backendName == nil ? nil : MeetingDiarizers.unsupportedHere)
    }
    /// Offscreen renders only: show the macOS 14 state on any macOS.
    @Published var unsupportedForRender: VoxError?
    private var notesTask: Task<Void, Never>?
    /// Speaker renames waiting to be written (debounced while typing).
    private var pendingSaves: [UUID: Task<Void, Never>] = [:]

    init(paths: VoxPaths, loadConfig: @escaping () -> VoxConfig, isDictating: @escaping () -> Bool) {
        self.paths = paths
        let foldCache = MeetingFoldCache()
        self.foldCache = foldCache
        find = MeetingFind(cache: foldCache)
        listSearch = MeetingListSearch(cache: foldCache)
        store = MeetingStore(paths: paths)
        models = DiarizationModels(paths: paths)
        self.loadConfig = loadConfig
        self.isDictating = isDictating
        modelsInstalled = models.isInstalled
        // An import a quit or crash interrupted left its copy of the
        // recording without a meeting.json; nothing else would remove it.
        store.removeIncomplete()
        refresh()
    }

    /// Quit: stop a running import and remove its folder now, so no copy
    /// of the recording outlives it; write any pending rename.
    func prepareToQuit() {
        notesTask?.cancel()
        flushPendingSaves()
        guard let job else { return }
        cancelJob()
        try? store.delete(job.id)
    }

    func refresh() {
        meetings = store.list()
        if selectedID == nil || !meetings.contains(where: { $0.id == selectedID }) {
            selectedID = meetings.first?.id
        }
        modelsInstalled = models.isInstalled
    }

    var selected: MeetingRecord? {
        meetings.first { $0.id == selectedID }
    }

    /// Find follows the open meeting (and its edits).
    private func syncFind() {
        guard let record = selected else { return }
        find.show(meeting: record.id, transcript: record.transcript, title: record.transcript.title ?? "Meeting")
    }

    /// A meeting in the list's search results, or a line under it: open
    /// the meeting at that line, with Find showing the same query when the
    /// line's text matches. A line found by its speaker's name is only
    /// scrolled to (Find would show no matches); a title match just opens.
    func openSearchResult(meeting id: UUID, snippet: MeetingSearch.Snippet?) {
        selectedID = id
        guard let snippet else { return }
        if snippet.labelMatched && snippet.marks.isEmpty {
            find.close()
            find.reveal(segment: snippet.segment)
        } else {
            find.open(query: listSearch.query, at: snippet.segment)
        }
    }

    // MARK: Import

    static let audioTypes: [UTType] = [.audio, .mpeg4Audio, .wav, .aiff, .mp3, .movie, .mpeg4Movie]

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.audioTypes
        panel.allowsMultipleSelection = false
        panel.message = "Choose a meeting recording to transcribe on this Mac."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importFile(url)
    }

    /// For `.onDrop`: the first file URL among the providers.
    func importDropped(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in self.importFile(url) }
        }
        return true
    }

    func importFile(_ url: URL) {
        guard job == nil else {
            // A past fact about this file, so it stays true (and is never
            // read as the finished meeting still transcribing) after the
            // other import ends.
            errorMessage = "\(url.lastPathComponent) wasn't imported: Vox was transcribing another meeting. Import it again."
            return
        }
        guard !isDictating() else {
            errorMessage = "\(url.lastPathComponent) wasn't imported: you were dictating. Import it again."
            return
        }
        errorMessage = nil
        stopPlayback()
        let id = UUID()
        let title = url.deletingPathExtension().lastPathComponent
        let token = WhisperEngine.CancelToken()
        cancelToken = token
        // The job shows (with Stop) before the copy, which can take a while
        // for a large file on another volume; the copy runs off the main
        // actor.
        job = Job(id: id, title: title, progress: .transcribing(0))
        let config = loadConfig()
        let transcriber = MeetingFileTranscriber(paths: paths, engine: engine)
        let speakers = speakerCount
        let store = store
        task = Task { [weak self] in
            do {
                let audioFile = try await Task.detached(priority: .userInitiated) {
                    try store.importAudio(from: url, id: id)
                }.value
                if token.isCancelled { throw CancellationError() }
                let copy = store.folder(for: id).appendingPathComponent(audioFile)
                let transcript = try await transcriber.transcribe(
                    fileAt: copy, describing: url, config: config, speakerCount: speakers, cancel: token
                ) { progress in
                    Task { @MainActor in
                        guard let self, self.job?.id == id else { return }
                        // Never move the bar backwards on a late update.
                        if progress.fraction >= (self.job?.progress.fraction ?? 0) { self.job?.progress = progress }
                    }
                }
                if token.isCancelled { throw CancellationError() }
                var record = MeetingRecord(id: id, createdAt: Date(), audioFile: audioFile, transcript: transcript)
                record.playbackFile = await Task.detached(priority: .utility) {
                    MeetingPlayback.playableCopy(of: copy)
                }.value
                try store.save(record)
                await MainActor.run {
                    guard let self else { return }
                    self.finishJob()
                    self.refresh()
                    self.selectedID = id
                }
            } catch {
                try? store.delete(id)
                await MainActor.run {
                    guard let self else { return }
                    self.finishJob()
                    let voxError = error as? VoxError
                    if voxError?.code != .cancelled, !(error is CancellationError), !token.isCancelled {
                        self.errorMessage = "Couldn't import \(url.lastPathComponent): "
                            + (voxError.map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: ": ") } ?? error.localizedDescription)
                    }
                }
            }
        }
    }

    func cancelJob() {
        cancelToken?.cancel()
        task?.cancel()
    }

    private func finishJob() {
        job = nil
        task = nil
        cancelToken = nil
        engine.unloadModelWhenIdle()
    }

    // MARK: Editing

    /// Typing in a name field: the change shows at once and is written
    /// half a second after the last keystroke (and on quit).
    func rename(_ speakerID: String, to name: String, in meetingID: UUID) {
        update(meetingID, debounced: true) { record in
            guard let index = record.transcript.speakers.firstIndex(where: { $0.id == speakerID }) else { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            record.transcript.speakers[index].name = trimmed.isEmpty ? nil : name
        }
    }

    func rename(meetingID: UUID, title: String) {
        update(meetingID) { $0.transcript.title = title }
    }

    func update(_ id: UUID, debounced: Bool = false, _ change: (inout MeetingRecord) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        var record = meetings[index]
        change(&record)
        guard record != meetings[index] else { return }
        meetings[index] = record
        pendingSaves.removeValue(forKey: id)?.cancel()
        guard debounced else { return persist(id) }
        pendingSaves[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.pendingSaves[id] = nil
            self?.persist(id)
        }
    }

    private func persist(_ id: UUID) {
        guard let record = meetings.first(where: { $0.id == id }) else { return }
        do {
            try store.save(record)
        } catch {
            errorMessage = "Couldn't save the meeting: \(error.localizedDescription)"
        }
    }

    func flushPendingSaves() {
        let ids = Array(pendingSaves.keys)
        for id in ids {
            pendingSaves.removeValue(forKey: id)?.cancel()
            persist(id)
        }
    }

    func delete(_ id: UUID) {
        if playingID == id { stopPlayback() }
        pendingSaves.removeValue(forKey: id)?.cancel()
        foldCache.forget(id)
        do {
            try store.delete(id)
        } catch {
            errorMessage = "Couldn't delete the meeting: \(error.localizedDescription)"
        }
        refresh()
    }

    // MARK: Meeting notes

    var notesWriter: MeetingNotesWriter { MeetingNotesWriter(config: loadConfig()) }

    /// Summarizes the meeting with the configured local LLM. A failure is
    /// shown in the notes card; the transcript is never touched.
    func writeNotes(_ record: MeetingRecord) {
        guard notesJob == nil else { return }
        let writer = notesWriter
        guard writer.isLocal else {
            notesErrors[record.id] = [writer.notLocalError.message, writer.notLocalError.detail].compactMap { $0 }.joined(separator: ". ")
            return
        }
        notesErrors[record.id] = nil
        notesJob = (record.id, 0)
        let id = record.id
        let transcript = record.transcript
        notesTask = Task { [weak self] in
            do {
                let notes = try await writer.write(transcript) { fraction in
                    Task { @MainActor in
                        if self?.notesJob?.id == id { self?.notesJob = (id, fraction) }
                    }
                }
                try Task.checkCancellation()
                await MainActor.run {
                    self?.notesJob = nil
                    self?.notesTask = nil
                    self?.update(id) { $0.transcript.notes = notes }
                }
            } catch {
                await MainActor.run {
                    self?.notesJob = nil
                    self?.notesTask = nil
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                    let voxError = error as? VoxError
                    self?.notesErrors[id] = voxError.map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: ": ") }
                        ?? error.localizedDescription
                }
            }
        }
    }

    /// Stop: cancels the request in flight; the notes stay as they were.
    func cancelNotes() {
        notesTask?.cancel()
    }

    func deleteNotes(_ id: UUID) {
        update(id) { $0.transcript.notes = nil }
    }

    func copyNotes(_ record: MeetingRecord) {
        guard let text = record.transcript.notes?.text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Export

    func rendered(_ record: MeetingRecord, as format: SpeakerTranscriptFormat) -> String? {
        try? format.render(record.transcript)
    }

    func copy(_ record: MeetingRecord) {
        guard let text = rendered(record, as: .txt) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func save(_ record: MeetingRecord, as format: SpeakerTranscriptFormat) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .json ? .json : .plainText]
        panel.nameFieldStringValue = "\(record.transcript.title ?? "Meeting").\(format.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url, let text = rendered(record, as: format) else { return }
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
        } catch {
            errorMessage = "Couldn't save \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func revealRecording(_ record: MeetingRecord) {
        guard let url = store.audioURL(for: record) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: Playback

    func hasAudio(_ record: MeetingRecord) -> Bool {
        store.playbackURL(for: record) != nil
    }

    func togglePlayback(_ record: MeetingRecord) {
        if playingID == record.id, player?.isPlaying == true {
            pause()
        } else {
            play(record, fromMs: playingID == record.id ? playheadMs : 0)
        }
    }

    /// Click-to-seek: plays `record` from `ms`.
    /// Click-to-seek from the transcript: the meeting as it is now, by id.
    func play(meeting id: UUID, fromMs ms: Int) {
        guard let record = meetings.first(where: { $0.id == id }) else { return }
        play(record, fromMs: ms)
    }

    func play(_ record: MeetingRecord, fromMs ms: Int) {
        if playingID != record.id || player == nil {
            stopPlayback()
            guard let url = store.playbackURL(for: record) else {
                errorMessage = "This meeting's recording is missing."
                return
            }
            do {
                let player = try AVAudioPlayer(contentsOf: url)
                let delegate = MeetingPlayerDelegate { [weak self] in
                    Task { @MainActor in self?.pause() }
                }
                player.delegate = delegate
                self.player = player
                playerDelegate = delegate
                playingID = record.id
            } catch {
                errorMessage = "Couldn't play the recording: \(error.localizedDescription)"
                return
            }
        }
        guard let player else { return }
        player.currentTime = TimeInterval(max(0, ms)) / 1000
        movePlayhead(to: ms)
        player.play()
        startTicker()
        objectWillChange.send()
    }

    var isPlaying: Bool { player?.isPlaying == true }

    func pause() {
        player?.pause()
        ticker?.invalidate()
        ticker = nil
        objectWillChange.send()
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playerDelegate = nil
        playingID = nil
        movePlayhead(to: 0)
        ticker?.invalidate()
        ticker = nil
    }

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player else { return }
                self.movePlayhead(to: Int(player.currentTime * 1000))
            }
        }
        // Common modes: the highlight keeps moving while the user scrolls
        // (a default-mode timer waits for the scroll to end).
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    /// Moves the playhead; publishes (to the rows) only when that changes
    /// the line.
    private func movePlayhead(to ms: Int) {
        playheadMs = ms
        let index = playingID.flatMap { id in meetings.first { $0.id == id } }?.transcript.segmentIndex(at: ms)
        playhead.set(meeting: index == nil ? nil : playingID, segment: index)
    }

    // MARK: Speaker detection models

    func downloadModels() {
        guard modelDownload == nil else { return }
        modelDownload = 0
        let models = models
        Task { [weak self] in
            do {
                try await models.download { fraction in
                    Task { @MainActor in self?.modelDownload = fraction }
                }
                await MainActor.run {
                    self?.modelDownload = nil
                    self?.modelsInstalled = models.isInstalled
                }
            } catch {
                await MainActor.run {
                    self?.modelDownload = nil
                    let voxError = error as? VoxError
                    self?.errorMessage = voxError.map { [$0.message, $0.detail].compactMap { $0 }.joined(separator: ": ") }
                        ?? error.localizedDescription
                }
            }
        }
    }

    func removeModels() {
        do {
            try models.remove()
        } catch {
            errorMessage = error.localizedDescription
        }
        modelsInstalled = models.isInstalled
    }
}

private final class MeetingPlayerDelegate: NSObject, AVAudioPlayerDelegate {
    let onFinish: () -> Void
    init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { onFinish() }
}

extension MeetingsModel {
    /// For the offscreen renders: a model whose job is shown as running.
    func showJobForRender(title: String?, progress: MeetingProgress?) {
        job = title.flatMap { title in progress.map { Job(id: UUID(), title: title, progress: $0) } }
    }

    /// `--check-meetings-scroll`: one playback tick at `ms`, as the ticker
    /// does it while `meeting` plays.
    func advancePlayheadForCheck(meeting: UUID, ms: Int) {
        if playingID != meeting { playingID = meeting }
        movePlayhead(to: ms)
    }

    func setPlayheadForRender(meeting: UUID, ms: Int) {
        playingID = meeting
        movePlayhead(to: ms)
    }
}

/// Which meeting's line is playing, apart from `MeetingsModel`'s other
/// state, as one small flag per transcript row: each row observes only its
/// own, so a new line redraws exactly two rows (the old line and the new)
/// and nothing else: not the detail, not the transcript card, and not the
/// other rows the list keeps built.
@MainActor
final class MeetingPlayhead {
    @MainActor
    final class Flag: ObservableObject {
        @Published fileprivate(set) var isPlaying = false
    }

    private(set) var meeting: UUID?
    private(set) var segment: Int?
    private var flags: [Key: Flag] = [:]

    private struct Key: Hashable {
        var meeting: UUID
        var segment: Int
    }

    func set(meeting: UUID?, segment: Int?) {
        guard meeting != self.meeting || segment != self.segment else { return }
        if let old = key(self.meeting, self.segment) { flags[old]?.isPlaying = false }
        self.meeting = meeting
        self.segment = segment
        if let new = key(meeting, segment) { flags[new]?.isPlaying = true }
    }

    /// Row `segment` of `meeting`'s flag (made the first time it's asked
    /// for, already set when that's the playing line).
    func flag(meeting: UUID, segment: Int) -> Flag {
        let key = Key(meeting: meeting, segment: segment)
        if let flag = flags[key] { return flag }
        let flag = Flag()
        flag.isPlaying = self.meeting == meeting && self.segment == segment
        flags[key] = flag
        return flag
    }

    private func key(_ meeting: UUID?, _ segment: Int?) -> Key? {
        guard let meeting, let segment else { return nil }
        return Key(meeting: meeting, segment: segment)
    }
}

/// A recording AVAudioPlayer can't open (a container only ffmpeg reads,
/// like Matroska) gets a playable AAC copy next to it, decoded from the same
/// file, so Play and click-to-seek follow the transcript's timeline.
enum MeetingPlayback {
    static let fileName = "playback.m4a"

    /// The copy's file name, or `nil` when the recording plays as it is (or
    /// no copy could be made; then the pane shows no Play).
    static func playableCopy(of recording: URL) -> String? {
        if (try? AVAudioPlayer(contentsOf: recording)) != nil { return nil }
        guard let ffmpeg = AudioNormalizer.locateFFmpeg() else { return nil }
        let destination = recording.deletingLastPathComponent().appendingPathComponent(fileName)
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-nostdin", "-loglevel", "error", "-y", "-i", recording.path, "-vn", "-c:a", "aac", "-b:a", "96k", destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        guard process.terminationStatus == 0, (try? AVAudioPlayer(contentsOf: destination)) != nil else {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
        try? FileManager.default.setAttributes([.posixPermissions: SecureFile.filePermissions], ofItemAtPath: destination.path)
        return fileName
    }
}
