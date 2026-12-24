import AppKit
import SwiftUI
import VoxKit

/// The Vox look: one accent, Liquid Glass cards and pills where the OS has
/// them (macOS 26+, through SwiftUI's own `glassEffect`), and a quiet
/// translucent fallback on macOS 13–15.
enum VoxTheme {
    /// Soft indigo. Distinct from system blue, so Vox's own controls don't
    /// read as generic links; calm next to the coloured category dots; and
    /// it keeps contrast on light and dark glass alike.
    /// Fills and icons only; text in indigo is `accentText`, and only links
    /// use it. Values and their contrast tests: `VoxColorSpec` (VoxKit).
    static let accent = color(VoxColorSpec.accent)

    /// Link text and accent glyphs: a pale indigo in dark mode, a deep one
    /// in light mode, ≥ 4.5:1 on any glass Vox draws over
    /// (`VoxColorSpec.darkSurfaces` / `lightSurfaces`). Labels, headers and
    /// pill text use primary colours instead: the owner found indigo text
    /// on glass hard to read.
    static let accentText = dynamic("VoxAccentText", dark: VoxColorSpec.accentTextDark, light: VoxColorSpec.accentTextLight)

    /// Section and sidebar group headers: solid (not vibrant, which lets the
    /// wallpaper's colour through glass), ≥ 4.5:1 on any surface.
    static let headerText = dynamic(
        "VoxHeaderText",
        dark: VoxColorSpec.headerTextDark.color, darkAlpha: VoxColorSpec.headerTextDark.alpha,
        light: VoxColorSpec.headerTextLight.color, lightAlpha: VoxColorSpec.headerTextLight.alpha
    )

    /// Secondary text, captions and placeholders, in place of `.secondary`
    /// and `.tertiary` (vibrant, and below 4.5:1 on glass).
    static let secondaryText = dynamic(
        "VoxSecondaryText",
        dark: VoxColorSpec.secondaryTextDark.color, darkAlpha: VoxColorSpec.secondaryTextDark.alpha,
        light: VoxColorSpec.secondaryTextLight.color, lightAlpha: VoxColorSpec.secondaryTextLight.alpha
    )

    /// The pill bubble's live preview: its volatile tail.
    static let previewTailText = dynamic(
        "VoxPreviewTailText",
        dark: VoxColorSpec.previewTailTextDark.color, darkAlpha: VoxColorSpec.previewTailTextDark.alpha,
        light: VoxColorSpec.previewTailTextLight.color, lightAlpha: VoxColorSpec.previewTailTextLight.alpha
    )

    /// Destructive button text.
    static let destructiveText = dynamic("VoxDestructiveText", dark: VoxColorSpec.destructiveTextDark, light: VoxColorSpec.destructiveTextLight)

    /// Warning text and glyphs, in place of system orange.
    static let warningText = dynamic("VoxWarningText", dark: VoxColorSpec.warningTextDark, light: VoxColorSpec.warningTextLight)

    /// Fills and glyph tints (never text), named so views stay on the
    /// palette: the colour lint allows only these and the text colours.
    static let warningTint = Color.orange
    static let successTint = Color.green
    static let errorTint = Color.red
    /// Behind text (tested with primary text on them): search matches, and
    /// words a re-transcription added.
    static let highlightFill = dynamicFill("VoxHighlightFill", dark: VoxColorSpec.highlightFillDark, light: VoxColorSpec.highlightFillLight)
    static let addedFill = dynamicFill("VoxAddedFill", dark: VoxColorSpec.addedFillDark, light: VoxColorSpec.addedFillLight)
    /// Find's current match.
    static let currentMatchFill = dynamicFill(
        "VoxCurrentMatchFill", dark: VoxColorSpec.currentMatchFillDark, light: VoxColorSpec.currentMatchFillLight
    )
    /// A text well's background (the system text background).
    static let textWell = Color(nsColor: .textBackgroundColor)

    private static func dynamicFill(
        _ name: String, dark: (color: VoxColorSpec.RGB, alpha: Double), light: (color: VoxColorSpec.RGB, alpha: Double)
    ) -> Color {
        dynamic(name, dark: dark.color, darkAlpha: dark.alpha, light: light.color, lightAlpha: light.alpha)
    }

