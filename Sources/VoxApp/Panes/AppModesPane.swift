import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxKit

/// The Vox window's App modes pane: which mode Vox uses in each app.
///
/// Self-contained on purpose (plain inputs, no `AppState`), so the offscreen renders can feed
/// it synthetic data. The rules live in `VoxConfig.appModes`; resolution is
/// `ModeResolution` in VoxKit.
struct AppModesPane: View {
    let config: VoxConfig
    /// Apps dictated into recently, most first (`AppUsage.ranked`). Read
    /// off the main thread when the pane appears; the rules show at once
    /// and the counts fill in when it's done.
    let loadUsage: () async -> [AppUsage]
    @State private var usage: [AppUsage] = []
    /// Applies one change to the config; returns an error message, if any.
    let save: ((inout VoxConfig) throws -> Void) -> String?
    /// `app_modes` entries in config.json that Vox skips (and keeps).
    var loadUnreadable: () -> [AppModeRule.Unreadable] = { [] }
    @State private var unreadable: [AppModeRule.Unreadable] = []
    /// Lets Choose another app… be replaced offscreen.
    var chooseApp: () -> AppRef? = AppModesPane.chooseAppFromDisk
    @State private var error: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VoxPane(
            title: "App modes",
            subtitle: "Vox picks the mode from the app in front when you start dictating. Picking a mode in the menu bar overrides it for one dictation.",
            trailing: { addMenu }
        ) {
            VStack(spacing: 0) {
                HStack {
                    Text("App"); Spacer(); Text("Mode").padding(.trailing, 30)
                }
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                ForEach(config.appModeRules) { rule in
                    separator
                    ruleRow(rule)
                }
                separator
                defaultRow
            }
            .padding(.vertical, 4)
            .voxCard()
            if !unreadable.isEmpty {
                unreadableNote
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(VoxTheme.warningText)
            }
        }
        .onAppear { unreadable = loadUnreadable() }
        .task { usage = await loadUsage() }
    }

    // MARK: Rows

    /// Between rows: a hairline, solid under Increase Contrast.
    private var separator: some View {
        Rectangle()
            .fill(Color.primary.opacity(contrast.voxIncreased ? 0.45 : (scheme == .dark ? 0.12 : 0.09)))
            .frame(height: 1)
            .padding(.horizontal, 14)
    }

    private func ruleRow(_ rule: AppModeRule) -> some View {
        let count = usage.first { $0.bundleId.caseInsensitiveCompare(rule.bundleId) == .orderedSame }?.dictations
        let missing = config.mode(named: rule.mode) == nil
        return HStack(spacing: 10) {
            AppIconView(bundleId: rule.bundleId)
            VStack(alignment: .leading, spacing: 1) {
                Text(rule.appName ?? rule.bundleId)
                Group {
                    if missing {
                        Text("Mode '\(rule.mode)' no longer exists; uses \(config.defaultMode)")
                            .foregroundStyle(VoxTheme.warningText)
                    } else if let count {
                        Text("\(count) \(count == 1 ? "dictation" : "dictations") in the last 30 days")
                    } else {
                        Text(rule.bundleId)
                    }
                }
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
            }
            Spacer()
            Picker("Mode for \(rule.appName ?? rule.bundleId)", selection: Binding(
                get: { config.mode(named: rule.mode)?.name ?? "" },
                set: { mode in apply { try $0.setAppMode(bundleId: rule.bundleId, appName: rule.appName, mode: mode) } }
            )) {
                if missing { Text("—").tag("") }
                ForEach(config.modes, id: \.name) { Text($0.name).tag($0.name) }
            }
            .labelsHidden()
            .fixedSize()
            Button {
                apply { $0.removeAppMode(bundleId: rule.bundleId) }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(VoxIconButtonStyle())
            .help("Remove: \(rule.appName ?? "this app") uses the default mode again")
            .accessibilityLabel("Remove \(rule.appName ?? rule.bundleId)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private var defaultRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.dashed")
                .font(.system(size: 16))
                .foregroundStyle(VoxTheme.secondaryText)
                .frame(width: 24, height: 24)
            Text("Any other app")
            Spacer()
            Picker("Default mode", selection: Binding(
                get: { config.defaultMode },
                set: { mode in apply { try ConfigKeys.set("default_mode", to: mode, in: &$0) } }
            )) {
                ForEach(config.modes, id: \.name) { Text($0.name).tag($0.name) }
            }
            .labelsHidden()
            .fixedSize()
            Image(systemName: "minus.circle").hidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    // MARK: Add app

    /// Apps you dictate in that have no rule yet, most first; then running
    /// apps (for a new install with no history); then any app on disk.
    private var addMenu: some View {
        let ruled = Set(config.appModeRules.map(\.id))
        let dictated = usage.filter { !ruled.contains($0.bundleId.lowercased()) }.prefix(8)
        let dictatedIds = Set(dictated.map { $0.bundleId.lowercased() })
        let running = Self.runningApps().filter { app in
            guard let id = app.bundleID?.lowercased() else { return false }
            return !ruled.contains(id) && !dictatedIds.contains(id)
        }
        .prefix(8)
        return Menu {
            if !dictated.isEmpty {
                Section("Apps you dictate in") {
                    ForEach(Array(dictated), id: \.bundleId) { item in
                        Button("\(item.app.name ?? item.bundleId) (\(item.dictations))") { add(item.app) }
                    }
                }
            }
            if !running.isEmpty {
                Section("Open now") {
                    ForEach(Array(running), id: \.bundleID) { app in
                        Button(app.name ?? app.bundleID ?? "") { add(app) }
                    }
                }
            }
            Divider()
            Button("Choose another app…") {
                if let app = chooseApp() { add(app) }
            }
        } label: {
            Label("Add app", systemImage: "plus")
        }
        .menuIndicator(.hidden)
        .menuStyle(.button) // contrast-ok: drawn as a primary voxButton (white on indigo)
        .voxButton(.primary)
        .fixedSize()
        .help("Pick the mode Vox uses in another app")
    }

    /// A new rule starts on the default mode, so adding changes nothing
    /// until a mode is picked in its row.
    private func add(_ app: AppRef) {
        guard let bundleId = app.bundleID else { return }
        apply { try $0.setAppMode(bundleId: bundleId, appName: app.name, mode: $0.defaultMode) }
    }

    private func apply(_ change: (inout VoxConfig) throws -> Void) {
        error = save(change)
        unreadable = loadUnreadable()
    }

    /// Entries Vox can't use are ignored, not deleted: say so, so a typo in a
    /// hand edit doesn't just look like a missing rule.
    private var unreadableNote: some View {
        let count = unreadable.count
        return VStack(alignment: .leading, spacing: 2) {
            Label(
                count == 1
                    ? "1 entry in config.json's app_modes can't be read"
                    : "\(count) entries in config.json's app_modes can't be read",
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(VoxTheme.warningText)
            Text("Vox ignores \(count == 1 ? "it" : "them") and keeps \(count == 1 ? "it" : "them") in the file unchanged. Fix or remove \(count == 1 ? "it" : "them") there: \(unreadable.map(\.message).joined(separator: "; ")).")
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }

    // MARK: Apps on this Mac

    static func runningApps() -> [AppRef] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != me && $0.bundleIdentifier != nil }
            .map { AppRef(bundleID: $0.bundleIdentifier, name: $0.localizedName) }
            .sorted { ($0.name ?? "") < ($1.name ?? "") }
    }

    static func chooseAppFromDisk() -> AppRef? {
        let panel = NSOpenPanel()
        panel.title = "Choose an app"
        panel.prompt = "Add"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
            let id = bundle.bundleIdentifier
        else { return nil }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        return AppRef(bundleID: id, name: name)
    }
}

/// The app's own icon, or a generic one when it isn't installed.
struct AppIconView: View {
    let bundleId: String
    var size: CGFloat = 24

    var body: some View {
        Group {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
            } else {
                // Not installed (or not found): a neutral placeholder.
                Image(systemName: "app.dashed")
                    .font(.system(size: size * 0.75))
                    .foregroundStyle(VoxTheme.secondaryText)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
