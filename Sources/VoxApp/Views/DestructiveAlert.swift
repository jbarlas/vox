import AppKit
import VoxKit

/// The alert before Vox deletes data for good: critical style (the caution
/// badge), the destructive button styled red, Cancel the default button
/// (Return), and Escape cancels too, so no key alone ever deletes. Wording:
/// `DestructiveConfirmation`. Every permanent delete in the app goes
/// through it, never a SwiftUI `confirmationDialog` (which can't make
/// Cancel the default).
enum DestructiveAlert {
    static func make(_ confirmation: DestructiveConfirmation) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message
        // The first button is the default. NSAlert gives a button titled
        // Cancel the Escape key, and Return replaces it, so Escape is
        // handled by `escapeResponse` instead.
        let cancel = alert.addButton(withTitle: DestructiveConfirmation.cancelTitle)
        cancel.keyEquivalent = "\r"
        let confirm = alert.addButton(withTitle: confirmation.confirmTitle)
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        return alert
    }

    /// Escape (or ⌘.) in the alert's window: Cancel's response. Nil for any
    /// other key or window, which then goes on as usual.
    static func escapeResponse(to event: NSEvent, in alert: NSAlert) -> NSApplication.ModalResponse? {
        guard event.type == .keyDown, event.window === alert.window || event.windowNumber == alert.window.windowNumber else { return nil }
        let isEscape = event.keyCode == 53
        let isCommandPeriod = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command && event.charactersIgnoringModifiers == "."
        return isEscape || isCommandPeriod ? .alertFirstButtonReturn : nil
    }

    /// Shows the alert (as a sheet on the key window when there is one) and
    /// runs `onConfirm` only for the destructive button.
    @MainActor
    static func confirm(_ confirmation: DestructiveConfirmation, onConfirm: @escaping () -> Void) {
        let alert = make(confirmation)
        let window = NSApp.keyWindow
        nonisolated(unsafe) var monitor: Any?
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let response = escapeResponse(to: event, in: alert) else { return event }
            if let window, alert.window.sheetParent === window {
                window.endSheet(alert.window, returnCode: response)
            } else {
                NSApp.stopModal(withCode: response)
            }
            return nil
        }
        let finish = { (response: NSApplication.ModalResponse) in
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if response == .alertSecondButtonReturn { onConfirm() }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }
}