    private static func color(_ rgb: VoxColorSpec.RGB) -> Color {
        Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    private static func dynamic(
        _ name: String, dark: VoxColorSpec.RGB, darkAlpha: Double = 1, light: VoxColorSpec.RGB, lightAlpha: Double = 1
    ) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name(name)) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark]) != nil
            let (rgb, alpha) = isDark ? (dark, darkAlpha) : (light, lightAlpha)
            return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: alpha)
        })
    }

    /// Offscreen renders set `VOX_NO_GLASS=1`: real glass only draws in a
    /// window on screen, so a render shows the fallback instead of blanks.
    static let glassDisabled = ProcessInfo.processInfo.environment["VOX_NO_GLASS"] == "1"

    /// Set by the offscreen renderer: the behind-window backdrop is drawn
    /// as clear so the render's stand-in desktop shows through (a real one
    /// paints flat grey offscreen).
    nonisolated(unsafe) static var offscreenRender = false
    /// The whole process is an offscreen render or check (`--render-…`,
    /// `--check-…`): nothing in it may contact an LLM endpoint.
    static let isRenderProcess = CommandLine.arguments.contains { $0.hasPrefix("--render-") || $0.hasPrefix("--check-") }

    /// Render-only: draw as if Increase Contrast were on. (Offscreen, a
    /// high-contrast `NSAppearance` doesn't set `colorSchemeContrast`;
    /// that follows the system setting.)
    nonisolated(unsafe) static var forceIncreasedContrast = false

    /// Whether the real Liquid Glass APIs are in use.
    static var usesGlass: Bool {
        if #available(macOS 26, *) { return !glassDisabled }
        return false
    }

    /// A faint white tint on glass surfaces so a card or the sidebar reads
    /// lighter than (raised above) the backdrop it floats on, rather than
    /// as a dark slab on a dark desktop.
    static func glassLift(_ scheme: ColorScheme) -> Color {
        Color.white.opacity(scheme == .dark ? 0.08 : 0.30)
    }

    /// The logo's waveform colours, top to bottom (`LogoWave.gradient`):
    /// the pill's hover and recording bars.
    static let logoWaveGradient = Gradient(stops: LogoWave.gradient.map {
        Gradient.Stop(color: Color(red: $0.color.red, green: $0.color.green, blue: $0.color.blue), location: $0.location)
    })

    static let titleFont = Font.system(size: 26, weight: .bold)
    static let sectionFont = Font.system(size: 13, weight: .semibold)
    static let cornerRadius: CGFloat = 16
}

// MARK: Surfaces

extension ColorSchemeContrast {
    /// Increase Contrast is on (or a render forces it).
    var voxIncreased: Bool { self == .increased || VoxTheme.forceIncreasedContrast }
}

/// Whether a view sits on a glass (or card) surface already: controls there
/// skip their own glass, since glass on glass reads as a grey smear.
private struct OnGlassSurfaceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var voxOnSurface: Bool {
        get { self[OnGlassSurfaceKey.self] }
        set { self[OnGlassSurfaceKey.self] = newValue }
    }
}

/// Fills and edges for Vox's drawn controls, in one place so normal and
/// Increase Contrast (System Settings › Accessibility › Display) stay
/// consistent. With Increase Contrast every drawn control gets a solid
/// edge of at least 3:1 against its surface and a stronger fill.
struct VoxPalette {
    let scheme: ColorScheme
    let contrast: ColorSchemeContrast

    var increased: Bool { contrast.voxIncreased }

    /// Secondary buttons, menus, the pill track.
    var controlFill: Double {
        scheme == .dark ? VoxColorSpec.controlFillDark
            : increased ? VoxColorSpec.controlFillLightIncreased : VoxColorSpec.controlFillLight
    }

    /// The pill picker's track.
    var pillTrack: Double {
        scheme == .dark ? VoxColorSpec.pillTrackDark
            : increased ? VoxColorSpec.pillTrackLightIncreased : VoxColorSpec.pillTrackLight
    }

    /// Unselected pill labels.
    var quietTextAlpha: Double {
        increased ? 1 : scheme == .dark ? VoxColorSpec.quietTextAlphaDark : VoxColorSpec.quietTextAlphaLight
    }

