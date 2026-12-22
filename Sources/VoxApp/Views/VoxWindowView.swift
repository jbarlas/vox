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

/// Shown above every pane while config.json can't be read. Vox is then
/// running on defaults and refuses to save over the file; this says so and
/// offers the ways out.
struct ConfigErrorBanner: View {
    @ObservedObject var state: AppState
    let message: String
    @State private var resetError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Vox can't read its settings file", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            Text(state.usingFallbackConfig
                ? "Until it's fixed, Vox uses default settings with history, Insights and analysis turned off, and won't save changes over the file. Fix it, then reload."
                : "Vox keeps the settings it last read, and won't save changes over the file until it's fixed. Fix it, then reload.")
                .fixedSize(horizontal: false, vertical: true)
                .font(.caption)
            Text(resetError ?? message)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .textSelection(.enabled)
            HStack {
                Button("Reload") { state.reloadConfig() }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([state.paths.configFile])
                }
                Spacer()
                Button("Back Up and Use Defaults") {
                    if case .failure(let error) = state.resetUnreadableConfig() {
                        resetError = error.localizedDescription
                    }
                }
                .help("Moves the file aside as config.invalid-<time>.json and starts over with default settings")
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.12)))
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }
}
