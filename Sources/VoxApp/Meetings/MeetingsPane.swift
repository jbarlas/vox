import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxCore
import VoxKit

/// Vox window › Meetings: a list of imported recordings beside the selected
/// meeting's speakers and transcript. Drop a recording anywhere on the pane,
/// or Import.
struct MeetingsPane: View {
    @ObservedObject var model: MeetingsModel
    @State private var dropTargeted = false

    static let listWidth: CGFloat = 220

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            MeetingsList(model: model)
                .frame(width: Self.listWidth)
                .frame(maxHeight: .infinity, alignment: .top)
            Group {
                if let record = model.selected {
                    MeetingDetail(model: model, record: record)
                        .id(record.id)
                } else {
                    MeetingsEmptyState(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .buttonStyle(VoxCapsuleButtonStyle(kind: .secondary, size: .small))
        .tint(VoxTheme.accent)
        .voxGlassGroup()
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: VoxTheme.cornerRadius, style: .continuous)
                    .strokeBorder(VoxTheme.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { model.importDropped($0) }
    }
}

// MARK: - List

private struct MeetingsList: View {
    @ObservedObject var model: MeetingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Meetings").font(VoxTheme.titleFont)
                .padding(.horizontal, 6)
            HStack(spacing: 6) {
                Button {
                    model.chooseFile()
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                .voxButton(.primary, size: .small)
                .fixedSize()
                .disabled(model.job != nil)
                .help("Import a meeting recording (or drop one on this pane)")
                Spacer(minLength: 0)
                if model.hasSpeakerDetection { speakersMenu }
            }
            .padding(.horizontal, 6)
            if let job = model.job {
                MeetingJobCard(job: job, cancel: model.cancelJob)
            }
            if let message = model.errorMessage {
                MeetingErrorNote(message: message) { model.errorMessage = nil }
            }
            MeetingsListBody(model: model, search: model.listSearch)
            Spacer(minLength: 0)
            if model.hasSpeakerDetection && !model.modelsInstalled {
                SpeakerDetectionCard(model: model)
            } else if let unsupported = model.speakerDetectionUnsupported {
                SpeakerDetectionUnavailableCard(reason: unsupported)
            }
        }
        .padding(.top, 8)
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .padding(.bottom, 16)
    }

    /// "Speakers: Auto ⌄": the count to tell speaker detection, for the next
    /// import.
    private var speakersMenu: some View {
        Menu {
            Button("Find automatically") { model.speakerCount = nil }
            Divider()
            ForEach(1...6, id: \.self) { count in
                Button(count == 1 ? "1 speaker (no detection)" : "\(count) speakers") { model.speakerCount = count }
            }
        } label: {
            Text(model.speakerCount.map { "\($0) speaker\($0 == 1 ? "" : "s")" } ?? "Speakers: Auto")
        }
        .voxMenuText()
        .font(.system(size: 12))
        .fixedSize()
        .help("How many people speak in the next recording you import")
        .accessibilityLabel("Speakers in the next import")
    }
}

/// The search field and the meetings, or what matches it. Observes the
/// search itself, so typing redraws this list, not the pane.
private struct MeetingsListBody: View {
    @ObservedObject var model: MeetingsModel
    @ObservedObject var search: MeetingListSearch