    /// A destructive capsule's fill.
    func destructiveFill(pressed: Bool) -> Color {
        let fill = scheme == .dark ? VoxColorSpec.destructiveFillDark : VoxColorSpec.destructiveFillLight
        let alpha = fill.alpha * (pressed ? VoxColorSpec.destructivePressedScale : 1)
        return Color(.sRGB, red: fill.color.red, green: fill.color.green, blue: fill.color.blue, opacity: alpha)
    }

    /// The edge drawn around a drawn control under Increase Contrast (none
    /// otherwise: the fill alone, which is the look the mockups have).
    var controlEdge: Color? {
        increased ? Color.primary.opacity(0.55) : nil
    }

    /// Text-field wells.
    var fieldFill: Color {
        scheme == .dark ? Color.black.opacity(increased ? 0.45 : 0.22) : Color.white.opacity(increased ? 1 : 0.75)
    }

    var fieldEdge: Color {
        Color.primary.opacity(increased ? 0.6 : (scheme == .dark ? 0.14 : 0.12))
    }
}

extension View {
    /// A 1 pt edge inset half a point (so it lands on whole pixels at any
    /// width, without the end ticks a plain hairline draws on a capsule).
    @ViewBuilder
    func voxEdge<S: InsettableShape>(_ shape: S, _ color: Color?) -> some View {
        if let color {
            overlay(shape.inset(by: 0.5).stroke(color, lineWidth: 1))
        } else {
            self
        }
    }
}

/// The light rim that makes a surface read as raised: a 1 pt edge brightest
/// at the top, fading down (solid under Increase Contrast). Drawn over the
/// surface, so it carries no fill: the top sheen is `VoxSheen`, drawn under
/// the content.
struct VoxRim: View {
    var radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if contrast.voxIncreased {
                shape.inset(by: 0.5).stroke(Color.primary.opacity(0.6), lineWidth: 1)
            } else {
                shape.inset(by: 0.5).stroke(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color.white.opacity(0.30), Color.white.opacity(0.08), Color.white.opacity(0.04)]
                            : [Color.white.opacity(0.95), Color.white.opacity(0.45), Color.black.opacity(0.06)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            }
        }
        .allowsHitTesting(false)
    }
}

/// The soft sheen over a raised surface's top third. Drawn behind the
/// content (never over text), above the surface's own fill or glass. None
/// under Increase Contrast.
struct VoxSheen: View {
    var radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [Color.white.opacity(contrast.voxIncreased ? 0 : (scheme == .dark ? 0.07 : 0.30)), Color.white.opacity(0)],
                    startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35)
                )
            )
            .allowsHitTesting(false)
    }
}

/// A raised rounded card. macOS 26+: real Liquid Glass with the Vox rim
/// and sheen. Before that (and in offscreen renders): a translucent panel
/// with the same rim, a soft shadow and a faint top-down gradient.
///
/// `large`: for a surface that can grow very tall (History's feed after a
/// few "Show more"): drawn, never glass, and no shadow, so scrolling never
/// re-blurs or re-samples a surface thousands of points high. `solid`
/// as well: no gradients either, for one tens of thousands of points tall
/// (a long meeting's transcript).
struct VoxCardBackground: ViewModifier {
    var radius: CGFloat = VoxTheme.cornerRadius
    var large = false
    var solid = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *), VoxTheme.usesGlass, !large {
            content
                .environment(\.voxOnSurface, true)
                .background(VoxSheen(radius: radius))
                .glassEffect(.regular.tint(VoxTheme.glassLift(scheme)), in: shape)
                .overlay(VoxRim(radius: radius))
        } else if large && solid {
            // Solid colours only: a gradient (the fill, sheen and rim) over a
            // surface tens of thousands of points tall is drawn as one huge
            // image, where a solid fill and stroke stay cheap at any size.
            content
                .environment(\.voxOnSurface, true)
                .background(shape.fill(Color.white.opacity(largeFill)))
                .overlay(shape.inset(by: 0.5).stroke(largeRim, lineWidth: 1))
        } else {
            content
                .environment(\.voxOnSurface, true)
                .background {
                    ZStack {
                        shape
                            .fill(fill)
                            .shadow(color: large ? .clear : .black.opacity(scheme == .dark ? 0.35 : 0.10), radius: large ? 0 : 14, y: large ? 0 : 6)
                        VoxSheen(radius: radius)
                    }
                }
                .overlay(VoxRim(radius: radius))
        }
    }

    /// The drawn card's fill, top to bottom, averaged.
    private var largeFill: Double {
        let fill = scheme == .dark ? VoxColorSpec.cardFillDark
            : contrast.voxIncreased ? VoxColorSpec.cardFillLightIncreased : VoxColorSpec.cardFillLight
        return (fill.top + fill.bottom) / 2
    }

    /// `VoxRim`'s colours, as one: its middle stop.
    private var largeRim: Color {
        if contrast.voxIncreased { return Color.primary.opacity(0.6) }
        return scheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.6)
    }

    private var fill: LinearGradient {
        let increased = contrast.voxIncreased
        let fill = scheme == .dark ? VoxColorSpec.cardFillDark
            : increased ? VoxColorSpec.cardFillLightIncreased : VoxColorSpec.cardFillLight
        let colors: [Color] = [Color.white.opacity(fill.top), Color.white.opacity(fill.bottom)]
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
}

