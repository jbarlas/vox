import AppKit
import SwiftUI
import VoxKit

/// Offscreen renders of the Vox window's App modes pane and the menu bar's
/// Mode menu from synthetic rules: `VOX_HOME=<scratch> VoxApp
/// --render-app-modes <dir>`. The rules are written to the scratch home's
/// config.json (the pane reads it, as in the app); nothing is read from or
/// written to the real support directory.
@MainActor
enum AppModesSnapshot {
    static let flag = "--render-app-modes"

    static func runIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: flag) else { return false }
        guard let home = ProcessInfo.processInfo.environment["VOX_HOME"], !home.isEmpty else {
            FileHandle.standardError.write(Data("error: set VOX_HOME to a scratch directory\n".utf8))
            exit(2)
        }
        let output = URL(fileURLWithPath: arguments.count > index + 1 ? arguments[index + 1] : ".")
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let config = demoConfig()
        // The window reads its config from the scratch home, like the app.
        let paths = VoxPaths(supportDirectory: URL(fileURLWithPath: home))
        do {
            try ConfigStore(paths: paths).save(config)
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
        VoxTheme.offscreenRender = true
        let state = AppState(paths: paths, tracksApps: false)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for (name, size) in [("default", VoxWindow.defaultSize), ("minimum", VoxWindow.minimumSize)] {
                let url = output.appendingPathComponent("window-app-modes-\(name)-\(scheme).png")
                InsightsSnapshot.render(
                    VoxWindowView(state: state, pinned: .appModes), size: size,
                    appearance: appearance, to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
            }
            // Increase Contrast (System Settings › Accessibility › Display).
            do {
                let contrast: NSAppearance.Name = appearance == .darkAqua ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua
                VoxTheme.forceIncreasedContrast = true
                defer { VoxTheme.forceIncreasedContrast = false }
                let url = output.appendingPathComponent("window-app-modes-\(scheme)-contrast.png")
                InsightsSnapshot.render(
                    VoxWindowView(state: state, pinned: .appModes), size: VoxWindow.defaultSize,
                    appearance: contrast, to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
            }
            let terminal = AppRef(bundleID: "com.apple.Terminal", name: "Terminal")
            let notes = AppRef(bundleID: "com.apple.Notes", name: "Notes")
            for (kind, app, picked) in [("app-rule", terminal, nil), ("default", notes, nil), ("picked", terminal, "smooth" as String?)] {
                let menu = ModeMenuSection(
                    config: config, app: app, pickedMode: .constant(picked),
                    setAppMode: { _, _ in }, removeAppMode: { _ in }, openAppModes: {}
                )
                .padding(14)
                .frame(width: 320, height: 52, alignment: .topLeading)
                let url = output.appendingPathComponent("mode-menu-\(kind)-\(scheme).png")
                InsightsSnapshot.render(menu, size: CGSize(width: 320, height: 52), appearance: appearance, to: url)
                print(url.path)
            }
        }
        // One app's settings open: Brave (Copy only, so no Restore
        // clipboard) and Terminal (Paste, so Restore clipboard shows).
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for (kind, id) in [("brave", "com.brave.browser"), ("terminal", "com.apple.terminal"), ("safari", "com.apple.safari")] {
                let pane = AppModesPane(config: config, loadUsage: { [] }, save: { _ in nil }, expanded: id)
                    .background(WindowBackdrop().ignoresSafeArea())
                let size = CGSize(width: 760, height: 820)
                let url = output.appendingPathComponent("apps-open-\(kind)-\(scheme).png")
                InsightsSnapshot.render(pane.frame(width: size.width, height: size.height), size: size, appearance: appearance, to: url)
                print(url.path)
            }
        }
        // The pane noting app_modes entries Vox skips (and keeps in the file).
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            let pane = AppModesPane(
                config: config, loadUsage: { [] }, save: { _ in nil },
                loadUnreadable: {
                    [AppModeRule.Unreadable(index: 4, message: "entry 5 is not a valid rule"),
                     AppModeRule.Unreadable(index: 5, message: "entry 6 repeats com.apple.mail; the first is used")]
                }
            )
            .background(WindowBackdrop().ignoresSafeArea())
            let size = CGSize(width: 700, height: 560)
            let url = output.appendingPathComponent("app-modes-unreadable-entries-\(scheme).png")
            InsightsSnapshot.render(pane.frame(width: size.width, height: size.height), size: size, appearance: appearance, to: url)
            print(url.path)
        }
        // The window while config.json can't be read (a separate scratch
        // folder under the same home, so the rules above stay intact).
        let broken = VoxPaths(supportDirectory: URL(fileURLWithPath: home).appendingPathComponent("unreadable-config"))
        try? broken.createSupportDirectories()
        try? Data(#"{"model": "base.en", "hotkey": "#.utf8).write(to: broken.configFile)
        let brokenState = AppState(paths: broken, tracksApps: false)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            let url = output.appendingPathComponent("window-config-unreadable-\(scheme).png")
            InsightsSnapshot.render(
                VoxWindowView(state: brokenState, pinned: .appModes), size: VoxWindow.defaultSize,
                appearance: appearance, to: url, hiddenTitleBar: true, desktop: true
            )
            print(url.path)
            // Privacy & data in the same state: Keep recordings says it
            // can't show the file's setting.
            let privacyURL = output.appendingPathComponent("window-privacy-config-unreadable-\(scheme).png")
            InsightsSnapshot.render(
                VoxWindowView(state: brokenState, pinned: .privacy),
                size: CGSize(width: VoxWindow.defaultSize.width, height: 1400),
                appearance: appearance, to: privacyURL, hiddenTitleBar: true, desktop: true
            )
            print(privacyURL.path)
        }
        exit(0)
    }

    static func demoConfig() -> VoxConfig {
        var config = VoxConfig()
        config.defaultMode = "smooth"
        // A closed port: this config is saved into the scratch home, and a
        // render must never reach a real LLM endpoint.
        config.llm.baseURL = "http://127.0.0.1:9/v1"
        config.output.destination = .autoPaste
        try? config.setAppMode(bundleId: "com.apple.Terminal", appName: "Terminal", mode: "raw")
        try? config.setAppMode(bundleId: "com.apple.mail", appName: "Mail", mode: "email")
        try? config.setAppMode(bundleId: "com.apple.dt.Xcode", appName: "Xcode", mode: "cleanup")
        // A rule whose mode was deleted by hand in config.json.
        config.appModes?.append(AppModeRule(bundleId: "com.example.Linear", appName: "Linear", mode: "Bug report"))
        // Per-app output and privacy (app_profiles, insights.excluded_apps).
        try? config.setAppOutput(bundleId: "com.apple.Terminal", appName: "Terminal", output: nil, restoreClipboard: false)
        try? config.setAppOutput(bundleId: "com.brave.Browser", appName: "Brave Browser", output: .copy, restoreClipboard: nil)
        try? config.setAppOutput(bundleId: "com.apple.Safari", appName: "Safari", output: .neither, restoreClipboard: nil)
        try? config.setAppPrivacy(bundleId: "com.apple.Safari", appName: "Safari", excludeFromInsights: false, skipSessionHistory: true)
        try? config.setAppPrivacy(bundleId: "com.tinyspeck.slackmacgap", appName: "Slack", excludeFromInsights: true, skipSessionHistory: false)
        return config
    }

    private static func usageItem(_ id: String, _ name: String, _ count: Int) -> AppUsage {
        AppUsage(app: AppRef(bundleID: id, name: name), bundleId: id, dictations: count)
    }
}