    var body: some View {
        if !model.meetings.isEmpty {
            SearchPill(prompt: "Search meetings", text: $search.query)
                .padding(.horizontal, 2)
                .help("Titles, transcripts and speaker names")
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if let hits = search.hits {
                    let records = Dictionary(model.meetings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    ForEach(hits, id: \.id) { hit in
                        if let record = records[hit.id] {
                            MeetingSearchResultRow(
                                record: record, hit: hit, selected: record.id == model.selectedID,
                                open: { [model] snippet in model.openSearchResult(meeting: record.id, snippet: snippet) }
                            )
                        }
                    }
                    if hits.isEmpty {
                        Text("No meetings match.")
                            .font(.system(size: 12))
                            .foregroundStyle(VoxTheme.secondaryText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    }
                } else {
                    ForEach(model.meetings) { record in
                        MeetingListRow(record: record, selected: record.id == model.selectedID) {
                            model.selectedID = record.id
                        }
                    }
                }
            }
        }
    }
}

/// A meeting that matches the list's search: its title (matches marked),
/// how many lines match, and the first few of them. A line opens the
/// meeting there with Find showing the same search; the title opens it at
/// its first match.
private struct MeetingSearchResultRow: View {
    let record: MeetingRecord
    let hit: MeetingSearch.MeetingHit
    let selected: Bool
    /// Opens the meeting at a line (`nil`: at the top).
    let open: (MeetingSearch.Snippet?) -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                open(hit.snippets.first)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(MeetingHighlight.attributed(record.transcript.title ?? "Meeting", marks: hit.titleMarks))
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .layoutPriority(-1)
                        if hit.lineCount > 0 {
                            Text("\(hit.lineCount)")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(VoxTheme.accentText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule(style: .circular).fill(VoxTheme.accent.opacity(0.15)))
                                .fixedSize()
                                .accessibilityLabel("\(hit.lineCount) matching line\(hit.lineCount == 1 ? "" : "s")")
                        }
                    }
                    Text(MeetingFormat.listLine(record))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VoxTheme.secondaryText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            ForEach(hit.snippets, id: \.segment) { snippet in
                MeetingSnippetRow(snippet: snippet) { open(snippet) }
            }
            let more = hit.lineCount - hit.snippets.count
            if more > 0 {
                Text("\(more) more line\(more == 1 ? "" : "s")")
                    .font(.system(size: 11))
                    .foregroundStyle(VoxTheme.secondaryText)
                    .padding(.leading, 6)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            // Not the solid selection of the plain list: marked text keeps
            // its contrast on a light tint.
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? VoxTheme.accent.opacity(0.14) : Color.primary.opacity(hovering ? 0.05 : 0))
        )
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// "12:04 Priya — …the vendor quote…", a matching line under a result.
private struct MeetingSnippetRow: View {
    let snippet: MeetingSearch.Snippet
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(SpeakerTranscriptText.timestamp(snippet.startMs))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(VoxTheme.secondaryText)
                    Text(snippet.labelMatched ? MeetingHighlight.attributed(snippet.label, marks: [TextMark(start: 0, length: snippet.label.count)]) : AttributedString(snippet.label))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                Text(MeetingHighlight.attributed(snippet.text, marks: snippet.marks))
                    .font(.system(size: 11.5))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.06 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Open the meeting at this line")
        .accessibilityLabel("\(snippet.label), \(SpeakerTranscriptText.timestamp(snippet.startMs)): \(snippet.text)")
        .accessibilityHint("Opens the meeting at this line")
    }
}

private struct MeetingListRow: View {
    let record: MeetingRecord
    let selected: Bool
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.transcript.title ?? "Meeting")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .lineLimit(1)
                Text(MeetingFormat.listLine(record))
                    .font(.system(size: 11.5))
                    .foregroundStyle(selected ? Color.white : VoxTheme.secondaryText)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? VoxTheme.accent : Color.primary.opacity(hovering ? 0.07 : 0))
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct MeetingJobCard: View {
    let job: MeetingsModel.Job
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(job.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Button("Stop", action: cancel).voxButton(size: .mini)
            }
            ProgressView(value: job.progress.fraction)
                .progressViewStyle(.linear)
                .tint(VoxTheme.accent)
            Text("\(job.progress.title) \(Int(job.progress.fraction * 100))%")
                .font(.system(size: 11))
                .foregroundStyle(VoxTheme.secondaryText)
                .monospacedDigit()
        }
        .padding(10)
        .voxCard(radius: 12)
        .accessibilityElement(children: .combine)
    }
}