extension View {
    func voxCard(radius: CGFloat = VoxTheme.cornerRadius, large: Bool = false, solid: Bool = false) -> some View {
        modifier(VoxCardBackground(radius: radius, large: large, solid: solid))
    }

    /// A quiet inset panel for content already sitting on glass (the
    /// popover), where a second layer of glass would be glass on glass.
    func voxInset(radius: CGFloat = 12) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(VoxRim(radius: radius).opacity(0.7))
            .environment(\.voxOnSurface, true)
    }

    /// Groups a pane's glass cards (macOS 26+) so they share one sampling
    /// pass and never sample each other; `spacing: 0` keeps them from
    /// melting into one shape.
    @ViewBuilder
    func voxGlassGroup() -> some View {
        if #available(macOS 26, *), VoxTheme.usesGlass {
            GlassEffectContainer(spacing: 0) { self }
        } else {
            self
        }
    }

    /// Up/down arrows call `move` while this list (the sidebar, the mode
    /// list) has keyboard focus. A click on a row gives it focus too, so
    /// the arrows work right after clicking, not only after Tab. macOS 14+
    /// draws no focus ring around the whole list; macOS 13 can't turn it
    /// off.
    func voxArrowKeys(_ move: @escaping (MoveCommandDirection) -> Void) -> some View {
        modifier(ArrowKeyList(move: move))
    }
}

private struct ArrowKeyList: ViewModifier {
    let move: (MoveCommandDirection) -> Void
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let list = content
            .focusable()
            .focused($focused)
            .onMoveCommand(perform: move)
            .simultaneousGesture(TapGesture().onEnded { focused = true })
        if #available(macOS 14, *) {
            list.focusEffectDisabled()
        } else {
            list
        }
    }
}

// MARK: Buttons

/// The one button system: every button in the window and popover is one of
/// these, in a capsule.
enum VoxButtonKind {
    /// The main action of a pane or card: indigo.
    case primary
    /// Everything else.
    case secondary
    /// Deletes or clears something.
    case destructive
}

extension View {
    /// A Vox capsule button. macOS 26+: `.glassProminent` tinted indigo
    /// (primary) or `.glass` (secondary, destructive) — except on a card,
    /// where a secondary button draws as a quiet capsule instead of glass
    /// on glass. Before 26 (and in renders): the same shapes, drawn.
    func voxButton(_ kind: VoxButtonKind = .secondary, size: ControlSize = .regular) -> some View {
        modifier(VoxButtonModifier(kind: kind, size: size))
    }

    /// A text link: indigo, or `quiet` secondary grey (the popover footer).
    func voxLink(quiet: Bool = false) -> some View {
        buttonStyle(VoxLinkStyle(quiet: quiet))
    }
}

