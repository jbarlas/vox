import AppKit
import ServiceManagement
import SwiftUI
import VoxCore
import VoxKit

/// The Vox window: a floating sidebar panel of sections (grouped per
/// `VoxSection.Group`) beside the selected section's pane, over a
/// translucent backdrop of the desktop. On macOS 26+ the sidebar and cards
/// are Liquid Glass; before that, drawn translucent panels of the same shape.
///
/// The sidebar is drawn here rather than by `NavigationSplitView`: that one
/// is a full-height column with a hard divider and the system-accent (blue)
/// selection, where Vox's look is an inset, rounded panel with an indigo
/// selection.
struct VoxWindowView: View {
    /// UserDefaults key for the selected section; written directly by
    /// `StatusItemController.openWindow(section:)` to open on a pane. Keeps
    /// the old Settings window's key, so it reopens where it was.
    static let sectionKey = "settings.section"
    static let sidebarWidth: CGFloat = 212
    @ObservedObject var state: AppState
    /// Offscreen renders pin a section instead of reading the stored one.
    var pinned: VoxSection?
    // Persisted by identifier so the window reopens on the last section
    // across launches; `resolve` tolerates a stale value.
    @AppStorage(VoxWindowView.sectionKey) private var storedSection = VoxSection.initial.rawValue

    var body: some View {
        HStack(spacing: 0) {
            VoxSidebar(selection: selected, select: show)
                .frame(width: Self.sidebarWidth)
                .padding(8)
                .ignoresSafeArea(.container, edges: .top)
            Self.pane(for: selected, state: state, show: show)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background { backdrop }
        .modifier(GlassWindowChrome())
        .tint(VoxTheme.accent)
        // No SwiftUI minimum here: it would apply below the toolbar band
        // and grow the window's real minimum by its height. The window's
        // `contentMinSize` (the whole content, band included) is the one.
    }

    /// The desktop behind the window, blurred (a light, see-through
    /// material, `WindowBackdrop`); the sidebar and cards float over it.
    private var backdrop: some View {
        WindowBackdrop().ignoresSafeArea()
    }

    private var selected: VoxSection {
        pinned ?? VoxSection.resolve(storedSection)
    }

    private func show(_ section: VoxSection) {
        storedSection = section.rawValue
    }

    /// The detail pane for a section (also used by the offscreen renders).
    /// Above every pane: the unreadable-config banner, when there is one.
    static func pane(for section: VoxSection, state: AppState, show: @escaping (VoxSection) -> Void) -> some View {
        VStack(spacing: 0) {
            if let message = state.configLoadError {
                ConfigErrorBanner(state: state, message: message)
            }
            sectionPane(for: section, state: state, show: show)
        }
    }

    @ViewBuilder
    private static func sectionPane(for section: VoxSection, state: AppState, show: @escaping (VoxSection) -> Void) -> some View {
        switch section {
        case .history: HistoryPane(model: state.insights)
        case .meetings: MeetingsPane(model: state.meetings)
        case .insights: InsightsPane(model: state.insights, showHistory: { show(.history) })
        case .vocabulary: VocabularyPane(state: state)
        case .modes: ModesPane(state: state)
        case .appModes:
            AppModesPane(
                config: state.config, loadUsage: { await state.dictatedApps() }, save: { state.save($0) },
                loadUnreadable: { state.unreadableAppModeEntries() }
            )
        case .snippets:
            ComingSoonPane(
                section: "Snippets", systemImage: section.systemImage,
                message: "Short phrases you say that expand into text you dictate often."
            )
        case .general: GeneralPane(state: state)
        case .llm: LLMPane(state: state)
        case .evaluation:
            EvaluationPane(
                state: state, model: state.insights.evaluationModel, scheduler: state.insights.evaluation, show: show
            )
        case .output: OutputPane(state: state)
        case .privacy: PrivacyPane(
                state: state, model: state.insights, showHistory: { show(.history) }, showApps: { show(.appModes) }
            )
        }
    }
}

/// The floating sidebar panel: section groups, an indigo selection, and
/// up/down arrow keys to move between sections.
struct VoxSidebar: View {
    let selection: VoxSection
    let select: (VoxSection) -> Void
    @Environment(\.colorScheme) private var scheme