private struct MeetingErrorNote: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VoxTheme.warningText)
            Text(message).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 2)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(VoxIconButtonStyle())
                .accessibilityLabel("Dismiss")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VoxTheme.warningTint.opacity(0.1)))
    }
}

/// Shown while the speaker detection models aren't installed: what they
/// are, their size, and Download (which asks first).
/// This macOS can't run speaker detection: say so, and offer nothing to
/// download.
private struct SpeakerDetectionUnavailableCard: View {
    let reason: VoxError

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Speaker detection").font(.system(size: 12.5, weight: .semibold))
            Text("Needs macOS 15 or later, so meetings here have one speaker. \(reason.detail ?? "")")
                .font(.system(size: 11.5))
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .voxCard(radius: 12)
    }
}

private struct SpeakerDetectionCard: View {
    @ObservedObject var model: MeetingsModel
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Speaker detection").font(.system(size: 12.5, weight: .semibold))
            Text("Tell who's speaking. One-time \(DiarizationModels.sizeDescription) download; runs on this Mac.")
                .font(.system(size: 11.5))
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let fraction = model.modelDownload {
                ProgressView(value: fraction).tint(VoxTheme.accent)
            } else {
                Button("Download (\(DiarizationModels.sizeDescription))…") { confirming = true }
                    .voxButton(size: .small)
            }
        }
        .padding(10)
        .voxCard(radius: 12)
        .sheet(isPresented: $confirming) {
            SpeakerDetectionDownloadSheet(
                folder: model.models.directory,
                download: {
                    confirming = false
                    model.downloadModels()
                },
                cancel: { confirming = false }
            )
        }
    }
}

private struct MeetingsEmptyState: View {
    @ObservedObject var model: MeetingsModel

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(VoxTheme.accentText)
            Text("Drop a meeting recording here").font(.system(size: 15, weight: .semibold))
            Text("Vox transcribes it on this Mac, finds who spoke when, and lets you name the speakers and export the transcript. Nothing is uploaded.")
                .font(.system(size: 12.5))
                .foregroundStyle(VoxTheme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Import recording…") { model.chooseFile() }
                .voxButton(size: .small)
                .disabled(model.job != nil)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

// MARK: - Detail


private struct MeetingDetail: View {
    @ObservedObject var model: MeetingsModel
    let record: MeetingRecord

    var body: some View {
        ScrollViewReader { proxy in
            scroll
                .onReceive(model.find.scrollRequests) { request in
                    guard let request, request.meeting == record.id else { return }
                    model.find.scrollRequests.send(nil)
                    // After this pass, so a meeting just opened has its rows.
                    DispatchQueue.main.async {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(TranscriptItem.line(request.segment), anchor: UnitPoint(x: 0, y: 0.3))
                        }
                    }
                }
        }
    }

    private var scroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let warning = record.transcript.diarizationError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "person.fill.questionmark").foregroundStyle(VoxTheme.warningText)
                        Text(warning).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VoxTheme.warningTint.opacity(0.1)))
                }
                SpeakersCard(model: model, record: record)
                MeetingExtras.notes(model: model, record: record)
                TranscriptCardHost(
                    find: model.find,
                    meetingID: record.id,
                    transcript: record.transcript,
                    playhead: model.playhead,
                    canSeek: model.hasAudio(record),
                    seek: { [model, id = record.id] ms in model.play(meeting: id, fromMs: ms) }
                )
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 24)
        }
        // ⌘F's find bar stays at the top of the pane while the transcript
        // scrolls under it.
        .safeAreaInset(edge: .top, spacing: 0) {
            MeetingFindBarHost(
                find: model.find, transcript: record.transcript, canSeek: model.hasAudio(record),
                play: { [model, id = record.id] ms in model.play(meeting: id, fromMs: ms) }
            )
        }
        // Content scrolled up stops at the top of the pane instead of running
        // on under the window's transparent title bar to its very edge (the
        // window hides the system scroll edge effect). A clip, not a mask:
        // a mask would composite the whole pane offscreen every frame (and
        // its glass with it), and leave rows hidden under the title bar
        // still taking clicks; `contentShape` limits clicks to what shows.
        .clipped()
        .contentShape(Rectangle())
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Title and actions on one line when they fit; otherwise the
            // actions go under the title, so neither is truncated.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    title.fixedSize()
                    Spacer(minLength: 8)
                    actions
                }
                VStack(alignment: .leading, spacing: 8) {
                    title.lineLimit(2)
                    actions
                }
            }
            Text(MeetingFormat.detailLine(record))
                .font(.system(size: 12))
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var title: some View {
        Text(record.transcript.title ?? "Meeting")
            .font(.system(size: 20, weight: .bold))
            .textSelection(.enabled)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if model.hasAudio(record) {
                Button {
                    model.togglePlayback(record)
                } label: {
                    let playing = model.playingID == record.id && model.isPlaying
                    Label(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill")
                }
                .voxButton(size: .small)
                .fixedSize()
            }
            exportMenu
            Button {
                DestructiveAlert.confirm(.deleteMeeting(record.transcript.title ?? "Meeting")) { model.delete(record.id) }
            } label: {
                Image(systemName: "trash")
            }
            .voxButton(.destructive, size: .small)
            .help("Delete this meeting")
            .accessibilityLabel("Delete meeting")
        }
    }

    private var exportMenu: some View {
        Menu {
            Button("Copy Transcript") { model.copy(record) }
            if record.transcript.notes != nil {
                Button("Copy Notes") { model.copyNotes(record) }
            }
            Divider()
            Button("Save as Text (.txt)…") { model.save(record, as: .txt) }
            Button("Save as JSON (.json)…") { model.save(record, as: .json) }
            if model.hasAudio(record) {
                Divider()
                Button("Show Recording in Finder") { model.revealRecording(record) }
            }
        } label: {
            Text("Export")
        }
        .voxMenuCapsule()
        .fixedSize()
        .accessibilityLabel("Export")
    }
}