struct VoxButtonModifier: ViewModifier {
    let kind: VoxButtonKind
    let size: ControlSize
    @Environment(\.voxOnSurface) private var onSurface
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if #available(macOS 26, *), VoxTheme.usesGlass, useGlass {
            // Same minimum height as the drawn capsule, so a primary that
            // switches between the two when it enables doesn't move its row.
            glass(content)
                .controlSize(size)
                .frame(minHeight: VoxCapsuleButtonStyle.metrics(size).height)
        } else {
            content.buttonStyle(VoxCapsuleButtonStyle(kind: kind, size: size))
        }
    }

    /// Glass where it floats on the window backdrop; drawn capsules on a
    /// card. A disabled primary also draws, so it reads as "not yet" rather
    /// than as indigo text on a grey slab. Under Increase Contrast every
    /// button draws, with a solid edge.
    private var useGlass: Bool {
        if contrast.voxIncreased { return false }
        switch kind {
        case .primary: return isEnabled
        case .secondary, .destructive: return !onSurface
        }
    }

    @available(macOS 26, *)
    @ViewBuilder
    private func glass(_ content: Content) -> some View {
        switch kind {
        case .primary:
            content.buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(VoxTheme.accent)
        case .secondary:
            // Primary text: a tinted glass button would draw its label in
            // indigo, hard to read on glass.
            content.buttonStyle(.glass).buttonBorderShape(.capsule).tint(nil).foregroundStyle(Color.primary)
        case .destructive:
            content.buttonStyle(.glass).buttonBorderShape(.capsule).tint(nil).foregroundStyle(VoxTheme.destructiveText)
        }
    }
}

