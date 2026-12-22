import AppKit
import SwiftUI

/// The Vox look: one accent, Liquid Glass cards and pills where the OS has
/// them (macOS 26+, through SwiftUI's own `glassEffect`), and a quiet
/// translucent fallback on macOS 13–15.
enum VoxTheme {
    /// Soft indigo. Distinct from system blue, so Vox's own controls don't
    /// read as generic links; calm next to the coloured category dots; and
    /// it keeps contrast on light and dark glass alike.
    static let accent = Color(red: 0.36, green: 0.35, blue: 0.93)

    /// The accent for text and glyphs (links, the selected pill, sidebar
    /// icons): the same indigo in light mode, a lighter one in dark mode so
    /// it stays legible on dark glass (≥ 4.5:1 on the dark card fill).
    static let accentText = Color(nsColor: NSColor(name: "VoxAccentText") { appearance in
        appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil
            ? NSColor(srgbRed: 0.66, green: 0.66, blue: 1.0, alpha: 1)
            : NSColor(srgbRed: 0.33, green: 0.31, blue: 0.86, alpha: 1)
    })

    /// Offscreen renders set `VOX_NO_GLASS=1`: real glass only draws in a
    /// window on screen, so a render shows the fallback instead of blanks.
    static let glassDisabled = ProcessInfo.processInfo.environment["VOX_NO_GLASS"] == "1"

    /// Set by the offscreen renderer: the behind-window backdrop is drawn
    /// as clear so the render's stand-in desktop shows through (a real one
    /// paints flat grey offscreen).
    nonisolated(unsafe) static var offscreenRender = false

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

    static let titleFont = Font.system(size: 26, weight: .bold)
    static let sectionFont = Font.system(size: 13, weight: .semibold)
    static let cornerRadius: CGFloat = 16
}

// MARK: Surfaces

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

/// The light rim and top highlight that make a surface read as raised: a
/// 1 pt edge brightest at the top, fading down, and a soft sheen over the
/// top third. Drawn over real glass too, where the system's own edge alone
/// is faint on a dark backdrop.
struct VoxRim: View {
    var radius: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            shape.fill(
                LinearGradient(
                    colors: [Color.white.opacity(scheme == .dark ? 0.07 : 0.30), Color.white.opacity(0)],
                    startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35)
                )
            )
            shape.strokeBorder(
                LinearGradient(
                    colors: scheme == .dark
                        ? [Color.white.opacity(0.30), Color.white.opacity(0.08), Color.white.opacity(0.04)]
                        : [Color.white.opacity(0.95), Color.white.opacity(0.45), Color.black.opacity(0.06)],
                    startPoint: .top, endPoint: .bottom
                ),
                lineWidth: 1
            )
        }
        .allowsHitTesting(false)
    }
}

/// A raised rounded card. macOS 26+: real Liquid Glass with the Vox rim
/// over it. Before that (and in offscreen renders): a translucent panel with
/// the same rim, a soft shadow, and a faint top-down gradient.
struct VoxCardBackground: ViewModifier {
    var radius: CGFloat = VoxTheme.cornerRadius
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *), VoxTheme.usesGlass {
            content
                .environment(\.voxOnSurface, true)
                .glassEffect(.regular.tint(VoxTheme.glassLift(scheme)), in: shape)
                .overlay(VoxRim(radius: radius))
        } else {
            content
                .environment(\.voxOnSurface, true)
                .background(
                    shape
                        .fill(
                            LinearGradient(
                                colors: scheme == .dark
                                    ? [Color.white.opacity(0.13), Color.white.opacity(0.07)]
                                    : [Color.white.opacity(0.82), Color.white.opacity(0.62)],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.10), radius: 14, y: 6)
                )
                .overlay(VoxRim(radius: radius))
        }
    }
}

extension View {
    func voxCard(radius: CGFloat = VoxTheme.cornerRadius) -> some View {
        modifier(VoxCardBackground(radius: radius))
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

    /// A text link in the accent colour (in place of `.link`, which draws
    /// system blue whatever the tint).
    func voxLink() -> some View {
        buttonStyle(VoxLinkStyle())
    }
}

struct VoxButtonModifier: ViewModifier {
    let kind: VoxButtonKind
    let size: ControlSize
    @Environment(\.voxOnSurface) private var onSurface
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if #available(macOS 26, *), VoxTheme.usesGlass, useGlass {
            glass(content).controlSize(size)
        } else {
            content.buttonStyle(VoxCapsuleButtonStyle(kind: kind, size: size))
        }
    }

    /// Glass where it floats on the window backdrop; drawn capsules on a
    /// card. A disabled primary also draws, so it reads as "not yet" rather
    /// than as indigo text on a grey slab.
    private var useGlass: Bool {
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
            content.buttonStyle(.glass).buttonBorderShape(.capsule)
        case .destructive:
            content.buttonStyle(.glass).buttonBorderShape(.capsule).foregroundStyle(.red)
        }
    }
}

