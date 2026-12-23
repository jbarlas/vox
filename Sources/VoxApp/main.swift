import AppKit

// main.swift's top-level code isn't @MainActor-isolated by default under
// strict concurrency, even though process launch always runs it on the main
// thread; assumeIsolated asserts that known fact instead of working around
// it.
MainActor.assumeIsolated {
    // Offscreen design renders (scripts/render-insights-snapshots.sh): exits
    // before any status item, hotkey or audio engine exists.
    if InsightsSnapshot.runIfRequested() { return }
    if AppModesSnapshot.runIfRequested() { return }
    if SendToSnapshot.runIfRequested() { return }
    if PillSnapshot.runIfRequested() { return }
    if EvaluationSnapshot.runIfRequested() { return }
    // Menu bar only: `.accessory` keeps Vox out of the Dock and the app
    // switcher; opening the Vox window makes it `.regular` until it closes.
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.accessory)
    // Without a main menu, standard editing shortcuts never reach text fields.
    MainMenu.install(on: application)
    application.run()
}
