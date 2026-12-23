import SwiftUI
import VoxKit

struct LiveBubbleRoot: View {
    @ObservedObject var model: LiveBubbleModel

    var body: some View {
        LiveBubbleCard(content: model.content, edge: model.edge, width: model.width, hovered: model.hovered, copy: model.copy, close: model.close)
            .fixedSize()
    }
}

/// The bubble: text first, at most one affordance (DESIGN.md §7h).
/// - live: settled words dimmed, the volatile tail italic, an indigo cursor;
/// - frozen: the same, no cursor (Vox is transcribing; the pill says so);
/// - transcribed: the final text in solid type, "Smoothing…" above it while
///   an LLM mode runs;
/// - delivered: the pasted text; hovering holds it and shows Copy and ×.
/// Changes between them crossfade.
struct LiveBubbleCard: View {
    let content: LiveBubbleContent
    let edge: PillPlacement.Edge
    let width: CGFloat
    var hovered = false
    var copy: () -> Void = {}
    var close: () -> Void = {}
    @Environment(\.colorScheme) private var colorScheme

    static let shadowRoom: CGFloat = 10
    private var lines: Int { BubblePlacement.maxLines(for: edge) }
    private var cardWidth: CGFloat { max(LiveBubbleLayout.minWidth, width) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            body(for: content)
                .id(crossfadeKey)
                .transition(.opacity)
        }
        .padding(.horizontal, LiveBubbleLayout.horizontalPadding)
        .padding(.vertical, 10)
        .frame(width: cardWidth, alignment: .leading)
        .background(card)
        .padding(Self.shadowRoom)
        .accessibilityElement(children: .combine)
    }

    /// Live and frozen share a key (the text freezes in place); the final
    /// text crossfades in over it.
    private var crossfadeKey: String {
        switch content {
        case .hidden: return "hidden"
        case .live, .frozen: return "preview"
        case .transcribed(let text, _), .delivered(let text): return "final:" + text
        }
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return shape
            // Opaque, so every text colour is tested on a known fill
            // (`VoxColorSpecTests.testPillBubbleText`) whatever the desktop.
            .fill(VoxTheme.bubbleFill)
            .overlay(shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.14), radius: 10, y: 3)
    }

    @ViewBuilder private func body(for content: LiveBubbleContent) -> some View {
        switch content {
        case .hidden:
            EmptyView()
        case .live(let snapshot):
            previewText(snapshot, cursor: true)
                .accessibilityLabel("Live preview: \(snapshot.text)")
        case .frozen(let snapshot):
            previewText(snapshot, cursor: false)
                .accessibilityLabel("Live preview: \(snapshot.text)")
        case .transcribed(let text, let smoothing):
            VStack(alignment: .leading, spacing: 3) {
                if smoothing {
                    Text("Smoothing…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VoxTheme.secondaryText)
                }
                finalText(text)
            }
        case .delivered(let text):
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 8) {
                    finalText(text)
                    if hovered {
                        Spacer(minLength: 0)
                        Button(action: close) {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(VoxTheme.secondaryText)
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close")
                    }
                }
                if hovered {
                    Button("Copy", action: copy)
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VoxTheme.accentText)
                }
            }
        }
    }

    private func finalText(_ text: String) -> some View {
        let fitted = LiveBubbleLayout.headTruncated(text, width: cardWidth, lines: lines)
        return Text(fitted.text)
            .font(Font(LiveBubbleLayout.font))
            .foregroundStyle(.primary)
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Settled words dimmed, the volatile tail italic and dimmer, the cursor
    /// indigo: all tested at 4.5:1 on the card fill (`VoxColorSpec`).
    private func previewText(_ snapshot: LivePreviewSnapshot, cursor: Bool) -> some View {
        let suffix = cursor ? " ▍" : ""
        let fitted = LiveBubbleLayout.headTruncated(snapshot.text, width: cardWidth, lines: lines, suffix: suffix)
        let settledWords = snapshot.settled.split(separator: " ").count
        let words = snapshot.text.split(separator: " ").map(String.init)
        let keptSettled = max(0, settledWords - fitted.dropped)
        let kept = Array(words.dropFirst(fitted.dropped))
        let settled = kept.prefix(keptSettled).joined(separator: " ")
        let volatile = kept.dropFirst(keptSettled).joined(separator: " ")
        let lead = fitted.dropped > 0 ? "…" : ""
        var text = Text(lead + settled).foregroundColor(VoxTheme.secondaryText) // contrast-ok: Text concatenation (macOS 13) needs foregroundColor, set to a tested colour
        if !volatile.isEmpty {
            text = text + Text((settled.isEmpty && lead.isEmpty ? "" : " ") + volatile)
                .italic()
                .foregroundColor(VoxTheme.previewTailText) // contrast-ok: Text concatenation (macOS 13) needs foregroundColor, set to a tested colour
        }
        if cursor {
            text = text + Text(" ▍").foregroundColor(VoxTheme.accentText) // contrast-ok: Text concatenation (macOS 13) needs foregroundColor, set to a tested colour
        }
        return text
            .font(Font(LiveBubbleLayout.font))
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
