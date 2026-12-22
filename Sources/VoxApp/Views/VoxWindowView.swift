import AppKit
import ServiceManagement
import SwiftUI
import VoxCore
import VoxKit

/// The Vox window: a sidebar of sections (grouped per `VoxSection.Group`)
/// and a detail pane for the selected one. On macOS 26+ the sidebar is a
/// Liquid Glass panel floating over the content, which runs underneath it
/// (`backgroundExtensionEffect`); before that it is the standard sidebar.
struct VoxWindowView: View {
    /// UserDefaults key for the selected section; written directly by
    /// `StatusItemController.openWindow(section:)` to open on a pane. Keeps
    /// the old Settings window's key, so it reopens where it was.
    static let sectionKey = "settings.section"
    @ObservedObject var state: AppState
    /// Offscreen renders pin a section instead of reading the stored one.
    var pinned: VoxSection?
    // Persisted by identifier so the window reopens on the last section
    // across launches; `resolve` tolerates a stale value.
    @AppStorage(VoxWindowView.sectionKey) private var storedSection = VoxSection.initial.rawValue
    // `.all` and never anything else: the sidebar is the only way to reach a
    // section, so it must not be collapsible.
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: selection) {
                ForEach(VoxSection.Group.allCases) { group in
                    Section(group.title) {
                        ForEach(group.sections) { section in
                            SidebarRow(section: section).tag(section)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            Self.pane(for: selection.wrappedValue ?? .initial, state: state, show: show)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background { backdrop }
        }
        .modifier(NoSidebarToggle())
        .onChange(of: columnVisibility) { visibility in
            if visibility != .all { columnVisibility = .all }
        }
        .tint(VoxTheme.accent)
        .frame(minWidth: VoxWindow.minimumSize.width, minHeight: VoxWindow.minimumSize.height)
    }

    /// The desktop behind the window, blurred; on macOS 26+ it also extends
    /// under the floating glass sidebar.
    @ViewBuilder private var backdrop: some View {
        if #available(macOS 26, *), VoxTheme.usesGlass {
            WindowBackdrop().backgroundExtensionEffect().ignoresSafeArea()
        } else {
            WindowBackdrop().ignoresSafeArea()
        }
    }

    /// `List(selection:)` wants an optional and clears it on some deselect
    /// gestures; a section is always shown, so `nil` keeps the current one.
    private var selection: Binding<VoxSection?> {
        Binding(
            get: { pinned ?? VoxSection.resolve(storedSection) },
            set: { newValue in
                if let newValue { storedSection = newValue.rawValue }
            }
        )
    }

    private func show(_ section: VoxSection) {
        storedSection = section.rawValue
    }

    /// The detail pane for a section (also used by the offscreen renders).
    @ViewBuilder
    static func pane(for section: VoxSection, state: AppState, show: @escaping (VoxSection) -> Void) -> some View {
        switch section {
        case .history: HistoryPane(model: state.insights)
        case .insights: InsightsPane(model: state.insights, showHistory: { show(.history) })
        case .vocabulary: VocabularyPane(state: state)
        case .modes: ModesPane(state: state)
        case .appModes:
            ComingSoonPane(
                section: "App modes", systemImage: section.systemImage,
                message: "Pick the mode Vox uses in each app. Until then, the default mode and the mode switcher apply everywhere."
            )
        case .snippets:
            ComingSoonPane(
                section: "Snippets", systemImage: section.systemImage,
                message: "Short phrases you say that expand into text you dictate often."
            )
        case .general: GeneralPane(state: state)
        case .llm: LLMPane(state: state)
        case .output: OutputPane(state: state)
        case .privacy: PrivacyPane(state: state, model: state.insights, showHistory: { show(.history) })
        }
    }
}

struct SidebarRow: View {
    let section: VoxSection

    var body: some View {
        HStack(spacing: 6) {
            Label(section.title, systemImage: section.systemImage)
            Spacer(minLength: 4)
            if let badge = section.badge {
                Text(badge)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
        }
    }
}

/// The sidebar can't be collapsed, so it gets no toggle button (macOS 14+;
/// on 13 the toggle shows but the sidebar re-opens itself).
private struct NoSidebarToggle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14, *) {
            content.toolbar(removing: .sidebarToggle)
        } else {
            content
        }
    }
}
