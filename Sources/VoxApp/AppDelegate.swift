import AppKit
import VoxCore
import VoxKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private var hotkeyManager: HotkeyManager?
    private let state = AppState()
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItemController = StatusItemController(state: state)
        installHotkey()
        if HUDDemo.isEnabled { state.runHUDDemo() }

        // Ask for the microphone at launch rather than mid-dictation, where the
        // prompt would eat the first seconds of speech.
        Task { _ = await AudioCapture.requestPermission() }

        state.onConfigChange = { [weak self] config in
            self?.hotkeyManager?.update(with: config.hotkey)
        }

        // `vox update` stops the app with SIGTERM. Quit through AppKit so
        // applicationWillTerminate still runs; the default action exits at once.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSignal = source
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Keep the normal event loop and hotkey release handling alive while
        // recording, transcribing, or delivering output. A new quit request is
        // made after that work finishes; no timeout cancels the dictation.
        state.prepareToTerminate { sender.terminate(nil) } ? .terminateNow : .terminateCancel
    }

    /// Clicking the Dock icon (shown only while the window is open, or
    /// minimised) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { statusItemController?.openWindow() }
        return true
    }

    /// The app menu's "About Vox". The panel is remembered so closing the
    /// Vox window closes it too, rather than leaving it up with no Dock icon.
    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: [.credits: Self.credits])
        statusItemController?.activationHost.aboutPanel = NSApp.keyWindow
    }

    /// Third-party credits under the version in About Vox.
    static var credits: NSAttributedString {
        let text = "Transcription: whisper.cpp (MIT).\nSpeaker detection: FluidAudio (Apache-2.0). " + DiarizationModels.attribution
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .paragraphStyle: style,
        ])
    }

    /// The app menu's "Settings…" (⌘,), reached through the responder chain.
    @objc func showSettings(_ sender: Any?) {
        statusItemController?.openWindow(section: .general)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager?.unregister()
    }

    private func installHotkey() {
        let manager = HotkeyManager(
            onPress: { [weak self] time in self?.state.hotkeyPressed(at: time) },
            onRelease: { [weak self] time in self?.state.hotkeyReleased(at: time) }
        )
        manager.update(with: state.config.hotkey)
        hotkeyManager = manager
    }
}
