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

    /// Offscreen renders set `VOX_NO_GLASS=1`: real glass only draws in a
    /// window on screen, so a render shows the fallback instead of blanks.
    static let glassDisabled = ProcessInfo.processInfo.environment["VOX_NO_GLASS"] == "1"

    /// Whether the real Liquid Glass APIs are in use.
    static var usesGlass: Bool {
        if #available(macOS 26, *) { return !glassDisabled }
        return false
    }

    static let titleFont = Font.system(size: 26, weight: .bold)
    static let sectionFont = Font.system(size: 13, weight: .semibold)
    static let cornerRadius: CGFloat = 16
}

// MARK: Surfaces

/// A rounded card: real glass on macOS 26+, a light translucent panel with a
/// hairline rim before that.
struct VoxCardBackground: ViewModifier {
    var radius: CGFloat = VoxTheme.cornerRadius
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *), VoxTheme.usesGlass {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(shape.fill(scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.72)))
                .overlay(shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07)))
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
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
    }

    /// The accent-filled button: glass on macOS 26+, bordered before.
    @ViewBuilder
    func voxProminentButton() -> some View {
        if #available(macOS 26, *), VoxTheme.usesGlass {
            buttonStyle(.glassProminent)
        } else if #available(macOS 14, *) {
            buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        } else {
            buttonStyle(.borderedProminent)
        }
    }

    /// A secondary capsule button: glass on macOS 26+, bordered before.
    @ViewBuilder
    func voxGlassButton() -> some View {
        if #available(macOS 26, *), VoxTheme.usesGlass {
            buttonStyle(.glass)
        } else if #available(macOS 14, *) {
            buttonStyle(.bordered).buttonBorderShape(.capsule)
        } else {
            buttonStyle(.bordered)
        }
    }
}

/// The window's content background: the desktop behind it, blurred, so the
/// content sits on a soft translucent layer rather than flat grey.
struct WindowBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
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
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .topLeading)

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
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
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
        .background(Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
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
                    .foregroundStyle(VoxTheme.accent)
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
    /// A rounded field of a settings row's usual width.
    func fieldStyle() -> some View {
        labelsHidden().textFieldStyle(.roundedBorder).frame(width: 300)
    }
}
