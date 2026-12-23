import AppKit
import VoxKit

/// The alert before Vox deletes data for good: critical style (the caution
/// badge), the destructive button styled red, and Cancel as the default
/// button, so Return or Escape never deletes. Wording: `DestructiveConfirmation`.
enum DestructiveAlert {
    static func make(_ confirmation: DestructiveConfirmation) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message
        // The first button is the default (Return); a button titled Cancel
        // also takes Escape.
        let cancel = alert.addButton(withTitle: DestructiveConfirmation.cancelTitle)
        cancel.keyEquivalent = "\r"
        let confirm = alert.addButton(withTitle: confirmation.confirmTitle)
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        return alert
    }

    /// Shows the alert (as a sheet on the key window when there is one) and
    /// runs `onConfirm` only for the destructive button.
    @MainActor
    static func confirm(_ confirmation: DestructiveConfirmation, onConfirm: @escaping () -> Void) {
        let alert = make(confirmation)
        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window) { response in
                if response == .alertSecondButtonReturn { onConfirm() }
            }
        } else if alert.runModal() == .alertSecondButtonReturn {
            onConfirm()
        }
    }
}