/// The drawn capsule behind `voxButton` (before macOS 26, on cards, under
/// Increase Contrast, and in offscreen renders).
struct VoxCapsuleButtonStyle: ButtonStyle {
    let kind: VoxButtonKind
    var size: ControlSize = .regular
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    static func metrics(_ size: ControlSize) -> (font: CGFloat, horizontal: CGFloat, height: CGFloat) {
        switch size {
        case .mini, .small: return (12, 11, 24)
        case .large, .extraLarge: return (14, 18, 34)
        default: return (13, 14, 28)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let kind = configuration.role == .destructive && kind == .secondary ? .destructive : kind
        let metrics = Self.metrics(size)
        let palette = VoxPalette(scheme: scheme, contrast: contrast)
        return configuration.label
            .font(.system(size: metrics.font, weight: kind == .primary ? .semibold : .medium))
            .labelStyle(VoxButtonLabelStyle())
            .lineLimit(1)
            .foregroundStyle(foreground(kind))
            .padding(.horizontal, metrics.horizontal)
            .frame(minHeight: metrics.height)
            .background(Capsule(style: .circular).fill(fill(kind, pressed: pressed, palette: palette)))
            .voxEdge(Capsule(style: .circular), kind == .primary ? (palette.increased ? Color.white.opacity(0.7) : nil) : palette.controlEdge)
            .contentShape(Capsule(style: .circular))
            .opacity(isEnabled ? 1 : 0.45)
            .animation(.easeOut(duration: 0.12), value: pressed)
    }

    private func foreground(_ kind: VoxButtonKind) -> Color {
        switch kind {
        case .primary: return .white
        case .secondary: return .primary
        // systemRed is ~4:1 on a light card; this one keeps 4.5:1.
        case .destructive: return VoxTheme.destructiveText
        }
    }

    /// Depth comes from a top-lit gradient rather than a hairline. The
    /// primary's lightest stop keeps white text at ≥ 4.5:1.
    private func fill(_ kind: VoxButtonKind, pressed: Bool, palette: VoxPalette) -> LinearGradient {
        let colors: [Color]
        switch kind {
        case .primary:
            colors = pressed || palette.increased
                ? [VoxTheme.accent.opacity(pressed ? 0.85 : 1), VoxTheme.accent.opacity(pressed ? 0.85 : 1)]
                : [Color(red: 0.40, green: 0.39, blue: 0.95), VoxTheme.accent]
        case .secondary:
            let step = scheme == .dark ? VoxColorSpec.controlPressedStepDark : VoxColorSpec.controlPressedStepLight
            let base = palette.controlFill + (pressed ? step : 0)
            colors = [Color.primary.opacity(base + VoxColorSpec.controlFillTopStep), Color.primary.opacity(base)]
        case .destructive:
            let fill = palette.destructiveFill(pressed: pressed)
            colors = [fill, fill]
        }
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
}

/// Icon and title a little closer than the default, for capsule buttons.
private struct VoxButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// A text button that underlines while pressed: indigo, or secondary grey
/// when `quiet`.
struct VoxLinkStyle: ButtonStyle {
    var quiet = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(quiet ? VoxTheme.secondaryText : VoxTheme.accentText)
            .underline(configuration.isPressed)
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

/// A text field whose placeholder is drawn by Vox in `secondaryText`
/// (≥ 4.5:1 on glass); the system placeholder is about 2:1 there, and some
/// placeholders say what a blank field means. Style it with `voxField()`
/// or `fieldStyle()` as before. Views use this, not `TextField` (a lint
/// test enforces it).
struct VoxTextField: View {
    let title: String
    @Binding var text: String
    var prompt: String?
    /// Focus for the field itself (a `.focused` on this wrapper wouldn't
    /// reach the text field inside).
    var focus: FocusState<Bool>.Binding?

    /// The plain field's text starts this far in from its leading edge.
    static let textInset: CGFloat = 0

    init(_ title: String, text: Binding<String>, prompt: String? = nil, focus: FocusState<Bool>.Binding? = nil) {
        self.title = title
        self._text = text
        self.prompt = prompt
        self.focus = focus
    }

    @ViewBuilder
    private var field: some View {
        if let focus {
            TextField(title, text: $text, prompt: Text("")).focused(focus)
        } else {
            TextField(title, text: $text, prompt: Text(""))
        }
    }

    var body: some View {
        field
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(prompt ?? title)
                        .foregroundStyle(VoxTheme.secondaryText)
                        .lineLimit(1)
                        .padding(.leading, Self.textInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

extension View {
    /// A pull-down `Menu` shown as plain primary text (filters, "Move to
    /// category…"): a borderless menu otherwise draws its label in the
    /// window's indigo tint, 1.7:1 on dark glass.
    func voxMenuText() -> some View {
        menuStyle(.borderlessButton).tint(Color.primary).foregroundStyle(Color.primary).fixedSize()
    }
}

/// A pull-down `Menu` drawn as a secondary capsule, matching `voxButton`.
struct VoxMenuCapsule: ViewModifier {
    var size: ControlSize = .small
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let small = size == .small || size == .mini
        let palette = VoxPalette(scheme: scheme, contrast: contrast)
        content
            .menuStyle(.borderlessButton)
            .tint(Color.primary)
            .fixedSize()
            .font(.system(size: small ? 12 : 13, weight: .medium))
            .padding(.horizontal, small ? 11 : 14)
            .frame(minHeight: small ? 24 : 28)
            .background(Capsule(style: .circular).fill(Color.primary.opacity(palette.controlFill)))
            .voxEdge(Capsule(style: .circular), palette.controlEdge)
            .contentShape(Capsule(style: .circular))
    }
}

extension View {
    func voxMenuCapsule(size: ControlSize = .small) -> some View { modifier(VoxMenuCapsule(size: size)) }
}

/// An icon-only button (play a sound, show in Finder, remove a row): the
/// glyph in secondary, indigo with a soft round wash on hover.
struct VoxIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration, isEnabled: isEnabled)
    }

    private struct IconButtonBody: View {
        let configuration: Configuration
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovering && isEnabled ? VoxTheme.accentText : VoxTheme.secondaryText)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.08 : 0)))
                .contentShape(Circle())
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

/// A small filled capsule tag ("Default", "Soon").
struct VoxBadge: View {
    let text: String
    /// On an indigo (selected) row the badge turns white-on-translucent.
    var inverted = false

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule(style: .circular).fill(inverted ? Color.black.opacity(0.2) : VoxTheme.accent))
    }
}

// MARK: Fields

