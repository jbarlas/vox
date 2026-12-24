import AppKit
import SwiftUI
import VoxKit

/// The find bar while ⌘F is open; nothing otherwise. Observes `MeetingFind`,
/// so typing redraws the bar, not the detail around it.
struct MeetingFindBarHost: View {
    @ObservedObject var find: MeetingFind
    let transcript: SpeakerTranscript
    let canSeek: Bool
    let play: (Int) -> Void

    var body: some View {
        if find.isOpen {
            MeetingFindBar(find: find, transcript: transcript, canSeek: canSeek, play: play)
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 4)
        }
    }
}

/// Find in this transcript: the field, "3 of 12", previous and next, Done;
/// below them the speakers to search and Only Matching Lines.
///
/// Return goes to the next match, Shift-Return to the previous one,
/// ⌘Return plays from the current one, Esc closes. ⌘G and ⇧⌘G step too.
private struct MeetingFindBar: View {
    @ObservedObject var find: MeetingFind
    let transcript: SpeakerTranscript
    let canSeek: Bool
    let play: (Int) -> Void
    @FocusState private var fieldFocused: Bool

    private var hasMatches: Bool { !find.matches.isEmpty }

    /// Below this width (the window near its minimum) the bar stacks its
    /// controls instead of running past the pane.
    private static let narrowWidth: CGFloat = 380
    @State private var narrow = false

    var body: some View {
        // `AnyLayout`, not two bars: the field keeps its identity (and
        // focus) when the width crosses over.
        let rows = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        VStack(alignment: .leading, spacing: 8) {
            rows {
                HStack(spacing: 8) {
                    SearchPill(prompt: "Find in transcript", text: $find.query, focus: $fieldFocused)
                        .onSubmit(submit)
                        .onExitCommand { find.close() }
                        .frame(maxWidth: 320)
                    Text(find.countText)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(VoxTheme.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityLabel(find.countText.isEmpty ? "" : "Match \(find.countText)")
                }
                HStack(spacing: 8) {
                    stepButton("chevron.up", help: "Previous match (⇧Return)", label: "Previous match", by: -1)
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                    stepButton("chevron.down", help: "Next match (Return)", label: "Next match", by: 1)
                        .keyboardShortcut("g", modifiers: .command)
                    if canSeek {
                        Button(action: playCurrent) {
                            Image(systemName: "play.fill").font(.system(size: 10))
                        }
                        .voxButton(size: .small)
                        .disabled(!hasMatches)
                        // Only from the find field: ⌘Return in a speaker
                        // name or the notes isn't "play".
                        .keyboardShortcut(fieldFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .help("Play from this match (⌘Return)")
                        .accessibilityLabel("Play from this match")
                    }
                    Spacer(minLength: 0)
                    Button("Done") { find.close() }
                        .voxButton(size: .small)
                        // Esc closes Find from its own field only (the
                        // field's exit command); not from other fields.
                        .keyboardShortcut(fieldFocused ? .cancelAction : nil)
                }
                .fixedSize(horizontal: !narrow, vertical: false)
            }
            rows {
                if transcript.speakers.count > 1 {
                    // A long cast scrolls sideways rather than widening the bar.
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(transcript.speakers.enumerated()), id: \.element.id) { index, speaker in
                                SpeakerChip(
                                    label: speaker.label,
                                    color: MeetingFormat.color(index),
                                    selected: find.speakers?.contains(speaker.id) ?? true
                                ) {
                                    find.toggle(speaker: speaker.id, among: transcript.speakers.map(\.id))
                                }
                            }
                        }
                    }
                } else {
                    Spacer(minLength: 0)
                }
                Toggle("Only matching lines", isOn: $find.onlyMatching)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width < Self.narrowWidth } action: { narrow = $0 }
        .voxCard()
        // Esc from any of the bar's own controls (a chip, the checkbox)
        // closes it too; from other fields it doesn't.
        .onExitCommand { find.close() }
        .onAppear { fieldFocused = true }
        .onChange(of: find.focusRequest) { _, _ in fieldFocused = true }
    }

    private func stepButton(_ symbol: String, help: String, label: String, by step: Int) -> some View {
        Button {
            find.step(step)
        } label: {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
        }
        .voxButton(size: .small)
        .disabled(!hasMatches)
        .help(help)
        .accessibilityLabel(label)
    }

    /// Return or Shift-Return in the field (the field editor sends both as
    /// its action; the modifiers tell them apart). ⌘Return is the play
    /// button's shortcut, and reaches here only without one.
    private func submit() {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) {
            playCurrent()
        } else {
            find.step(flags.contains(.shift) ? -1 : 1)
        }
        fieldFocused = true
    }

    private func playCurrent() {
        guard canSeek, let segment = find.currentSegment, transcript.segments.indices.contains(segment) else { return }
        play(transcript.segments[segment].startMs)
    }
}

/// A speaker to search, on or off.
private struct SpeakerChip: View {
    let label: String
    let color: Color
    let selected: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = VoxPalette(scheme: scheme, contrast: contrast)
        Button(action: toggle) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(label).lineLimit(1)
            }
            .font(.system(size: 11.5, weight: selected ? .medium : .regular))
            .foregroundStyle(selected ? Color.primary : VoxTheme.secondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule(style: .circular).fill(selected ? VoxTheme.accent.opacity(0.15) : Color.clear))
            .overlay(Capsule(style: .circular).strokeBorder(selected ? Color.clear : VoxTheme.secondaryText.opacity(0.35), lineWidth: 1))
            // Increase Contrast: a solid edge, on or off, like other controls.
            .voxEdge(Capsule(style: .circular), palette.increased ? (selected ? VoxTheme.accent : palette.controlEdge) : nil)
            .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(selected ? "Don't search \(label)'s lines" : "Search \(label)'s lines")
        .accessibilityLabel(label)
        .accessibilityValue(selected ? "searched" : "not searched")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