    static let radius: CGFloat = 16
    /// The panel's frame in the window's content (top-left origin), as
    /// last laid out; `--check-window-presence` checks the traffic lights
    /// against it.
    nonisolated(unsafe) static var measuredFrame = CGRect.null

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(VoxSection.Group.allCases) { group in
                    Text(group.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VoxTheme.headerText)
                        .padding(.leading, 10)
                        .padding(.top, 12)
                        .padding(.bottom, 3)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.sections) { section in
                        SidebarRow(section: section, selected: section == selection) { select(section) }
                    }
                }
            }
            // Clear of the traffic lights, which sit over the panel's top.
            .padding(.top, 34)
            .padding(.horizontal, 8)
            .padding(.bottom, 10)
        }
        .frame(maxHeight: .infinity)
        .modifier(SidebarPanel(radius: Self.radius))
        .background(GeometryReader { geometry in
            let frame = geometry.frame(in: .global)
            Color.clear
                .onAppear { VoxSidebar.measuredFrame = frame }
                .onChange(of: frame) { VoxSidebar.measuredFrame = $0 }
        })
        .voxArrowKeys { direction in
            let order = VoxSection.Group.allCases.flatMap(\.sections)
            guard let index = order.firstIndex(of: selection) else { return }
            switch direction {
            case .up where index > 0: select(order[index - 1])
            case .down where index < order.count - 1: select(order[index + 1])
            default: break
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sections")
    }
}

/// One sidebar row: indigo pill when selected, a soft wash on hover.
struct SidebarRow: View {
    let section: VoxSection
    var selected = false
    var action: () -> Void = {}
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? Color.white : VoxTheme.accentText)
                    .frame(width: 18)
                Text(section.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge = section.badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : VoxTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(selected ? Color.black.opacity(0.2) : Color.primary.opacity(0.08)))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? VoxTheme.accent : Color.primary.opacity(hovering ? 0.07 : 0))
                    .shadow(color: selected ? VoxTheme.accent.opacity(0.35) : .clear, radius: 6, y: 2)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The sidebar's floating panel: Liquid Glass on macOS 26+, a translucent
/// drawn panel before that; both with the Vox rim.
private struct SidebarPanel: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *), VoxTheme.usesGlass {
            content
                .glassEffect(.regular.tint(VoxTheme.glassLift(scheme)), in: shape) // contrast-ok: glass tint, not text
                .overlay(VoxRim(radius: radius))
        } else {
            content
                .background(
                    shape
                        .fill(scheme == .dark ? Color.white.opacity(0.09) : Color.white.opacity(0.55))
                        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.12), radius: 16, y: 6)
                )
                .overlay(VoxRim(radius: radius))
        }
    }
}

/// Shown above every pane while config.json can't be read. Vox is then
/// running on defaults and refuses to save over the file; this says so and
/// offers the ways out.
struct ConfigErrorBanner: View {
    @ObservedObject var state: AppState
    let message: String
    @State private var resetError: String?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Vox can't read its settings file", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(VoxTheme.warningText)
            Text(state.usingFallbackConfig
                ? "Until it's fixed, Vox uses default settings with history, Insights, recordings and analysis turned off, and won't save changes over the file. Fix it, then reload."
                : "Vox keeps the settings it last read, and won't save changes over the file until it's fixed. Fix it, then reload.")
                .fixedSize(horizontal: false, vertical: true)
                .font(.caption)
            Text(resetError ?? message)
                .font(.caption.monospaced())
                .foregroundStyle(VoxTheme.secondaryText)
                .lineLimit(4)
                .textSelection(.enabled)
            HStack {
                Button("Reload") { state.reloadConfig() }
                    .voxButton(.primary, size: .small)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([state.paths.configFile])
                }
                .voxButton(size: .small)
                Spacer()
                Button("Back Up and Use Defaults") {
                    if case .failure(let error) = state.resetUnreadableConfig() {
                        resetError = error.localizedDescription
                    }
                }
                .voxButton(size: .small)
                .help("Moves the file aside as config.invalid-<time>.json and starts over with default settings")
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VoxTheme.warningTint.opacity(contrast.voxIncreased ? 0.2 : 0.12)))
        .voxEdge(RoundedRectangle(cornerRadius: 12, style: .continuous), contrast.voxIncreased ? VoxTheme.warningTint : nil)
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }
}

/// The empty toolbar (`VoxWindowController.applyChrome`) is there only to
/// put the traffic lights on the sidebar's glass. Its band and the top
/// scroll-edge blur would lay an opaque strip across the window, so both
/// are hidden: the backdrop and the floating glass run to the top edge, as
/// in #58.
private struct GlassWindowChrome: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .scrollEdgeEffectHidden(true, for: .top)
        } else if #available(macOS 15, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}