/// Text inputs that sit on cards: a rounded, slightly recessed well with a
/// hairline edge that turns indigo while editing (replaces the default
/// bezelled box). Solid fill and edge under Increase Contrast.
struct VoxFieldBackground: ViewModifier {
    var radius: CGFloat = 9
    var focused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let palette = VoxPalette(scheme: scheme, contrast: contrast)
        content
            .background(shape.fill(palette.fieldFill))
            .overlay(
                shape.inset(by: focused ? 0.75 : 0.5).stroke(
                    focused ? VoxTheme.accent.opacity(0.9) : palette.fieldEdge,
                    lineWidth: focused ? 1.5 : 1
                )
            )
    }
}

private struct VoxFieldModifier: ViewModifier {
    var font: Font
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(font)
            .focused($focused)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            // A click in the padding focuses the field, as the bezel of a
            // `.roundedBorder` field did. It sits behind the field, so a
            // click on the text itself still places the cursor.
            .background(FocusTarget(radius: 9) { focused = true })
            .modifier(VoxFieldBackground(focused: focused))
    }
}

/// The clickable padding around a field's text.
private struct FocusTarget: View {
    let radius: CGFloat
    let focus: () -> Void

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Color.clear)
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onTapGesture(perform: focus)
            .accessibilityHidden(true)
    }
}

private struct VoxEditorModifier: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .lineSpacing(2)
            .scrollContentBackground(.hidden)
            .focused($focused)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(FocusTarget(radius: 11) { focused = true })
            .modifier(VoxFieldBackground(radius: 11, focused: focused))
    }
}

extension View {
    /// A Vox text field (apply to one `TextField`, not a stack of them).
    func voxField(font: Font = .system(size: 13)) -> some View { modifier(VoxFieldModifier(font: font)) }

    /// A Vox multi-line editor (apply to a `TextEditor`).
    func voxEditor() -> some View { modifier(VoxEditorModifier()) }
}

/// The window's content background: the desktop behind it, blurred, so the
/// panes sit on a light, see-through layer rather than flat grey.
///
/// `.popover` is lighter and lets more of the desktop through than the
/// `.underWindowBackground` used before (dark and heavy in dark mode). To
/// compare others on screen without a rebuild:
/// `defaults write <bundle id> VoxBackdropMaterial sidebar` (also `menu`,
/// `hudWindow`, `fullScreenUI`, `underWindowBackground`, `headerView`), then
/// reopen the window.
struct WindowBackdrop: View {
    var body: some View {
        if VoxTheme.offscreenRender {
            Color.clear
        } else {
            BehindWindowMaterial()
        }
    }
}

private struct BehindWindowMaterial: NSViewRepresentable {
    static var material: NSVisualEffectView.Material {
        switch UserDefaults.standard.string(forKey: "VoxBackdropMaterial") {
        case "sidebar": return .sidebar
        case "menu": return .menu
        case "hudWindow": return .hudWindow
        case "fullScreenUI": return .fullScreenUI
        case "underWindowBackground": return .underWindowBackground
        case "headerView": return .headerView
        default: return .popover
        }
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = Self.material
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// MARK: Pane layout

/// A pane: large title, optional trailing controls, then content.
struct VoxPane<Trailing: View, Content: View>: View {
    let title: String
    var subtitle: String?
    var scrolls = true
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        let stack = VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 12) {
                    Text(title).font(VoxTheme.titleFont).lineLimit(1)
                    Spacer(minLength: 12)
                    trailing
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(VoxTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .buttonStyle(VoxCapsuleButtonStyle(kind: .secondary))
        .tint(VoxTheme.accent)
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .voxGlassGroup()

        if scrolls {
            ScrollView { stack }
        } else {
            stack.frame(maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

extension VoxPane where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, scrolls: Bool = true, @ViewBuilder content: () -> Content) {
        self.init(title: title, subtitle: subtitle, scrolls: scrolls, trailing: { EmptyView() }, content: content)
    }
}

/// A titled card of settings rows, in place of a grouped `Form` section.
struct SettingsCard<Content: View, Footer: View>: View {
    let title: String?
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).font(VoxTheme.sectionFont).foregroundStyle(VoxTheme.headerText).padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 12) { content }
                .labeledContentStyle(VoxRowStyle())
                .toggleStyle(VoxSwitchStyle())
                // A button that names no style is a small secondary capsule.
                .buttonStyle(VoxCapsuleButtonStyle(kind: .secondary, size: .small))
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .voxCard()
            footer
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }
}

extension SettingsCard where Footer == EmptyView {
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, content: content, footer: { EmptyView() })
    }
}

