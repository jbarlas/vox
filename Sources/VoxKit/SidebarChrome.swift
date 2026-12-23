import CoreGraphics

/// Where the window's traffic lights sit relative to the floating sidebar
/// panel. They must sit on the panel's glass, clear of its rounded corner,
/// as in Apple's Liquid Glass apps; checked offscreen against the real
/// window by `--check-window-presence`.
public enum SidebarChrome {
    /// Whether `rect` lies inside the rounded rectangle `panel` (corner
    /// `radius`), at least `margin` from its edge. Both in one coordinate
    /// space, either orientation.
    public static func contains(panel: CGRect, radius: CGFloat, _ rect: CGRect, margin: CGFloat = 0) -> Bool {
        let inner = panel.insetBy(dx: margin, dy: margin)
        guard inner.contains(rect) else { return false }
        let r = max(0, radius - margin)
        guard r > 0 else { return true }
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY),
        ]
        for point in corners {
            // Inside a corner square, the point must be within its arc.
            let cx = point.x < inner.minX + r ? inner.minX + r : point.x > inner.maxX - r ? inner.maxX - r : nil
            let cy = point.y < inner.minY + r ? inner.minY + r : point.y > inner.maxY - r ? inner.maxY - r : nil
            if let cx, let cy, hypot(point.x - cx, point.y - cy) > r + 0.001 { return false }
        }
        return true
    }

    /// The floating sidebar panel's frame in the window (top-left origin):
    /// `VoxSidebar` pads it 8 pt from the window's top, left and bottom.
    public static let panelInset: CGFloat = 8

    /// How far the traffic lights sit inside the panel's top-left corner,
    /// as in macOS 26's own floating-sidebar windows: clear of the 16 pt
    /// corner, on the glass.
    public static let lightsInset: CGFloat = 12

    /// Where each traffic light goes (top-left origins, window coordinates
    /// with a top-left origin): in a row from the panel's leading top corner,
    /// inset by `lightsInset`, keeping AppKit's own size and spacing for each
    /// button. `sizes` are in AppKit's order (close, minimise, zoom) and
    /// come with `spacing` from the window's real buttons. Right to left,
    /// the row mirrors: close nearest the panel's right edge, as AppKit
    /// lays them out there.
    public static func lightOrigins(
        panel: CGRect, sizes: [CGSize], spacing: CGFloat, inset: CGFloat = lightsInset, rightToLeft: Bool = false
    ) -> [CGPoint] {
        let rowHeight = sizes.map(\.height).max() ?? 0
        var x = rightToLeft ? panel.maxX - inset : panel.minX + inset
        return sizes.map { size in
            let y = panel.minY + inset + (rowHeight - size.height) / 2
            if rightToLeft {
                x -= size.width
                defer { x -= spacing }
                return CGPoint(x: x, y: y)
            }
            defer { x += size.width + spacing }
            return CGPoint(x: x, y: y)
        }
    }

    /// The gap between two adjacent buttons, whichever side of the other
    /// each sits (right to left, minimise is left of close).
    public static func spacing(between first: CGRect, and second: CGRect) -> CGFloat {
        max(0, max(second.minX - first.maxX, first.minX - second.maxX))
    }

    /// The panel's frame (`width` wide) in a window content `windowWidth`
    /// by `height`, when it hasn't been laid out yet: on the leading side.
    public static func defaultPanel(width: CGFloat, height: CGFloat, windowWidth: CGFloat = 0, rightToLeft: Bool = false) -> CGRect {
        let x = rightToLeft ? windowWidth - panelInset - width : panelInset
        return CGRect(x: x, y: panelInset, width: width, height: max(0, height - 2 * panelInset))
    }
}