private struct SpeakersCard: View {
    @ObservedObject var model: MeetingsModel
    let record: MeetingRecord

    var body: some View {
        let share = record.transcript.talkShare
        SettingsCard("Speakers") {
            ForEach(Array(record.transcript.speakers.enumerated()), id: \.element.id) { index, speaker in
                HStack(spacing: 10) {
                    Circle().fill(MeetingFormat.color(index)).frame(width: 8, height: 8)
                    Text(speaker.defaultLabel)
                        .font(.system(size: 12.5))
                        .fixedSize()
                    VoxTextField(
                        "Name for \(speaker.defaultLabel)",
                        text: Binding(
                            get: { speaker.name ?? "" },
                            set: { model.rename(speaker.id, to: $0, in: record.id) }
                        ),
                        prompt: "Name"
                    )
                    .voxField(font: .system(size: 12.5))
                    .accessibilityLabel("Name for \(speaker.defaultLabel)")
                    Text(MeetingFormat.share(share[speaker.id] ?? 0))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VoxTheme.secondaryText)
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                        .help("Share of the meeting's talk time")
                }
            }
        } footer: {
            Text("Percentages are each speaker's share of the talk time. Names are used in the transcript and every export.")
        }
    }
}

/// Plain values, not the model, and `Equatable`: anything the model
/// publishes (an import's progress, a notes run, playback starting)
/// redraws the rest of the detail without laying out hundreds of rows
/// again; a rename changes `transcript`, so it does redraw them. The playing line isn't an input either: the rows on screen
/// observe `MeetingPlayhead` themselves.
/// A transcript row, or (with Only Matching Lines) the hidden lines between
/// two matching ones. Also the rows' scroll ids.
enum TranscriptItem: Hashable {
    case line(Int)
    case hidden(after: Int, count: Int)