extension SettingsCard {
    init(_ title: String?, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.init(title: title, content: content, footer: footer)
    }
}

/// Label on the left, control on the right.
struct VoxRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
            configuration.content
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A label with an optional explanatory line under it, for a row.
struct RowLabel: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Label on the left, a switch on the right.
struct VoxSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            // Shown here, read by VoiceOver from the switch itself.
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(VoxTheme.accent)
        }
    }
}

// MARK: Controls

/// Capsule pills for a small fixed choice (a range, a tab).
struct PillPicker<Value: Hashable>: View {
    /// What VoiceOver calls the group ("Range"), read before each pill.
    let label: String
    let items: [(value: Value, title: String)]
    @Binding var selection: Value
    /// Tighter pills, for a row that shares the popover's width.
    var compact = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = VoxPalette(scheme: scheme, contrast: contrast)
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { item in
                let selected = item.value == selection
                Button {
                    selection = item.value
                } label: {
                    Text(item.title)
                        .font(.system(size: compact ? 11.5 : 12, weight: selected ? .semibold : .regular))
                        // Primary text, selected or not: the raised pill marks
                        // the selection (indigo text was hard to read on glass).
                        .foregroundStyle(Color.primary.opacity(selected ? 1 : palette.quietTextAlpha))
                        .padding(.horizontal, compact ? 8 : 11)
                        .padding(.vertical, 4)
                        .background(selectedBackground(selected, palette: palette))
                        .contentShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule(style: .circular).fill(Color.primary.opacity(palette.pillTrack)))
        .voxEdge(Capsule(style: .circular), palette.controlEdge)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func selectedBackground(_ selected: Bool, palette: VoxPalette) -> some View {
        if selected {
            Capsule(style: .circular)
                .fill(scheme == .dark ? Color.white.opacity(VoxColorSpec.pillSelectedDark) : Color.white)
                .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                .voxEdge(Capsule(style: .circular), palette.increased ? VoxTheme.accent : nil)
        }
    }
}

/// A capsule search field.
struct SearchPill: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = VoxPalette(scheme: scheme, contrast: contrast)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(VoxTheme.secondaryText)
            VoxTextField(prompt, text: $text, focus: focus)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(VoxTheme.secondaryText)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule(style: .circular).fill(palette.fieldFill))
        .overlay(Capsule(style: .circular).inset(by: 0.5).stroke(palette.fieldEdge, lineWidth: 1))
    }
}

/// A pane for a feature that isn't built yet.
struct ComingSoonPane: View {
    let section: String
    let systemImage: String
    let message: String

    var body: some View {
        VoxPane(title: section, scrolls: false) {
            VStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(VoxTheme.accentText)
                Text("Coming soon").font(.title3.weight(.semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(VoxTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
            .voxCard()
        }
    }
}

extension VoxTextField {
    /// A Vox field of a settings row's usual width.
    func fieldStyle() -> some View {
        labelsHidden().voxField().frame(width: 300)
    }
}

/// A steady colour per default category, for dots and bars (never text);
/// custom ones get the accent. Part of the palette file, so the colour
/// lint allows it.
enum InsightsCategoryColor {
    static func color(_ category: String?) -> Color {
        switch category {
        case "Coding & tools"?: .blue
        case "Email & messages"?: .teal
        case "Planning & tasks"?: .orange
        case "Docs & writing"?: .purple
        case "Meetings & notes"?: .pink
        case "Research"?: .indigo
        case "Property & business"?: .brown
        case "Personal"?: .green
        case "Other"?: .gray
        case nil: .gray.opacity(0.5)
        default: VoxTheme.accent
        }
    }
}

/// Meetings: one dot colour per speaker, in order of first speech. Dots
/// only, never text.
enum MeetingSpeakerColor {
    static let palette: [Color] = [VoxTheme.accent, .orange, .teal, .pink, .green, .purple, .brown, .cyan]

    static func color(_ index: Int) -> Color {
        palette[index % palette.count]
    }
}
