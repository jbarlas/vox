import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Geometry for the persistent Vox pill and the text bubble anchored to it
/// (DESIGN.md §7a, §7b). Cocoa screen coordinates (origin bottom-left, y up),
/// pure so it is tested without displays.
public enum PillPlacement {
    public enum Edge: String, Codable, Equatable, Sendable {
        case top, bottom, left, right

        public var isSide: Bool { self == .left || self == .right }
    }

    /// Dropped this close to an edge, the pill snaps flush to it; to a left
    /// or right edge, it also turns vertical.
    public static let snapDistance: CGFloat = 24
    /// Gap between a snapped pill and its edge.
    public static let edgeMargin: CGFloat = 6

    /// The edge the pill is nearest, which is where the bubble's "away from
    /// the edge" side is.
    public static func nearestEdge(of frame: CGRect, in visible: CGRect) -> Edge {
        let distances: [(Edge, CGFloat)] = [
            (.bottom, frame.minY - visible.minY),
            (.top, visible.maxY - frame.maxY),
            (.left, frame.minX - visible.minX),
            (.right, visible.maxX - frame.maxX),
        ]
        return distances.min { $0.1 < $1.1 }!.0
    }

    /// Whether a pill whose frame is `frame` should be vertical: within
    /// `snapDistance` of the left or right edge.
    public static func isVertical(_ frame: CGRect, in visible: CGRect) -> Bool {
        frame.minX - visible.minX <= snapDistance || visible.maxX - frame.maxX <= snapDistance
    }

    /// Keeps `frame` inside `visible` (clear of the menu bar and the Dock).
    public static func clamp(_ frame: CGRect, in visible: CGRect, inset: CGFloat = 0) -> CGRect {
        let area = visible.insetBy(dx: inset, dy: inset)
        var result = frame
        result.size.width = min(frame.width, area.width)
        result.size.height = min(frame.height, area.height)
        result.origin.x = min(max(frame.minX, area.minX), area.maxX - result.width)
        result.origin.y = min(max(frame.minY, area.minY), area.maxY - result.height)
        return result
    }

    /// Where a dropped pill settles: clamped inside the display, and pulled
    /// flush (with `edgeMargin`) to any edge it was dropped within
    /// `snapDistance` of.
    public static func settle(_ frame: CGRect, in visible: CGRect) -> CGRect {
        var result = clamp(frame, in: visible)
        if result.minX - visible.minX <= snapDistance { result.origin.x = visible.minX + edgeMargin }
        if visible.maxX - result.maxX <= snapDistance { result.origin.x = visible.maxX - edgeMargin - result.width }
        if result.minY - visible.minY <= snapDistance { result.origin.y = visible.minY + edgeMargin }
        if visible.maxY - result.maxY <= snapDistance { result.origin.y = visible.maxY - edgeMargin - result.height }
        return clamp(result, in: visible)
    }

    /// The pill's remembered spot: its centre as fractions of the display's
    /// visible frame, so it survives a resolution change.
    public struct Position: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }

        public init(frame: CGRect, in visible: CGRect) {
            x = visible.width > 0 ? Double((frame.midX - visible.minX) / visible.width) : 0.5
            y = visible.height > 0 ? Double((frame.midY - visible.minY) / visible.height) : 0
        }

        /// A `size` frame centred on this spot, settled inside `visible`.
        public func frame(size: CGSize, in visible: CGRect) -> CGRect {
            let center = CGPoint(x: visible.minX + CGFloat(x) * visible.width, y: visible.minY + CGFloat(y) * visible.height)
            let frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
            return PillPlacement.settle(frame, in: visible)
        }

        /// Bottom centre, above the Dock: where the pill first appears, and
        /// where it goes when its display is gone.
        public static let bottomCenter = Position(x: 0.5, y: 0)
    }

    /// Where the pill and its bubble may sit on a display: its visible frame
    /// (clear of the menu bar and the Dock), and also clear of a notch's
    /// camera housing (`safeAreaTop`, from `NSScreen.safeAreaInsets`), which
    /// the visible frame includes when the menu bar is set to hide.
    public static func usableArea(visible: CGRect, screen: CGRect, safeAreaTop: CGFloat = 0) -> CGRect {
        var area = visible
        let safeMaxY = screen.maxY - max(0, safeAreaTop)
        if area.maxY > safeMaxY { area.size.height = max(0, safeMaxY - area.minY) }
        return area
    }

    /// The display a pill (or a dropped panel) belongs to: the one holding
    /// its centre; else the one it overlaps most; else the nearest. Clamping
    /// always uses this one display's area, never another's.
    public static func displayIndex(for frame: CGRect, in displays: [CGRect]) -> Int? {
        guard !displays.isEmpty else { return nil }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let index = displays.firstIndex(where: { $0.contains(center) }) { return index }
        let overlaps = displays.map { d -> CGFloat in
            let i = d.intersection(frame)
            return i.isNull ? 0 : i.width * i.height
        }
        if let best = overlaps.indices.max(by: { overlaps[$0] < overlaps[$1] }), overlaps[best] > 0 { return best }
        func distance(_ d: CGRect) -> CGFloat {
            let dx = max(d.minX - center.x, 0, center.x - d.maxX)
            let dy = max(d.minY - center.y, 0, center.y - d.maxY)
            return dx * dx + dy * dy
        }
        return displays.indices.min { distance(displays[$0]) < distance(displays[$1]) }
    }

    /// A pill keeps its spot per display, keyed by the display's ID and its
    /// name (an ID alone can be reused for a different monitor).
    public static func displayKey(id: UInt32, name: String) -> String { "\(id)|\(name)" }

    /// Resizing the pill (idle → hover → recording) keeps it anchored on the
    /// side that faces its edge, so it never creeps off a snapped edge: a
    /// bottom pill grows up, a right-edge pill grows left, one in the middle
    /// grows from its centre.
    public static func resize(_ frame: CGRect, to size: CGSize, in visible: CGRect) -> CGRect {
        var result = CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
        let snap = snapDistance
        if frame.minX - visible.minX <= snap { result.origin.x = frame.minX }
        else if visible.maxX - frame.maxX <= snap { result.origin.x = frame.maxX - size.width }
        if frame.minY - visible.minY <= snap { result.origin.y = frame.minY }
        else if visible.maxY - frame.maxY <= snap { result.origin.y = frame.maxY - size.height }
        return clamp(result, in: visible)
    }
}