    /// Every line, or just `visible` with the hidden runs between them.
    static func items(count: Int, visible: [Int]?) -> [TranscriptItem] {
        guard let visible else { return (0..<count).map { .line($0) } }
        var items: [TranscriptItem] = []
        var next = 0
        for index in visible {
            if index > next { items.append(.hidden(after: next - 1, count: index - next)) }
            items.append(.line(index))
            next = index + 1
        }
        if count > next, !visible.isEmpty { items.append(.hidden(after: next - 1, count: count - next)) }
        return items
    }
}

/// Feeds Only Matching Lines into the card: the one Find state the card
/// itself depends on. This host redraws as Find changes; the card only
/// when the lines it shows do.
private struct TranscriptCardHost: View {
    @ObservedObject var find: MeetingFind
    let meetingID: UUID
    let transcript: SpeakerTranscript
    let playhead: MeetingPlayhead
    let canSeek: Bool
    let seek: (Int) -> Void

    var body: some View {
        TranscriptCard(
            meetingID: meetingID, transcript: transcript, playhead: playhead, find: find,
            visible: find.matchingSegments, canSeek: canSeek, seek: seek
        )
        .equatable()
    }
}

private struct TranscriptCard: View, Equatable {
    let meetingID: UUID
    let transcript: SpeakerTranscript
    let playhead: MeetingPlayhead
    let find: MeetingFind
    /// Only these lines (Find's Only Matching Lines); `nil` is all.
    let visible: [Int]?
    let canSeek: Bool
    /// Plays the meeting from a time, in ms.
    let seek: (Int) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.meetingID == rhs.meetingID && lhs.playhead === rhs.playhead && lhs.find === rhs.find
            && lhs.canSeek == rhs.canSeek && lhs.visible == rhs.visible && lhs.transcript == rhs.transcript
    }

    private var findButton: some View {
        Button {
            find.open()
        } label: {
            Label("Find", systemImage: "magnifyingglass")
        }
        .voxButton(size: .mini)
        .fixedSize()
        .keyboardShortcut("f", modifiers: .command)
        .help("Find in this transcript (⌘F)")
    }

    var body: some View {
        let speakerIndex = Dictionary(uniqueKeysWithValues: transcript.speakers.enumerated().map { ($1.id, $0) })
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Transcript").font(VoxTheme.sectionFont).foregroundStyle(VoxTheme.headerText)
                Spacer(minLength: 0)
                // The hint gives way to Find when the pane is narrow.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        if canSeek {
                            Text("Click a line to play from there")
                                .font(.caption)
                                .foregroundStyle(VoxTheme.secondaryText)
                                .fixedSize()
                        }
                        findButton
                    }
                    findButton
                }
            }
            .padding(.horizontal, 4)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(TranscriptItem.items(count: transcript.segments.count, visible: visible).enumerated()), id: \.element) { position, item in
                    switch item {
                    case .line(let index):
                        let segment = transcript.segments[index]
                        TranscriptRow(
                            label: transcript.label(for: segment),
                            color: MeetingFormat.color(speakerIndex[segment.speaker] ?? 0),
                            time: SpeakerTranscriptText.timestamp(segment.startMs),
                            text: segment.text,
                            index: index,
                            playing: playhead.flag(meeting: meetingID, segment: index),
                            marks: find.marks(meeting: meetingID, segment: index),
                            showsDivider: position > 0,
                            seek: canSeek ? { seek(segment.startMs) } : nil
                        )
                        .equatable()
                    case .hidden(_, let count):
                        HiddenLinesRow(count: count, showsDivider: position > 0)
                    }
                }
                if visible?.isEmpty == true {
                    Text("No lines match.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VoxTheme.secondaryText)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 6)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            // An hour's transcript is tens of thousands of points tall:
            // drawn, never glass, no shadow and no gradients (`large`,
            // `solid`), so scrolling never re-samples, re-shadows or redraws
            // one huge image of the whole card.
            .voxCard(large: true, solid: true)
        }
    }
}

