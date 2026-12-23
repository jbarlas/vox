import Foundation

/// The Vox window's text colours as plain sRGB values, so their contrast is
/// unit-tested here (VoxApp, which draws them, has no test target).
///
/// Real Liquid Glass shows the desktop through, so its colour isn't known in
/// advance. Text on it is checked against bounds instead: the lightest a
/// dark-mode surface gets (`darkSurfaceLimit`) and the darkest a light-mode
/// one gets (`lightSurfaceLimit`), plus Vox's own drawn surfaces. Accent
/// colour goes to fills and icons; text in it is reserved for links.
public enum VoxColorSpec {
    public struct RGB: Equatable, Sendable {
        public let red, green, blue: Double
        public init(_ red: Double, _ green: Double, _ blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        /// WCAG 2 relative luminance.
        public var luminance: Double {
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }

        /// `self` drawn at `alpha` over `base`.
        public func over(_ base: RGB, alpha: Double) -> RGB {
            RGB(
                red * alpha + base.red * (1 - alpha),
                green * alpha + base.green * (1 - alpha),
                blue * alpha + base.blue * (1 - alpha)
            )
        }

        public static func grey(_ v: Double) -> RGB { RGB(v, v, v) }
        public static let white = RGB(1, 1, 1)
        public static let black = RGB(0, 0, 0)
    }

    /// WCAG 2 contrast ratio, 1...21.
    public static func contrast(_ a: RGB, _ b: RGB) -> Double {
        let (l1, l2) = (a.luminance, b.luminance)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /// Body text (WCAG AA).
    public static let minimumTextContrast = 4.5

    /// Indigo: fills (primary buttons, the selected sidebar row and pill
    /// indicator, switches) and icons.
    public static let accent = RGB(0.36, 0.35, 0.93)
    /// The primary button's lighter top stop, under white text.
    public static let accentTop = RGB(0.40, 0.39, 0.95)

    /// Link text: a pale indigo in dark mode, a deep one in light mode.
    public static let accentTextDark = RGB(0.78, 0.78, 1.0)
    public static let accentTextLight = RGB(0.24, 0.22, 0.70)

    /// Section headers ("Activity", "Recordings"): solid, not vibrant, so
    /// the wallpaper's colour doesn't bleed into them through glass.
    public static let headerTextDark = (color: RGB.white, alpha: 0.78)
    public static let headerTextLight = (color: RGB.black, alpha: 0.68)

    /// Unselected pill labels: primary at this opacity.
    public static let quietTextAlpha = 0.7

    /// Destructive button text.
    public static let destructiveTextDark = RGB(1.0, 0.66, 0.64)
    public static let destructiveTextLight = RGB(0.65, 0.05, 0.05)

    /// Warning text and glyphs (in place of system orange, ~2.5:1 on a
    /// light card).
    public static let warningTextDark = RGB(1.0, 0.72, 0.40)
    public static let warningTextLight = RGB(0.54, 0.24, 0.0)

    /// The lightest a dark-mode glass surface is taken to get behind text
    /// (a bright wallpaper through dark glass), and the darkest a light-mode
    /// one gets.
    public static let darkSurfaceLimit = RGB.grey(0.30)
    public static let lightSurfaceLimit = RGB.grey(0.80)

    /// Surfaces text sits on, per scheme: the glass bounds, the drawn card
    /// over the offscreen renders' wallpaper, a tinted bright wallpaper.
    public static let darkSurfaces: [RGB] = [
        darkSurfaceLimit,
        RGB.white.over(RGB(0.16, 0.10, 0.22), alpha: 0.09),
        RGB(0.30, 0.22, 0.38),
        RGB.grey(0.12),
    ]
    public static let lightSurfaces: [RGB] = [
        lightSurfaceLimit,
        RGB.white.over(RGB(0.78, 0.74, 0.86), alpha: 0.55),
        RGB(0.84, 0.80, 0.92),
        RGB.grey(0.97),
    ]
}
