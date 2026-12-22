import AppKit
import SwiftUI
import VoxKit

/// Offscreen renders of App modes and the menu bar's Mode menu from
/// synthetic rules and usage: `VOX_HOME=<scratch> VoxApp --render-app-modes
/// <dir>`. Nothing is read from or written to the real support directory;
/// edits in the rendered views go nowhere.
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
        _ = home
        let output = URL(fileURLWithPath: arguments.count > index + 1 ? arguments[index + 1] : ".")
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let config = demoConfig()
        let usage = [
            usageItem("com.apple.Terminal", "Terminal", 48), usageItem("com.apple.mail", "Mail", 31),
            usageItem("com.apple.Notes", "Notes", 22), usageItem("com.apple.Safari", "Safari", 15),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for (name, width) in [("default", CGFloat(660)), ("minimum", CGFloat(520))] {
                let pane = AppModesPane(config: config, loadUsage: { usage }, save: { _ in nil })
                    .padding(16)
                    .frame(width: width + 32, height: 360, alignment: .topLeading)
                let url = output.appendingPathComponent("app-modes-\(name)-\(scheme).png")
                InsightsSnapshot.render(pane, size: CGSize(width: width + 32, height: 360), appearance: appearance, to: url)
                print(url.path)
            }
            let terminal = AppRef(bundleID: "com.apple.Terminal", name: "Terminal")
            let notes = AppRef(bundleID: "com.apple.Notes", name: "Notes")
            for (state, app, picked) in [("app-rule", terminal, nil), ("default", notes, nil), ("picked", terminal, "smooth" as String?)] {
                let menu = ModeMenuSection(
                    config: config, app: app, pickedMode: .constant(picked),
                    setAppMode: { _, _ in }, removeAppMode: { _ in }, openAppModes: {}
                )
                .padding(14)
                .frame(width: 320, height: 130, alignment: .topLeading)
                let url = output.appendingPathComponent("mode-menu-\(state)-\(scheme).png")
                InsightsSnapshot.render(menu, size: CGSize(width: 320, height: 130), appearance: appearance, to: url)
                print(url.path)
            }
        }
        exit(0)
    }

    static func demoConfig() -> VoxConfig {
        var config = VoxConfig()
        config.defaultMode = "smooth"
        try? config.setAppMode(bundleId: "com.apple.Terminal", appName: "Terminal", mode: "raw")
        try? config.setAppMode(bundleId: "com.apple.mail", appName: "Mail", mode: "email")
        try? config.setAppMode(bundleId: "com.apple.dt.Xcode", appName: "Xcode", mode: "cleanup")
        // A rule whose mode was deleted by hand in config.json.
        config.appModes?.append(AppModeRule(bundleId: "com.example.Linear", appName: "Linear", mode: "Bug report"))
        return config
    }

    private static func usageItem(_ id: String, _ name: String, _ count: Int) -> AppUsage {
        AppUsage(app: AppRef(bundleID: id, name: name), bundleId: id, dictations: count)
    }
}
