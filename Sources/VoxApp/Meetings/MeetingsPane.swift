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
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.meetings) { record in
                        MeetingListRow(record: record, selected: record.id == model.selectedID) {
                            model.selectedID = record.id
                        }
                    }
                }
            }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Speaker detection").font(.system(size: 12.5, weight: .semibold))
            Text("Without it, every meeting has one speaker. Download its models once (\(DiarizationModels.sizeDescription)); they run on this Mac.")
                .font(.system(size: 11.5))
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let fraction = model.modelDownload {
                ProgressView(value: fraction).tint(VoxTheme.accent)
            } else {
                Button("Download (\(DiarizationModels.sizeDescription))…") { confirmDownload() }
                    .voxButton(size: .small)
            }
        }
        .padding(10)
        .voxCard(radius: 12)
    }

    private func confirmDownload() {
        let alert = NSAlert()
        alert.messageText = "Download speaker detection (\(DiarizationModels.sizeDescription))?"
        alert.informativeText = """
            Vox downloads \(DiarizationModels.sizeDescription) of Core ML models from Hugging Face \
            (\(DiarizationModels.repository)), checks every file's checksum, and keeps them in \
            Vox's models folder. They run on this Mac; no audio is sent anywhere.

            \(DiarizationModels.attribution)
            """
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        let handle = { (response: NSApplication.ModalResponse) in
            if response == .alertFirstButtonReturn { model.downloadModels() }
        }
        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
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
                TranscriptCard(model: model, record: record)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 24)
        }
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

private struct TranscriptCard: View {
    @ObservedObject var model: MeetingsModel
    let record: MeetingRecord

    var body: some View {
        let playing = model.playingSegment(in: record)
        let canSeek = model.hasAudio(record)
        let speakerIndex = Dictionary(uniqueKeysWithValues: record.transcript.speakers.enumerated().map { ($1.id, $0) })
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Transcript").font(VoxTheme.sectionFont).foregroundStyle(VoxTheme.headerText)
                Spacer()
                if canSeek {
                    Text("Click a line to play from there")
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                }
            }
            .padding(.horizontal, 4)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(record.transcript.segments.enumerated()), id: \.offset) { index, segment in
                    TranscriptRow(
                        label: record.transcript.label(for: segment),
                        color: MeetingFormat.color(speakerIndex[segment.speaker] ?? 0),
                        time: SpeakerTranscriptText.timestamp(segment.startMs),
                        text: segment.text,
                        current: index == playing,
                        showsDivider: index > 0,
                        seek: canSeek ? { model.play(record, fromMs: segment.startMs) } : nil
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .voxCard()
        }
    }
}

private struct TranscriptRow: View {
    let label: String
    let color: Color
    let time: String
    let text: String
    let current: Bool
    let showsDivider: Bool
    let seek: (() -> Void)?
    @State private var hovering = false

    var body: some View {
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
                Text(text)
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