/// Where the text bubble goes relative to the pill (DESIGN.md §7b).
public enum BubblePlacement {
    public static let gap: CGFloat = 8
    public static let inset: CGFloat = 8

    /// ≤ 360 pt and 3 lines above or below a horizontal pill; ≤ 260 pt and
    /// 5 lines beside a vertical one.
    public static func maxWidth(for edge: PillPlacement.Edge) -> CGFloat { edge.isSide ? 260 : 360 }
    public static func maxLines(for edge: PillPlacement.Edge) -> Int { edge.isSide ? 5 : 3 }

    /// The text area's height: the text's own height up to `maxLines` lines,
    /// and never more than the room on the bubble's side of the pill (minus
    /// the card's `chrome`: padding, the "Smoothing…" or Copy row). Taller
    /// text scrolls inside it (`scrolls`).
    public static func textViewport(
        contentHeight: CGFloat, lineHeight: CGFloat, chrome: CGFloat,
        pill: CGRect, edge: PillPlacement.Edge, in visible: CGRect
    ) -> (height: CGFloat, scrolls: Bool) {
        let area = visible.insetBy(dx: inset, dy: inset)
        let room: CGFloat
        switch edge {
        case .bottom, .top: room = max(area.maxY - pill.maxY, pill.minY - area.minY) - gap
        case .left, .right: room = area.height
        }
        let cap = max(lineHeight, min(lineHeight * CGFloat(maxLines(for: edge)), room - chrome))
        let height = min(contentHeight, cap).rounded(.up)
        return (max(height, min(lineHeight, cap)), contentHeight > cap + 0.5)
    }

    /// The bubble's frame for a pill at `pill` nearest `edge`. Above a
    /// bottom pill, below a top one, beside a side one (vertically centred);
    /// the opposite side if the preferred one doesn't fit. Clamped inside the
    /// display by sliding along the edge, never by shrinking. The side next
    /// to the pill is fixed, so a growing bubble grows away from the pill and
    /// the text beside it never jumps.
    public static func frame(size: CGSize, pill: CGRect, edge: PillPlacement.Edge, in visible: CGRect) -> CGRect {
        let area = visible.insetBy(dx: inset, dy: inset)
        var frame = CGRect(origin: .zero, size: size)
        switch edge {
        case .bottom, .top:
            frame.origin.x = pill.midX - size.width / 2
            let above = pill.maxY + gap
            let below = pill.minY - gap - size.height
            let fitsAbove = above + size.height <= area.maxY
            let fitsBelow = below >= area.minY
            if edge == .bottom {
                frame.origin.y = fitsAbove || !fitsBelow ? above : below
            } else {
                frame.origin.y = fitsBelow || !fitsAbove ? below : above
            }
        case .left, .right:
            frame.origin.y = pill.midY - size.height / 2
            let right = pill.maxX + gap
            let left = pill.minX - gap - size.width
            let fitsRight = right + size.width <= area.maxX
            let fitsLeft = left >= area.minX
            if edge == .left {
                frame.origin.x = fitsRight || !fitsLeft ? right : left
            } else {
                frame.origin.x = fitsLeft || !fitsRight ? left : right
            }
        }
        return PillPlacement.clamp(frame, in: area)
    }
}


/// Whether the bubble's scrolling text follows the newest words. On while
/// dictating; scrolling up pauses it, scrolling back to the bottom resumes
/// it. Text growing under a still scroll position changes nothing, so new
/// words never read as "the user scrolled away".
public struct BubbleScrollFollow: Equatable, Sendable {
    /// Within this of the end counts as at the bottom.
    public static let bottomTolerance: CGFloat = 6

    public private(set) var isFollowing = true
    private var lastOffset: CGFloat?

    public init() {}

    /// `offset`: how far the text is scrolled from its top.
    public mutating func scrolled(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
        defer { lastOffset = offset }
        guard let last = lastOffset, abs(offset - last) > 0.5 else { return }
        isFollowing = contentHeight - viewportHeight - offset <= Self.bottomTolerance
    }

    /// A new dictation (or bubble) starts at the bottom, following.
    public mutating func reset() {
        isFollowing = true
        lastOffset = nil
    }
}