private struct TranscriptRow: View, Equatable {
    let label: String
    let color: Color
    let time: String
    let text: String
    let index: Int
    /// This row's own "is the playing line" flag (`MeetingPlayhead`).
    @ObservedObject var playing: MeetingPlayhead.Flag
    /// This row's own Find highlights (`MeetingFind`).
    @ObservedObject var marks: MeetingFind.RowMarks
    let showsDivider: Bool
    let seek: (() -> Void)?

    private var current: Bool { playing.isPlaying }

    /// Everything drawn (the highlight comes from `playing`). `seek` is
    /// left out: it plays this meeting (looked up by id when clicked) from
    /// this row's start, so a kept older closure does the same thing.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index && lhs.playing === rhs.playing && lhs.marks === rhs.marks
            && lhs.text == rhs.text && lhs.label == rhs.label && lhs.time == rhs.time
            && lhs.color == rhs.color && lhs.showsDivider == rhs.showsDivider && (lhs.seek == nil) == (rhs.seek == nil)
    }
    @State private var hovering = false

    var body: some View {
        // `--check-meetings-scroll` counts row redraws and sees the highlight.
        let _ = VoxTheme.offscreenRender ? MeetingsScrollCheck.rowDrawn(index, current: current) : ()
        VStack(spacing: 0) {
            if showsDivider { Divider() }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Circle().fill(color).frame(width: 7, height: 7)
                        Text(label).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    }
                    Text(time)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(current ? VoxTheme.accentText : VoxTheme.secondaryText)
                        .padding(.leading, 13)
                }
                .frame(width: 112, alignment: .leading)
                Group {
                    if marks.marks.isEmpty {
                        Text(text)
                    } else {
                        Text(MeetingHighlight.attributed(text, marks: marks.marks, current: marks.current))
                    }
                }
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(current ? VoxTheme.accent.opacity(0.14) : Color.primary.opacity(hovering && seek != nil ? 0.05 : 0))
            )
            .contentShape(Rectangle())
            .onTapGesture { seek?() }
            .onHover { hovering = $0 }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label), \(time): \(text)")
        .accessibilityAddTraits(seek != nil ? .isButton : [])
        .accessibilityAction { seek?() }
    }
}

/// "··· 14 lines": lines Only Matching Lines hides.
private struct HiddenLinesRow: View {
    let count: Int
    let showsDivider: Bool

    var body: some View {
        VStack(spacing: 0) {
            if showsDivider { Divider() }
            Text("··· \(count) line\(count == 1 ? "" : "s")")
                .font(.system(size: 11.5))
                .foregroundStyle(VoxTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 130)
                .padding(.vertical, 6)
        }
        .accessibilityLabel("\(count) lines without a match hidden")
    }
}

/// Matches marked in a line or snippet: every one in the search highlight,
/// the current one stronger and underlined.
enum MeetingHighlight {
    static func attributed(_ text: String, marks: [TextMark], current: TextMark? = nil) -> AttributedString {
        var result = AttributedString(text)
        let count = result.characters.count
        for mark in marks where mark.start >= 0 && mark.start + mark.length <= count {
            let start = result.index(result.startIndex, offsetByCharacters: mark.start)
            let end = result.index(start, offsetByCharacters: mark.length)
            if mark == current {
                result[start..<end].backgroundColor = VoxTheme.currentMatchFill
                result[start..<end].underlineStyle = .single
            } else {
                result[start..<end].backgroundColor = VoxTheme.highlightFill
            }
        }
        return result
    }
}

/// The detail's optional pieces, between the speakers and the transcript.
enum MeetingExtras {
    @ViewBuilder
    static func notes(model: MeetingsModel, record: MeetingRecord) -> some View {
        MeetingNotesCard(model: model, record: record)
    }
}

