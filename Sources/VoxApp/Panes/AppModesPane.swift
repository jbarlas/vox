import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxKit

/// The Vox window's Apps pane: one profile per app (mode, what happens
/// after dictating, and its privacy rules). Each row is a summary; clicking
/// it opens the app's settings in place.
///
/// Self-contained on purpose (plain inputs, no `AppState`), so the offscreen renders can feed
/// it synthetic data. The settings live in three places (`AppProfile` in
/// VoxKit says why): `app_modes`, `app_profiles` and
/// `insights.excluded_apps`; resolution is `ModeResolution` and
/// `VoxConfig.resolvedOutput`.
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
    /// The app whose settings are open (its lowercased bundle id).
    @State var expanded: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VoxPane(
            title: "Apps",
            subtitle: "What Vox does in each app: the mode, what happens after dictating, and what it keeps. Anything left on Default follows \"Any other app\". Picking a mode in the menu bar overrides it for one dictation.",
            trailing: { addMenu }
        ) {
            VStack(spacing: 0) {
                ForEach(Array(config.appProfileList.enumerated()), id: \.element.id) { index, profile in
                    if index > 0 { separator }
                    profileRow(profile)
                }
                if !config.appProfileList.isEmpty { separator }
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

    private func usageCount(_ bundleId: String) -> Int? {
        usage.first { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame }?.dictations
    }

    /// Whether nothing keeps a dictation in this app: neither pasted nor
    /// copied, and not in History either.
    private func keepsNothing(_ profile: AppProfile) -> Bool {
        let destination = config.resolvedOutput(for: profile.bundleId).destination
        return destination == .none && !(config.output.keepSessionHistory && !profile.skipSessionHistory)
    }

    /// "raw · Copy only · no History": only what differs from the default.
    private func summary(_ profile: AppProfile) -> String {
        var parts: [String] = []
        if let mode = profile.mode { parts.append(mode) }
        if let output = profile.output { parts.append(output.title) }
        if profile.restoreClipboard == false { parts.append("no clipboard restore") }
        if profile.restoreClipboard == true { parts.append("restores clipboard") }
        if profile.skipSessionHistory { parts.append("no History") }
        if profile.excludeFromInsights { parts.append("Insights off") }
        return parts.isEmpty ? "Default" : parts.joined(separator: " · ")
    }

    private func profileRow(_ profile: AppProfile) -> some View {
        let open = expanded == profile.id
        let missing = profile.mode.map { config.mode(named: $0) == nil } ?? false
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { expanded = open ? nil : profile.id }
            } label: {
                HStack(spacing: 10) {
                    AppIconView(bundleId: profile.bundleId)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(profile.displayName).fontWeight(open ? .semibold : .regular)
                        Group {
                            if missing, let mode = profile.mode {
                                Text("Mode '\(mode)' no longer exists; uses \(config.defaultMode)")
                                    .foregroundStyle(VoxTheme.warningText)
                            } else if let count = usageCount(profile.bundleId) {
                                Text("\(count) \(count == 1 ? "dictation" : "dictations") in the last 30 days")
                            } else {
                                Text(profile.bundleId)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(VoxTheme.secondaryText)
                    }
                    Spacer()
                    if !open {
                        Text(summary(profile))
                            .font(.callout)
                            .foregroundStyle(VoxTheme.secondaryText)
                            .lineLimit(1)
                        if keepsNothing(profile) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(VoxTheme.warningText)
                                .help("Nothing keeps this text: copy it from the menu bar right after dictating")
                                .accessibilityLabel("Text not kept")
                        }
                    }
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VoxTheme.secondaryText)
                        .frame(width: 14)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(profile.displayName): \(summary(profile))")
            .accessibilityHint(open ? "Closes this app's settings" : "Opens this app's settings")
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            if open {
                profileDetail(profile)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
    }

    /// The app's settings, opened in place. Each field starts on Default.
    @ViewBuilder
    private func profileDetail(_ profile: AppProfile) -> some View {
        let name = profile.displayName
        let effective = config.resolvedOutput(for: profile.bundleId)
        VStack(alignment: .leading, spacing: 10) {
            detailRow("Mode") {
                Picker("Mode for \(name)", selection: Binding(
                    get: { profile.mode.flatMap { config.mode(named: $0)?.name } ?? "" },
                    set: { mode in
                        apply { config in
                            if mode.isEmpty {
                                config.removeAppMode(bundleId: profile.bundleId)
                                // Keep the row while it's open.
                                if config.appProfile(for: profile.bundleId) == nil {
                                    try config.addAppProfile(bundleId: profile.bundleId, appName: profile.appName)
                                }
                            } else {
                                try config.setAppMode(bundleId: profile.bundleId, appName: profile.appName, mode: mode)
                            }
                        }
                    }
                )) {
                    Text("Default · \(config.defaultMode)").tag("")
                    if let mode = profile.mode, config.mode(named: mode) == nil { Text("\(mode) (missing)").tag(mode) }
                    ForEach(config.modes, id: \.name) { Text($0.name).tag($0.name) }
                }
                .labelsHidden()
                .fixedSize()
            }
            detailRow("After dictating") {
                PillPicker(
                    label: "After dictating in \(name)",
                    items: [
                        ("", "Default"),
                        (AppOutput.paste.rawValue, "Paste"),
                        (AppOutput.copy.rawValue, "Copy"),
                        (AppOutput.neither.rawValue, "Neither"),
                    ],
                    selection: Binding(
                        get: { profile.output?.rawValue ?? "" },
                        set: { raw in
                            apply {
                                try $0.setAppOutput(
                                    bundleId: profile.bundleId, appName: profile.appName,
                                    output: AppOutput(rawValue: raw), restoreClipboard: profile.restoreClipboard
                                )
                            }
                        }
                    )
                )
            }
            if effective.destination == .autoPaste {
                detailRow("Restore clipboard") {
                    PillPicker(
                        label: "Restore clipboard after pasting in \(name)",
                        items: [
                            (0, "Default · \(config.output.restoresClipboardAfterPaste ? "On" : "Off")"),
                            (1, "On"),
                            (2, "Off"),
                        ],
                        selection: Binding(
                            get: { profile.restoreClipboard.map { $0 ? 1 : 2 } ?? 0 },
                            set: { pick in
                                apply {
                                    try $0.setAppOutput(
                                        bundleId: profile.bundleId, appName: profile.appName,
                                        output: profile.output, restoreClipboard: pick == 0 ? nil : pick == 1
                                    )
                                }
                            }
                        )
                    )
                }
            }
            Toggle("Keep in History", isOn: Binding(
                get: { !profile.skipSessionHistory },
                set: { keep in
                    apply {
                        try $0.setAppPrivacy(
                            bundleId: profile.bundleId, appName: profile.appName,
                            excludeFromInsights: profile.excludeFromInsights, skipSessionHistory: !keep
                        )
                    }
                }
            ))
            .toggleStyle(VoxSwitchStyle())
            Toggle("Count in Insights", isOn: Binding(
                get: { !profile.excludeFromInsights },
                set: { count in
                    apply {
                        try $0.setAppPrivacy(
                            bundleId: profile.bundleId, appName: profile.appName,
                            excludeFromInsights: !count, skipSessionHistory: profile.skipSessionHistory
                        )
                    }
                }
            ))
            .toggleStyle(VoxSwitchStyle())
            HStack(alignment: .firstTextBaseline) {
                Group {
                    if keepsNothing(profile) {
                        Text(detailNote(profile, effective: effective)).foregroundStyle(VoxTheme.warningText)
                    } else {
                        Text(detailNote(profile, effective: effective)).foregroundStyle(VoxTheme.secondaryText)
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                // Privacy is never turned off as a side effect: with a
                // privacy rule the reset covers mode and output only, and the
                // row stays for Keep in History / Count in Insights.
                let keepsPrivacy = profile.excludeFromInsights || profile.skipSessionHistory
                Button(keepsPrivacy ? "Reset mode and output" : "Reset to default") {
                    apply { config in
                        config.removeAppProfile(bundleId: profile.bundleId)
                    }
                    if !keepsPrivacy { expanded = nil }
                }
                .voxButton(.secondary, size: .small)
                .help(keepsPrivacy
                    ? "Mode and output follow Any other app again. Keep in History and Count in Insights stay as they are."
                    : "Remove \(name) from the list: it follows Any other app again")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(contrast.voxIncreased ? 0.08 : 0.04))
        )
    }

    private func detailNote(_ profile: AppProfile, effective: ResolvedOutput) -> String {
        if keepsNothing(profile) {
            return "Neither pasted, copied nor kept in History: copy it from the menu bar right after dictating."
        }
        switch effective.destination {
        case .none: return "Kept in History and the menu bar; nothing is pasted or copied."
        case .clipboard: return "Copied to the clipboard; paste it where you want it."
        default:
            if !config.output.keepSessionHistory { return "Session history is off for every app (Privacy & data)." }
            return "Restore clipboard puts back what you'd copied, after pasting."
        }
    }

    private func detailRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 130, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    private var defaultRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.dashed")
                .font(.system(size: 16))
                .foregroundStyle(VoxTheme.secondaryText)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text("Any other app")
                Text("After dictating: \(Self.defaultOutputTitle(config.output.destination)) · set in Output")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            }
            Spacer()
            Picker("Default mode", selection: Binding(
                get: { config.defaultMode },
                set: { mode in apply { try ConfigKeys.set("default_mode", to: mode, in: &$0) } }
            )) {
                ForEach(config.modes, id: \.name) { Text($0.name).tag($0.name) }
            }
            .labelsHidden()
            .fixedSize()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).frame(width: 14).hidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    static func defaultOutputTitle(_ destination: OutputConfig.Destination) -> String {
        switch destination {
        case .autoPaste: return "Paste"
        case .none: return "Keep in history"
        case .clipboard, .stdout, .json: return "Copy"
        }
    }

    // MARK: Add app

    /// Apps you dictate in that have no rule yet, most first; then running
    /// apps (for a new install with no history); then any app on disk.
    private var addMenu: some View {
        let ruled = Set(config.appProfileList.map(\.id))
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
        .help("Choose what Vox does in another app")
    }

    /// A new app starts with everything on Default, so adding changes
    /// nothing until a setting is picked; its settings open at once.
    private func add(_ app: AppRef) {
        guard let bundleId = app.bundleID else { return }
        apply { try $0.addAppProfile(bundleId: bundleId, appName: app.name) }
        expanded = bundleId.lowercased()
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
