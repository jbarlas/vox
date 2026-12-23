import SwiftUI
import VoxKit

struct LiveBubbleRoot: View {
    @ObservedObject var model: LiveBubbleModel

    var body: some View {
        LiveBubbleCard(
            content: model.content, edge: model.edge, width: model.width, viewport: model.viewport,
            hovered: model.hovered, copy: model.copy, close: model.close
        )
        .fixedSize()
    }
}

/// The bubble: text first, at most one affordance (DESIGN.md §7h).
/// - live: settled words dimmed, the volatile tail italic, an indigo cursor;
/// - frozen: the same, no cursor (Vox is transcribing; the pill says so);
/// - transcribed: the final text in solid type, "Smoothing…" above it while
///   an LLM mode runs;
/// - delivered: the pasted text; hovering holds it and shows Copy and ×.
/// Changes between them crossfade. The card is Vox's glass (`voxCard`), like
/// the window's and the popover's. Text taller than `viewport` scrolls,
/// following the newest words until the user scrolls up
/// (`BubbleScrollFollow`).
struct LiveBubbleCard: View {
    let content: LiveBubbleContent
    let edge: PillPlacement.Edge
    let width: CGFloat
    /// The text area's height and whether it scrolls (`LiveBubbleLayout.viewport`).
    var viewport: LiveBubbleLayout.Viewport
    var hovered = false
    var copy: () -> Void = {}
    var close: () -> Void = {}

    static let shadowRoom: CGFloat = 10
    static let cornerRadius: CGFloat = 12
    private var cardWidth: CGFloat { max(LiveBubbleLayout.minWidth, width) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            body(for: content)
                .id(crossfadeKey)
                .transition(.opacity)
        }
        .padding(.horizontal, LiveBubbleLayout.horizontalPadding)
        .padding(.vertical, LiveBubbleLayout.verticalPadding)
        .frame(width: cardWidth, alignment: .leading)
        .voxCard(radius: Self.cornerRadius)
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

    @ViewBuilder private func body(for content: LiveBubbleContent) -> some View {
        switch content {
        case .hidden:
            EmptyView()
        case .live(let snapshot), .frozen(let snapshot):
            // One branch for both, so freezing keeps the same scroll area
            // and the user's scroll position (a second branch would be a
            // new view that scrolls back to the bottom on appear).
            scrolling(key: snapshot.text) { previewText(snapshot, cursor: content == .live(snapshot)) }
                .accessibilityLabel("Live preview: \(snapshot.text)")
        case .transcribed(let text, let smoothing):
            VStack(alignment: .leading, spacing: LiveBubbleLayout.rowSpacing) {
                if smoothing {
                    Text("Smoothing…")
                        .font(LiveBubbleLayout.labelFont)
                        .foregroundStyle(VoxTheme.secondaryText)
                }
                scrolling(key: text) { finalText(text) }
            }
        case .delivered(let text):
            VStack(alignment: .leading, spacing: LiveBubbleLayout.rowSpacing) {
                HStack(alignment: .top, spacing: 8) {
                    scrolling(key: text) { finalText(text) }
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
                        .font(LiveBubbleLayout.labelFont)
                        .foregroundStyle(VoxTheme.accentText)
                }
            }
        }
    }

    private func scrolling<Text: View>(key: String, @ViewBuilder _ text: () -> Text) -> some View {
        BubbleScrollArea(key: key, viewport: viewport, text: text())
    }

    private func finalText(_ text: String) -> some View {
        SwiftUI.Text(text)
            .font(Font(LiveBubbleLayout.font))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Settled words dimmed, the volatile tail italic and dimmer, the cursor
    /// indigo: all tested at 4.5:1 on Vox's surfaces (`VoxColorSpec`).
    private func previewText(_ snapshot: LivePreviewSnapshot, cursor: Bool) -> some View {
        let settled = snapshot.settled
        let volatile = snapshot.volatile
        var text = SwiftUI.Text(settled).foregroundColor(VoxTheme.secondaryText) // contrast-ok: Text concatenation (macOS 13) needs foregroundColor, set to a tested colour
        if !volatile.isEmpty {
            text = text + SwiftUI.Text((settled.isEmpty ? "" : " ") + volatile)
                .italic()
                .foregroundColor(VoxTheme.previewTailText) // contrast-ok: Text concatenation (macOS 13) needs foregroundColor, set to a tested colour
        }
        if cursor {
            text = text + SwiftUI.Text(" ▍").foregroundColor(VoxTheme.accentText) // contrast-ok: Text concatenation (macOS 13) needs foregroundColor, set to a tested colour
        }
        return text
            .font(Font(LiveBubbleLayout.font))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The bubble's text, capped at `viewport.height`. Past it the text scrolls:
/// it keeps the newest words in view as they arrive, stops doing so when
/// the user scrolls up, and starts again once they are back at the bottom.
struct BubbleScrollArea<Content: View>: View {
    let key: String
    let viewport: LiveBubbleLayout.Viewport
    let text: Content
    @State private var follow = BubbleScrollFollow()

    private static var space: String { "bubble-scroll" }

    var body: some View {
        if viewport.scrolls {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        text.background(GeometryReader { geometry in
                            Color.clear.preference(
                                key: BubbleScrollMetricsKey.self,
                                value: BubbleScrollMetrics(offset: -geometry.frame(in: .named(Self.space)).minY, height: geometry.size.height)
                            )
                        })
                        Color.clear.frame(height: 0).id("end")
                    }
                }
                .coordinateSpace(name: Self.space)
                .frame(height: viewport.height)
                .modifier(BottomAnchor())
                .onPreferenceChange(BubbleScrollMetricsKey.self) { metrics in
                    follow.scrolled(offset: metrics.offset, contentHeight: metrics.height, viewportHeight: viewport.height)
                }
                .onChange(of: key) { _ in
                    if follow.isFollowing { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
        } else {
            text
        }
    }
}

private struct BubbleScrollMetrics: Equatable { var offset: CGFloat; var height: CGFloat }
private struct BubbleScrollMetricsKey: PreferenceKey {
    static let defaultValue = BubbleScrollMetrics(offset: 0, height: 0)
    static func reduce(value: inout BubbleScrollMetrics, nextValue: () -> BubbleScrollMetrics) { value = nextValue() }
}

/// macOS 14+: a scroll view that opens at the bottom (the newest words),
/// before `onAppear` gets to scroll it; offscreen renders show that too.
private struct BottomAnchor: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.defaultScrollAnchor(.bottom) } else { content }
    }
}