/// Meeting notes: a summary and action items from the local LLM, clearly
/// apart from the transcript (its own card, its own Copy, never in the
/// labeled-text export).
private struct MeetingNotesCard: View {
    @ObservedObject var model: MeetingsModel
    let record: MeetingRecord

    var body: some View {
        let writer = model.notesWriter
        let running = model.notesJob?.id == record.id
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Meeting notes").font(VoxTheme.sectionFont).foregroundStyle(VoxTheme.headerText)
                Text(subtitle(writer))
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 10) {
                if let notes = record.transcript.notes, !running {
                    if notes.isStale(for: record.transcript) {
                        Text("A speaker was renamed after these notes were written. Rewrite to use the new names.")
                            .font(.system(size: 12))
                            .foregroundStyle(VoxTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(notes.text)
                        .font(.system(size: 13))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    HStack(spacing: 8) {
                        Button("Copy Notes") { model.copyNotes(record) }
                        Button("Rewrite") { model.writeNotes(record) }
                            .disabled(model.notesJob != nil)
                        Spacer()
                        Button("Delete Notes") {
                            DestructiveAlert.confirm(.deleteMeetingNotes) { model.deleteNotes(record.id) }
                        }
                        .voxButton(.destructive, size: .small)
                    }
                } else if running {
                    ProgressView(value: model.notesJob?.progress ?? 0).tint(VoxTheme.accent)
                    HStack {
                        Text("Writing notes with \(writer.endpoint.model)…")
                            .font(.system(size: 12))
                            .foregroundStyle(VoxTheme.secondaryText)
                        Spacer()
                        Button("Stop") { model.cancelNotes() }
                            .voxButton(size: .small)
                    }
                } else {
                    Text(writer.isLocal
                        ? "A short summary and the action items, written by your LLM on this Mac. The transcript stays as it is."
                        : "Meeting notes only use an LLM on this Mac, and these would go to \(writer.endpoint.destinationDescription). Choose a model on this Mac (LLM settings), such as Ollama, to write notes.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VoxTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Write Notes") { model.writeNotes(record) }
                        .voxButton(.primary, size: .small)
                        .disabled(!writer.isLocal || model.notesJob != nil || record.transcript.segments.isEmpty)
                }
                if let error = model.notesErrors[record.id] {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VoxTheme.warningText)
                        Text("Couldn't write notes: \(error)")
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .voxCard()
        }
    }

    /// "local model · phi4-mini · Meeting notes mode"
    private func subtitle(_ writer: MeetingNotesWriter) -> String {
        if let notes = record.transcript.notes {
            return ["local model", notes.llmModel, notes.createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return writer.isLocal ? "local model · \(writer.endpoint.model)" : "needs a local model"
    }
}

enum MeetingFormat {
    /// "Dec 18 · 12:40 · 2 speakers"
    static func listLine(_ record: MeetingRecord) -> String {
        [
            record.date.formatted(.dateTime.month(.abbreviated).day()),
            duration(record.transcript.durationMs),
            speakers(record.transcript.speakers.count),
        ].joined(separator: " · ")
    }

    /// "Dec 18, 2:05 PM · 12:40 · whisper small.en · speakers found on this Mac"
    static func detailLine(_ record: MeetingRecord) -> String {
        var parts = [date(record.date), duration(record.transcript.durationMs)]
        if let model = record.transcript.engine.model { parts.append("whisper \(model)") }
        parts.append(record.transcript.engine.diarizer == "none" ? "one speaker" : "speakers found on this Mac")
        return parts.joined(separator: " · ")
    }

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    static func duration(_ ms: Int) -> String { SpeakerTranscriptText.timestamp(ms) }

    static func speakers(_ count: Int) -> String { "\(count) speaker\(count == 1 ? "" : "s")" }

    static func share(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    static func color(_ index: Int) -> Color { MeetingSpeakerColor.color(index) }
}
