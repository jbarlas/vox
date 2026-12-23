import SwiftUI
import VoxKit

/// Vox window › History: what you dictated.
/// Each row leads with the text that was pasted or copied, with Copy on
/// hover; clicking a row expands it to the full text, whisper's original
/// transcript when it differs, the summary and topic, and "Move to
/// category…". Text comes from session history, on this Mac only.
struct RecentSessionsCard: View {
    @ObservedObject var model: InsightsModel
    /// Content width, to shorten the search placeholder when narrow.
    let width: CGFloat
    /// Rows listed (offscreen renders show fewer).
    var shown = Self.shown
    /// History: offer "Show more", which calls `onShowMore`.
    var showsMore = false
    var onShowMore: () -> Void = {}
    /// History puts the title and search in its own header instead.
    var showsHeader = true

    static let shown = 50

    var body: some View {
        InsightsCard(large: !showsHeader) {
            if showsHeader {
            HStack(spacing: 12) {
                Text("Recent sessions").font(.headline).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                if let filter = model.categoryFilter {
                    FilterChip(label: filter) { model.categoryFilter = nil }
                }
                VoxTextField(width < 560 ? "Search" : "Search your dictations", text: $model.searchQuery)
                    .voxField()
                    .frame(minWidth: 120, maxWidth: 220)
                    .onChange(of: model.searchQuery) { _ in model.searchChanged() }
            }
            }
            if model.recent.isEmpty {
                Text(model.searchQuery.isEmpty && model.categoryFilter == nil && model.appFilter == nil ? "No dictations in this range." : "No matches.")
                    .foregroundStyle(VoxTheme.secondaryText)
                    .padding(.vertical, 8)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    let items = Array(model.recent.prefix(shown))
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let day = InsightsFormat.dayHeader(item.row.startedAt)
                        if index == 0 || InsightsFormat.dayHeader(items[index - 1].row.startedAt) != day {
                            Text(day.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(VoxTheme.secondaryText)
                                .padding(.top, index == 0 ? 2 : 12)
                                .padding(.bottom, 4)
                        }
                        RecentSessionRow(item: item, model: model, query: model.searchQuery)
                    }
                }
                .coordinateSpace(name: RowTextFrameKey.space)
            }
            footer
        }
        .sheet(item: $model.flagging) { item in
            FlagSheet(model: model, item: item) { model.flagging = nil }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if model.listedCount > shown {
                Text("Showing \(min(shown, model.recent.count)) of \(InsightsFormat.number(model.listedCount))")
                if showsMore, model.recent.count > shown {
                    Button("Show more") { onShowMore() }
                        .voxLink()
                } else if showsMore {
                    Text("· narrow the range or search to see older ones")
                }
            }
            Spacer(minLength: 0)
            if model.isAnalyzing {
                ProgressView().controlSize(.small)
                Text("Analyzing…")
            } else if model.waitingMessage != nil {
                Text("Waiting for a quiet moment")
                    .help(model.waitingMessage ?? "")
            }
        }
        .font(.caption)
        .foregroundStyle(VoxTheme.secondaryText)
    }
}

private struct RecentSessionRow: View {
    let item: InsightsSessionItem
    @ObservedObject var model: InsightsModel
    let query: String
    @State private var hovering = false
    @State private var tab: InsightsSessionText.Tab = .pasted
    @State private var copied = false
    /// "Edit as Ideal…" is open, with the draft being written.
    @State private var editingIdeal = false
    @State private var idealDraft = ""
    /// The saved revision the editor opened on (nil: none was saved).
    @State private var idealOpenedRevision: Int?

    private var expanded: Bool { model.expandedSession == item.id }
    private var flagged: FlaggedIssue? { model.issues[item.id] }
    /// Only a session still in history can be flagged (FR-7.1).
    private var canFlag: Bool { item.text != nil }
    private var ideal: String? { model.ideals[item.id]?.ideal }
    private var hovered: Bool { hovering || model.previewHover == item.id }

    /// The search hits only whisper's original (a word the mode changed).
    private var matchesOnlyOriginal: Bool { item.text?.matchesOnlyOriginal(query) ?? false }

