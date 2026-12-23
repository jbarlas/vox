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
}
