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

    /// Secondary text (captions, details, placeholders) in place of
    /// SwiftUI's vibrant `.secondary` / `.tertiary`, which take on the
    /// wallpaper's colour through glass and fall below 4.5:1 there.
    public static let secondaryTextDark = (color: RGB.white, alpha: 0.70)
    public static let secondaryTextLight = (color: RGB.black, alpha: 0.62)

    /// Unselected pill labels: primary at this opacity (1 under Increase
    /// Contrast).
    public static let quietTextAlphaDark = 0.8
    public static let quietTextAlphaLight = 0.7

    /// Destructive button text, on `destructiveFill`.
    public static let destructiveTextDark = RGB(1.0, 0.76, 0.74)
    public static let destructiveTextLight = RGB(0.55, 0.03, 0.03)

    // Control fills, drawn over the surface. Text is tested on surface +
    // fill (`VoxColorSpecTests`), not just on the surface.

    /// Secondary capsules and menu capsules: primary colour at this opacity
    /// (the gradient's top stop adds `controlFillTopStep`). In dark mode
    /// Increase Contrast keeps the fill (a lighter one would lower white
    /// text's contrast) and adds an edge; in light mode it darkens it.
    public static let controlFillDark = 0.13
    public static let controlFillLight = 0.075
    public static let controlFillLightIncreased = 0.14
    public static let controlFillTopStep = 0.03
    /// While pressed: darker in dark mode (a lighter fill would cut white
    /// text's contrast), darker in light mode too.
    public static let controlPressedStepDark = -0.06
    public static let controlPressedStepLight = 0.08
    /// A pressed destructive capsule's fill alpha is scaled by this.
    public static let destructivePressedScale = 1.4

    /// Drawn cards (macOS 13–15 and offscreen): white at these opacities,
    /// top and bottom of the gradient, over the window's backdrop. In dark
    /// mode Increase Contrast keeps the fill and the rim carries it.
    public static let cardFillDark = (top: 0.13, bottom: 0.07)
    public static let cardFillLight = (top: 0.82, bottom: 0.62)
    public static let cardFillLightIncreased = (top: 0.96, bottom: 0.92)
    /// The lightest the dark-mode behind-window backdrop gets under a drawn
    /// card, and the darkest the light-mode one gets.
    public static let darkBackdropLimit = RGB.grey(0.20)
    public static let lightBackdropLimit = RGB.grey(0.80)

    /// The pill picker's track, and its selected pill (dark mode: white at
    /// this opacity over the track; light mode: white).
    public static let pillTrackDark = 0.08
    public static let pillTrackLight = 0.05
    public static let pillTrackLightIncreased = 0.14
    public static let pillSelectedDark = 0.16

    /// A destructive capsule's own fill: a red tint, so its red text doesn't
    /// sit on a grey that lightens (dark) or darkens (light) the surface.
    public static let destructiveFillDark = (color: RGB(0.55, 0.10, 0.10), alpha: 0.35)
    public static let destructiveFillLight = (color: RGB(0.85, 0.20, 0.20), alpha: 0.12)

    /// Warning text and glyphs (in place of system orange, ~2.5:1 on a
    /// light card).
    public static let warningTextDark = RGB(1.0, 0.72, 0.40)
    public static let warningTextLight = RGB(0.54, 0.24, 0.0)

    /// The pill's text bubble sits on Vox's glass card (`voxCard`), so its
    /// text is tested on the same surfaces as the window's. Final text is
    /// primary, the live preview's settled words `secondaryText`, its
    /// volatile tail this dimmer colour, and the cursor `accentText`.
    public static let previewTailTextDark = (color: RGB.white, alpha: 0.66)
    public static let previewTailTextLight = (color: RGB.black, alpha: 0.59)

    /// Backgrounds behind text: search matches and words a re-transcription
    /// added. Primary text on surface + fill is tested at 4.5:1.
    public static let highlightFillDark = (color: RGB(0.50, 0.36, 0.0), alpha: 0.50)
    public static let highlightFillLight = (color: RGB(1.0, 0.85, 0.2), alpha: 0.45)
    /// Find's current match: a stronger fill than the other matches (and
    /// underlined where it is drawn).
    public static let currentMatchFillDark = (color: RGB(0.45, 0.27, 0.0), alpha: 0.90)
    public static let currentMatchFillLight = (color: RGB(1.0, 0.65, 0.0), alpha: 0.70)
    public static let addedFillDark = (color: RGB(0.10, 0.45, 0.18), alpha: 0.35)
    public static let addedFillLight = (color: RGB(0.2, 0.7, 0.3), alpha: 0.25)

    /// The lightest a dark-mode glass surface is taken to get behind text
    /// (a bright wallpaper through dark glass), and the darkest a light-mode
    /// one gets.
    public static let darkSurfaceLimit = RGB.grey(0.30)
    public static let lightSurfaceLimit = RGB.grey(0.80)

    /// Surfaces text sits on, per scheme: the glass bounds, the drawn card
    /// over the offscreen renders' wallpaper, a tinted bright wallpaper.
    /// Every surface also appears as a drawn card (top of its gradient,
    /// the lighter stop in dark mode; bottom, the darker one, in light) over
    /// the backdrop bounds and the offscreen renders' wallpaper.
    public static let darkSurfaces: [RGB] = [
        darkSurfaceLimit,
        RGB(0.30, 0.22, 0.38),
        RGB.grey(0.12),
    ] + [darkBackdropLimit, RGB(0.16, 0.10, 0.22), RGB.grey(0.08)].map { RGB.white.over($0, alpha: cardFillDark.top) }
    public static let lightSurfaces: [RGB] = [
        lightSurfaceLimit,
        RGB(0.84, 0.80, 0.92),
        RGB.grey(0.97),
    ] + [lightBackdropLimit, RGB(0.78, 0.74, 0.86)].map { RGB.white.over($0, alpha: cardFillLight.bottom) }
}