/// The drawn capsule behind `voxButton` (before macOS 26, on cards, and in
/// offscreen renders).
struct VoxCapsuleButtonStyle: ButtonStyle {
    let kind: VoxButtonKind
    var size: ControlSize = .regular
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let kind = configuration.role == .destructive && kind == .secondary ? .destructive : kind
        return configuration.label
            .font(.system(size: metrics.font, weight: kind == .primary ? .semibold : .medium))
            .labelStyle(VoxButtonLabelStyle())
            .lineLimit(1)
            .foregroundStyle(foreground(kind))
            .padding(.horizontal, metrics.horizontal)
            .frame(minHeight: metrics.height)
            .background(Capsule().fill(fill(kind, pressed: pressed)))
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.45)
            .animation(.easeOut(duration: 0.12), value: pressed)
    }

    private var metrics: (font: CGFloat, horizontal: CGFloat, height: CGFloat) {
        switch size {
        case .mini, .small: return (12, 11, 24)
        case .large, .extraLarge: return (14, 18, 34)
        default: return (13, 14, 28)
        }
    }

    private func foreground(_ kind: VoxButtonKind) -> Color {
        switch kind {
        case .primary: return .white
        case .secondary: return .primary
        case .destructive: return .red
        }
    }

    /// No hairline: a fractional-width capsule draws a 1 pt stroke as a
    /// visible tick at each end. Depth comes from a top-lit gradient.
    private func fill(_ kind: VoxButtonKind, pressed: Bool) -> LinearGradient {
        let colors: [Color]
        switch kind {
        case .primary:
            colors = pressed
                ? [VoxTheme.accent.opacity(0.85), VoxTheme.accent.opacity(0.85)]
                : [Color(red: 0.46, green: 0.45, blue: 0.98), VoxTheme.accent]
        case .secondary, .destructive:
            let base = (scheme == .dark ? 0.13 : 0.075) + (pressed ? 0.08 : 0)
            colors = [Color.primary.opacity(base + 0.03), Color.primary.opacity(base)]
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

/// An accent-coloured text button that underlines while pressed.
struct VoxLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(VoxTheme.accentText)
            .underline(configuration.isPressed)
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

/// A pull-down `Menu` drawn as a secondary capsule, matching `voxButton`.
struct VoxMenuCapsule: ViewModifier {
    var size: ControlSize = .small
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let small = size == .small || size == .mini
        content
            .menuStyle(.borderlessButton)
            .tint(Color.primary)
            .fixedSize()
            .font(.system(size: small ? 12 : 13, weight: .medium))
            .padding(.horizontal, small ? 11 : 14)
            .frame(minHeight: small ? 24 : 28)
            .background(Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.13 : 0.075)))
            .contentShape(Capsule())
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
                .foregroundStyle(hovering && isEnabled ? VoxTheme.accentText : Color.secondary)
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
            .background(Capsule().fill(inverted ? Color.white.opacity(0.25) : VoxTheme.accent))
    }
}

// MARK: Fields

/// Text inputs that sit on cards: a rounded, slightly recessed well with a
/// hairline edge that turns indigo while editing (replaces the default
/// bezelled box).
struct VoxFieldBackground: ViewModifier {
    var radius: CGFloat = 9
    var focused: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(scheme == .dark ? Color.black.opacity(0.22) : Color.white.opacity(0.75)))
            .overlay(
                shape.strokeBorder(
                    focused ? VoxTheme.accent.opacity(0.9) : Color.primary.opacity(scheme == .dark ? 0.14 : 0.12),
                    lineWidth: focused ? 1.5 : 1
                )
            )
    }
}

private struct VoxFieldModifier: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .focused($focused)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .modifier(VoxFieldBackground(focused: focused))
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
            .modifier(VoxFieldBackground(radius: 11, focused: focused))
    }
}

extension View {
    /// A Vox text field (apply to a `TextField`).
    func voxField() -> some View { modifier(VoxFieldModifier()) }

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
                        .foregroundStyle(.secondary)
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
                Text(title).font(VoxTheme.sectionFont).foregroundStyle(.secondary).padding(.leading, 4)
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
                .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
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
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { item in
                let selected = item.value == selection
                Button {
                    selection = item.value
                } label: {
                    Text(item.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? VoxTheme.accentText : Color.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4)
                        .background(selectedBackground(selected))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05)))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func selectedBackground(_ selected: Bool) -> some View {
        if selected {
            Capsule()
                .fill(scheme == .dark ? Color.white.opacity(0.16) : Color.white)
                .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
        }
    }
}

/// A capsule search field.
struct SearchPill: View {
    let prompt: String
    @Binding var text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(scheme == .dark ? Color.black.opacity(0.22) : Color.white.opacity(0.75)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(scheme == .dark ? 0.14 : 0.12)))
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
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
            .voxCard()
        }
    }
}

extension TextField {
    /// A Vox field of a settings row's usual width.
    func fieldStyle() -> some View {
        labelsHidden().voxField().frame(width: 300)
    }
}