    var body: some View {
        Group {
            if expanded { expandedBody } else { collapsedBody }
        }
        .modifier(RowKeys(expanded: expanded, previewRing: model.previewFocus == item.id, toggle: toggle))
        .accessibilityAction(named: expanded ? "Collapse" : "Expand") { toggle() }
        .onAppear {
            if let preview = model.previewTab, expanded { tab = preview } else if expanded, matchesOnlyOriginal { tab = .original }
            if model.previewIdealEdit == item.id { beginIdealEdit() }
        }
    }

    // MARK: Collapsed

    private var collapsedBody: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                leadText
                if matchesOnlyOriginal, let snippet = item.text?.originalSnippet(around: query) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("Matched in original:").fontWeight(.medium)
                        Text(InsightsHighlight.attributed(snippet, query: query)).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                }
                SessionMeta(item: item, flagged: flagged != nil, isIdeal: ideal != nil)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: RowTextFrameKey.self, value: [item.id: proxy.frame(in: .named(RowTextFrameKey.space))])
            })
            // A fixed slot, empty until hover, so hovering never re-wraps
            // the text (checked by --check-hover-layout).
            copySlot(visible: hovered)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? Color.primary.opacity(0.06) : .clear))
        .overlay(alignment: .bottom) {
            if !hovered { Divider().padding(.horizontal, 8) }
        }
        .padding(.horizontal, -8)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { toggle() }
        .contextMenu { contextMenu }
    }

    @ViewBuilder
    private var leadText: some View {
        if let text = item.text {
            Text(InsightsHighlight.attributed(InsightsFormat.oneLine(text.pasted), query: query))
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        } else if item.textMissing != nil {
            HStack(spacing: 5) {
                Image(systemName: "eye.slash").imageScale(.small)
                Text("Text not kept").italic()
                if let summary = item.analysis?.summary { Text("· " + summary).lineLimit(1) }
            }
            .foregroundStyle(VoxTheme.secondaryText)
        } else {
            // Session history not read yet.
            Text(item.analysis?.summary ?? " ").foregroundStyle(VoxTheme.secondaryText).lineLimit(1)
        }
    }

    @ViewBuilder
    private var contextMenu: some View {
        if let text = item.text {
            Button("Copy") { copy(text.pasted) }
            if text.showsSwitch { Button("Copy Original Transcript") { copy(text.text(for: .original)) } }
        }
        Button(expanded ? "Collapse" : "Show Details") { toggle() }
        if flagged != nil {
            Divider()
            Button("Unflag") { model.unflag(item.id) }
        } else if canFlag {
            Divider()
            Button("Flag as Wrong…") { model.flagging = item }
        }
        if ideal != nil || model.canMarkIdeal(item) { Divider() }
        if ideal != nil {
            Button("Remove Ideal") { model.removeIdeal(item.id) }
        } else if model.canMarkIdeal(item) {
            Button("Mark as Ideal") { model.saveIdeal(item) }
        }
    }

    // MARK: Expanded

    /// Expanded, the row keeps the collapsed row's insets, so Copy sits in
    /// exactly the slot the hover Copy uses (checked by
    /// --check-hover-layout). Clicking the header, the summary line or the
    /// row's background collapses it again. The toggle is never on an
    /// ancestor of the selectable text, so selecting text can't collapse
    /// the row, and the switch, Copy and Move to category… take their own
    /// clicks before the header's or footer's tap.
    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                SessionMeta(item: item, flagged: flagged != nil, isIdeal: ideal != nil).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { toggle() }
                // Left of Copy, so Copy keeps the hover slot; the meta line
                // truncates to make room.
                if flagged == nil, canFlag {
                    Button {
                        model.flagging = item
                    } label: {
                        Label("Flag", systemImage: "flag")
                    }
                    .voxButton(.secondary, size: .small)
                    .fixedSize()
                    .help("Flag as wrong: keep a copy of this dictation to see what went wrong.")
                    .accessibilityLabel("Flag as wrong")
                }
                copySlot(visible: true)
            }
            if editingIdeal {
                idealEditor
            } else if let text = item.text {
                textBlock(text)
                idealBar
            } else {
                notKept
            }
            if let flagged {
                FlaggedIssueBox(flagged: flagged) { model.unflag(item.id) }
            }
            if model.recordedSessions.contains(item.id) {
                RecordingControls(item: item, model: model)
            }
            HStack(spacing: 8) {
                // The summary and topic toggle the row; the menu takes its
                // own clicks.
                HStack(spacing: 8) {
                    if let summary = item.analysis?.summary {
                        Text(summary).font(.caption).foregroundStyle(VoxTheme.secondaryText).lineLimit(2)
                    }
                if let topic = item.analysis?.topic, !topic.isEmpty {
                    Text(topic)
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .overlay(Capsule().strokeBorder(.secondary.opacity(0.4)))
                        .fixedSize()
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
                .onTapGesture { toggle() }
                if item.analysis?.status == .analyzed {
                    Menu {
                        ForEach(model.settings.categoryList, id: \.self) { name in
                            Button {
                                model.setCategory(item.id, to: name)
                            } label: {
                                if name == item.category { Label(name, systemImage: "checkmark") } else { Text(name) }
                            }
                        }
                    } label: {
                        Label("Move to category…", systemImage: "folder")
                    }
                    .voxMenuText()
                    .help("Fixes your stats. If the LLM chose the category, it also counts as the model's miss.")
                }
            }
        }
        .padding(.top, 7)
        .padding(.bottom, 12)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06))
                // Only where nothing in front takes the click: the margins
                // and the gaps between parts.
                .onTapGesture { toggle() }
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(InsightsCategoryColor.color(item.category))
                .frame(width: 3)
                .padding(.vertical, 10)
                .offset(x: -1)
        }
        .padding(.horizontal, -8)
        .padding(.bottom, RowKeys.expandedSpacingBelow)
    }

    /// The tab whose text Copy takes.
    private func shownTab(_ text: InsightsSessionText) -> InsightsSessionText.Tab {
        text.showsSwitch ? tab : .pasted
    }

    /// The trailing Copy slot shared by both states: always reserved, the
    /// button shown on hover (collapsed) or always (expanded).
    private func copySlot(visible: Bool) -> some View {
        Color.clear
            .frame(width: CopyIconButton.size, height: CopyIconButton.size)
            .overlay {
                if visible, let text = item.text {
                    let shown = expanded ? shownTab(text) : .pasted
                    CopyIconButton(copied: copied, label: shown == .original ? "Copy original transcript" : "Copy") {
                        copy(text.text(for: shown))
                    }
                }
            }
            .background(GeometryReader { proxy in
                Color.clear.preference(key: CopySlotFrameKey.self, value: [item.id: proxy.frame(in: .named(RowTextFrameKey.space))])
            })
    }

    private func textBlock(_ text: InsightsSessionText) -> some View {
        let shown = shownTab(text)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if text.showsSwitch {
                    PillPicker(
                        label: "Text shown",
                        items: [(.pasted, "Pasted text"), (InsightsSessionText.Tab.original, "Original transcript")],
                        selection: $tab
                    )
                    .help("Pasted text: what Vox pasted or copied")
                } else {
                    Text(text.modeFailure != nil ? "Pasted or copied · original transcript" : "Pasted or copied")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(VoxTheme.secondaryText)
                        .textCase(.uppercase)
                }
                Spacer(minLength: 0)
            }
            Text(InsightsHighlight.attributed(text.text(for: shown), query: query))
                .foregroundStyle(shown == .original ? VoxTheme.secondaryText : Color.primary)
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(VoxTheme.textWell))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
            if let note = text.modeFailureNote {
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.warningText)
            } else if !text.showsSwitch {
                Text(item.row.modeKind == .raw || item.row.mode == "raw"
                    ? "Raw mode pastes the transcript as is."
                    : "Only the delivered text is in session history for this dictation.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            } else if shown == .original, let model = text.retranscribedWith {
                Text("Re-transcribed with \(model), replacing what Vox heard at the time. The pasted text is unchanged.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            } else if shown == .original {
                Text("What Vox heard, before the \(InsightsFormat.modeName(item.row.mode ?? "selected")) mode cleaned it up.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            }
        }
    }

    // MARK: Ideal output

    /// Mark as Ideal / Edit as Ideal…, or the saved ideal's controls.
    @ViewBuilder
    private var idealBar: some View {
        if model.canEditIdeal(item) {
            HStack(spacing: 8) {
                if let ideal {
                    Label("Ideal saved", systemImage: "star.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(VoxTheme.accentText)
                    if ideal != item.text?.pasted {
                        Text("· differs from the pasted text").font(.caption).foregroundStyle(VoxTheme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    Button("Edit Ideal…") { beginIdealEdit() }.voxButton(size: .small)
                    Button("Remove") { model.removeIdeal(item.id) }.voxButton(size: .small)
                } else {
                    Text("Ideal outputs show Vox's evaluation what \(InsightsFormat.modeName(model.idealMode(for: item))) should produce. They stay on this Mac.")
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Edit as Ideal…") { beginIdealEdit() }.voxButton(size: .small)
                    if model.canMarkIdeal(item) {
                        Button {
                            model.saveIdeal(item)
                        } label: {
                            Label("Mark as Ideal", systemImage: "star")
                        }
                        .voxButton(.primary, size: .small)
                        .help("The pasted text is exactly what you wanted")
                    }
                }
            }
            if let error = model.idealError {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(VoxTheme.warningText)
            }
        }
    }

    private var idealEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Ideal output for \(InsightsFormat.modeName(model.idealMode(for: item)))")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(VoxTheme.secondaryText)
                .textCase(.uppercase)
            if let original = item.text?.original ?? item.text?.pasted {
                Text("You said: " + original)
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            TextEditor(text: $idealDraft)
                .voxEditor()
                .frame(minHeight: 72)
                .accessibilityLabel("Ideal output")
            HStack(spacing: 8) {
                Text("Write what the mode should have produced. Stays on this Mac; deleted when you clear history.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Cancel") { editingIdeal = false }.voxButton(size: .small)
                    .keyboardShortcut(.cancelAction)
                Button("Save as Ideal") {
                    model.saveIdeal(item, text: idealDraft, openedRevision: idealOpenedRevision)
                    editingIdeal = false
                }
                .voxButton(.primary, size: .small)
                .disabled(idealDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func beginIdealEdit() {
        idealDraft = ideal ?? item.text?.pasted ?? ""
        idealOpenedRevision = model.ideals[item.id]?.revision
        editingIdeal = true
    }

    private var notKept: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "eye.slash").foregroundStyle(VoxTheme.secondaryText)
            VStack(alignment: .leading, spacing: 3) {
                Text("Text not kept").font(.callout.weight(.medium))
                Text(item.textMissing?.message ?? "").font(.caption).foregroundStyle(VoxTheme.secondaryText)
                Text("Vox still has the summary, category and stats; there's nothing to copy.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .foregroundStyle(VoxTheme.secondaryText.opacity(0.5)) // contrast-ok: dashed border, not text
        )
    }

    // MARK: Actions

    private func toggle() {
        withAnimation(.easeOut(duration: 0.15)) {
            model.expandedSession = expanded ? nil : item.id
        }
        // Open where the search matched.
        tab = matchesOnlyOriginal ? .original : .pasted
    }

    private func copy(_ text: String) {
        model.copy(text)
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            copied = false
        }
    }
}

/// A kept recording: Play, and "Re-transcribe with…" an installed model.
/// The result shows under the session's text, compared with its original
/// transcript; it replaces nothing unless the user says so.
private struct RecordingControls: View {
    let item: InsightsSessionItem
    @ObservedObject var model: InsightsModel

    private var playing: Bool { model.playing == item.id }
    private var result: Retranscription? { model.retranscriptions[item.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { model.togglePlayback(item.id) } label: {
                    Label(playLabel, systemImage: playing ? "stop.fill" : "play.fill")
                        .monospacedDigit()
                }
                .help(playing ? "Stop playback" : "Play the recording")
                Menu {
                    ForEach(model.installedModels, id: \.self) { name in
                        Button(name) { model.retranscribe(item.id, with: name) }
                    }
                } label: {
                    Label("Re-transcribe with…", systemImage: "waveform")
                }
                .fixedSize()
                .disabled(model.installedModels.isEmpty || model.isRetranscribing)
                .help(model.installedModels.isEmpty
                    ? "No models installed"
                    : model.isRetranscribing
                        ? "Another re-transcription is running"
                        : "Runs this recording through Vox again with another installed model. Your text stays as it is.")
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            if let result {
                RetranscriptionBox(result: result, original: original, onCopy: { model.copy($0) },
                    onReplace: { model.replaceOriginal(item.id) }, onDismiss: { model.dismissRetranscription(item.id) })
            }
        }
    }

    /// The re-transcription is raw Vox output, so it is compared with the
    /// session's original transcript, not the mode's output.
    private var original: String {
        item.text.map { $0.original ?? $0.pasted } ?? ""
    }

    private var playLabel: String {
        let base = playing ? "Stop" : "Play"
        guard let ms = item.row.audioMs, ms > 0 else { return base }
        let seconds = Int((Double(ms) / 1000).rounded())
        return "\(base) \(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }
}

private struct RetranscriptionBox: View {
    let result: Retranscription
    let original: String
    let onCopy: (String) -> Void
    let onReplace: () -> Void
    let onDismiss: () -> Void
    @State private var confirmingReplace = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Re-transcribed with \(result.model)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(VoxTheme.secondaryText)
                    .textCase(.uppercase)
                if case .done(let text) = result.state {
                    Text("· " + Self.summary(WordDiff.score(reference: original, hypothesis: text)))
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                }
                Spacer(minLength: 0)
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(VoxIconButtonStyle())
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
            }
            switch result.state {
            case .running:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Re-transcribing…").foregroundStyle(VoxTheme.secondaryText)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(box)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.warningText)
            case .done(let text):
                Text(Self.diff(reference: original, hypothesis: text))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(box)
                HStack(spacing: 8) {
                    Text("Highlighted: new words. Struck through: words only in the original transcript.")
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                    Spacer(minLength: 0)
                    Button("Copy") { onCopy(text) }
                    Button("Replace original transcript…") { confirmingReplace = true }
                }
                .controlSize(.small)
            }
        }
        .confirmationDialog("Replace the original transcript?", isPresented: $confirmingReplace) {
            Button("Replace with \(result.model)'s text") { onReplace() }
        } message: {
            Text("Session history keeps this text as the session's original transcript instead. The pasted text stays exactly what was pasted at the time.")
        }
    }

    private var box: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(VoxTheme.textWell)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VoxTheme.accent.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }

    static func summary(_ score: WordDiff.Score) -> String {
        if score.edits == 0 { return "same words as the original" }
        return "\(score.edits) word\(score.edits == 1 ? "" : "s") differ\(score.edits == 1 ? "s" : "") from the original"
    }

    /// The new text with changed words highlighted and dropped words struck
    /// through, inline.
    static func diff(reference: String, hypothesis: String) -> AttributedString {
        var result = AttributedString()
        for (index, op) in WordDiff.align(reference: reference, hypothesis: hypothesis).enumerated() {
            if index > 0 { result += AttributedString(" ") }
            switch op {
            case .same(let word):
                result += AttributedString(word)
            case .insert(let word):
                result += added(word)
            case .substitute(let old, let new):
                result += removed(old) + AttributedString(" ") + added(new)
            case .delete(let word):
                result += removed(word)
            }
        }
        return result
    }

    private static func added(_ word: String) -> AttributedString {
        var text = AttributedString(word)
        text.backgroundColor = VoxTheme.addedFill
        return text
    }

    private static func removed(_ word: String) -> AttributedString {
        var text = AttributedString(word)
        text.strikethroughStyle = .single
        text.foregroundColor = VoxTheme.secondaryText // contrast-ok: AttributedString's attribute, set to the tested colour
        return text
    }
}

/// time · app · mode · category dot (or why there's no category).
private struct SessionMeta: View {
    let item: InsightsSessionItem
    var flagged = false
    var isIdeal = false

    var body: some View {
        HStack(spacing: 5) {
            if flagged {
                Label("Flagged", systemImage: "flag.fill")
                    .foregroundStyle(VoxTheme.warningText)
                Text("·")
            }
            Text(parts.joined(separator: " · "))
            if isIdeal {
                Text("·")
                Label("Ideal", systemImage: "star.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(VoxTheme.accentText)
                    .accessibilityLabel("Saved as an ideal output")
            }
            if let category = item.category {
                Text("·")
                Circle().fill(InsightsCategoryColor.color(category)).frame(width: 7, height: 7)
                Text(category)
                if item.analysis?.categorySource == .user {
                    Image(systemName: "pencil").imageScale(.small).accessibilityLabel("Set by you")
                }
            } else if let note = analysisNote {
                Text("· " + note)
            }
            if let label = item.text?.modeFailureLabel {
                Text("·")
                Label(label, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(VoxTheme.warningText)
                    .help(item.text?.modeFailure ?? "")
            }
        }
        .font(.caption)
        .foregroundStyle(VoxTheme.secondaryText)
        .lineLimit(1)
    }

    private var parts: [String] {
        var parts = [InsightsFormat.clock(item.row.startedAt)]
        if let app = item.row.app?.name {
            parts.append(app)
        } else if item.row.source == .popover {
            parts.append("Popover")
        } else if item.row.source == .pill {
            parts.append("Vox pill")
        } else if item.row.source == .cli {
            parts.append("Command line")
        }
        if let mode = item.row.mode { parts.append(InsightsFormat.modeName(mode)) }
        return parts
    }

    private var analysisNote: String? {
        switch item.analysis?.status {
        case .failed?: "analysis failed"
        case .analyzed?, .skipped?: nil
        case .retry?, nil: "not analysed yet"
        }
    }
}

/// The collapsed row's Copy: icon only, in the row's reserved trailing slot.
private struct CopyIconButton: View {
    static let size: CGFloat = 24
    let copied: Bool
    var label = "Copy"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VoxTheme.accentText)
                .frame(width: Self.size, height: Self.size)
                .background(RoundedRectangle(cornerRadius: 5).fill(VoxTheme.accent.opacity(0.15)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied" : label)
    }
}

/// Where each row's Copy slot sits, collapsed or expanded, so the offscreen
/// check can prove Copy doesn't move when a row expands.
struct CopySlotFrameKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Return or Space toggles the focused row; Escape collapses it.
///
/// The system focus effect is off (it draws a hard rectangle around the
/// whole row, text included), so the row draws its own rounded ring: only
/// when focus arrived from the keyboard (Tab), not when a click focused it,
/// so clicking a row to expand it doesn't leave a ring behind. The ring is an
/// overlay and never changes the row's layout.
private struct RowKeys: ViewModifier {
    let expanded: Bool
    /// Offscreen renders: draw the ring without focus.
    var previewRing = false
    let toggle: () -> Void
    @FocusState private var focused: Bool
    @State private var showsRing = false
    /// Like the system focus ring, it's hidden while the window isn't key.
    @Environment(\.controlActiveState) private var activeState

    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .overlay(
                    // The row's hover/expanded background extends 8pt
                    // past its text on each side; the ring follows it. An
                    // expanded row keeps 4pt of spacing below its card,
                    // outside the background, so the ring stops short of it.
                    RoundedRectangle(cornerRadius: expanded ? 8 : 6)
                        .strokeBorder(VoxTheme.accent.opacity(0.8), lineWidth: 2)
                        .padding(.horizontal, -8)
                        .padding(.bottom, expanded ? Self.expandedSpacingBelow : 0)
                        .opacity(previewRing || (focused && showsRing && activeState != .inactive) ? 1 : 0) // contrast-ok: focus ring shown or hidden, not text
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                )
                .onChange(of: focused) { _, isFocused in
                    showsRing = isFocused && Self.focusCameFromKeyboard
                }
                .onKeyPress(phases: .down) { _ in
                    // A key pressed on the focused row means the user is on
                    // the keyboard now; show where they are.
                    if focused { showsRing = true }
                    return .ignored
                }
                .onKeyPress(keys: [.return, .space]) { _ in
                    toggle()
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard expanded else { return .ignored }
                    toggle()
                    return .handled
                }
        } else {
            content
                .focusable()
                .onExitCommand { if expanded { toggle() } }
        }
    }

    /// `expandedBody`'s `.padding(.bottom, 4)`, outside its card.
    static let expandedSpacingBelow: CGFloat = 4

    /// Focus moved during a key event (Tab / Shift-Tab), not a click.
    static var focusCameFromKeyboard: Bool {
        guard let event = NSApp.currentEvent else { return false }
        return event.type == .keyDown || event.type == .keyUp
    }
}

/// Where each collapsed row's text sits, so the offscreen renders can check
/// that hovering a row never moves or re-wraps its text.
struct RowTextFrameKey: PreferenceKey {
    static let space = "recentSessions"
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct FilterChip: View {
    let label: String
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(InsightsCategoryColor.color(label)).frame(width: 7, height: 7)
            Text(label).lineLimit(1)
            Button(action: onClear) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(VoxTheme.secondaryText)
                .help("Show all categories")
                .accessibilityLabel("Clear the \(label) filter")
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(VoxTheme.accent.opacity(0.15)))
        .fixedSize()
    }
}

/// Search matches, highlighted.
enum InsightsHighlight {
    static func attributed(_ text: String, query: String) -> AttributedString {
        var result = AttributedString(text)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return result }
        var start = result.startIndex
        while start < result.endIndex, let range = result[start...].range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[range].backgroundColor = VoxTheme.highlightFill
            start = range.upperBound
        }
        return result
    }
}
