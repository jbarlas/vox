import Foundation

/// What the live-text bubble beside the pill (or the HUD) shows
/// (DESIGN.md §2 "Reconciliation", §7g, §7h). Platform-independent so the
/// hand-over from preview to final text is unit-tested.
public enum LiveBubbleContent: Equatable, Sendable {
    case hidden
    /// Recording: the preview, dimmed, with a cursor.
    case live(LivePreviewSnapshot)
    /// Recording stopped: the same text frozen (no cursor) while Vox
    /// transcribes; nothing is removed.
    case frozen(LivePreviewSnapshot)
    /// The final transcription, in solid type. `smoothing` while an LLM mode
    /// rewrites it ("Smoothing…" over the text).
    case transcribed(text: String, smoothing: Bool)
    /// What was delivered (pasted or copied), read-only. Stays
    /// `LiveBubbleStateMachine.holdSeconds`, longer while hovered.
    case delivered(text: String)

    public var isVisible: Bool { self != .hidden }
    /// Live text is click-through; only the delivered bubble takes the mouse
    /// (for hover-to-hold, Copy and ×), and even then never key focus.
    public var acceptsMouse: Bool {
        if case .delivered = self { return true }
        return false
    }
}

public enum LiveBubbleEvent: Equatable, Sendable {
    /// A dictation began. `previewOn`: a preview runs, so the bubble shows
    /// live text; otherwise nothing shows until the text is delivered.
    case began(previewOn: Bool, showsDelivered: Bool)
    case preview(LivePreviewSnapshot)
    case recordingStopped
    case transcribed(String)
    case smoothingStarted
    /// `text` is what reached the destination (the raw transcript, when the
    /// mode failed and fell back).
    case delivered(text: String)
    /// Failed outright, or cancelled: nothing was delivered.
    case ended
    case hoverChanged(Bool)
    case dismissed(generation: Int)
    case close
}

public struct LiveBubbleStateMachine: Sendable, Equatable {
    public static let holdSeconds: TimeInterval = 3

    public private(set) var content: LiveBubbleContent = .hidden
    public private(set) var generation = 0
    public private(set) var isHovered = false
    private var previewOn = false
    private var showsDelivered = false
    private var frozen: LivePreviewSnapshot?

    public init() {}

    public enum Effect: Equatable, Sendable {
        case none
        /// (Re)start the hold timer for `generation`.
        case scheduleDismiss(after: TimeInterval, generation: Int)
    }

    @discardableResult
    public mutating func send(_ event: LiveBubbleEvent) -> Effect {
        switch event {
        case .began(let preview, let delivered):
            generation += 1
            previewOn = preview
            showsDelivered = delivered
            frozen = nil
            content = .hidden
        case .preview(let snapshot):
            guard previewOn else { return .none }
            if snapshot.isFrozen {
                frozen = snapshot
                if case .live = content { content = snapshot.isEmpty ? .hidden : .frozen(snapshot) }
            } else if case .hidden = content, !snapshot.isEmpty, frozen == nil {
                content = .live(snapshot)
            } else if case .live = content {
                content = .live(snapshot)
            }
        case .recordingStopped:
            if case .live(var snapshot) = content {
                snapshot.isFrozen = true
                frozen = snapshot
                content = snapshot.isEmpty ? .hidden : .frozen(snapshot)
            }
        case .transcribed(let text):
            // Only over a bubble already up: with the preview off, nothing
            // appears before the text lands.
            guard content.isVisible, !text.isEmpty else { return .none }
            if case .delivered = content { return .none }
            content = .transcribed(text: text, smoothing: false)
        case .smoothingStarted:
            switch content {
            case .transcribed(let text, _): content = .transcribed(text: text, smoothing: true)
            case .frozen(let snapshot): content = .transcribed(text: snapshot.text, smoothing: true)
            default: break
            }
        case .delivered(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, showsDelivered || content.isVisible else {
                content = .hidden
                return .none
            }
            content = .delivered(text: trimmed)
            return isHovered ? .none : .scheduleDismiss(after: Self.holdSeconds, generation: generation)
        case .ended, .close:
            content = .hidden
            isHovered = false
        case .hoverChanged(let hovered):
            isHovered = hovered
            guard case .delivered = content else { return .none }
            // Held while hovered; leaving starts a fresh hold.
            generation += hovered ? 1 : 0
            return hovered ? .none : .scheduleDismiss(after: Self.holdSeconds, generation: generation)
        case .dismissed(let generation):
            guard generation == self.generation, !isHovered, case .delivered = content else { return .none }
            content = .hidden
        }
        return .none
    }
}

/// When the bubble panel takes the mouse: only while the pointer is over
/// the visible card, never over its transparent shadow margin, so a click
/// beside the card reaches the app beneath it.
/// - Live, frozen and transcribed text: click-through, unless it is long
///   enough to scroll and the pointer is over the card (to scroll it).
/// - The delivered bubble: whenever the pointer is over the card (hover to
///   hold, Copy, ×).
public enum BubbleMouse {
    public static func takesMouse(content: LiveBubbleContent, scrolls: Bool, pointerOverCard: Bool) -> Bool {
        guard content.isVisible, pointerOverCard else { return false }
        return content.acceptsMouse || scrolls
    }

    /// Whether the pointer's position is needed: for the delivered bubble,
    /// and for scrolling text. Short live text never takes the mouse.
    public static func watchesPointer(content: LiveBubbleContent, scrolls: Bool) -> Bool {
        content.isVisible && (content.acceptsMouse || scrolls)
    }
}
