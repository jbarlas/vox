import AppKit
import VoxKit

/// A main menu for a menu bar app. It is never visible (`.accessory` apps
/// show no menu bar), but AppKit still matches key equivalents against it
/// while a Vox window is key — that is what makes ⌘C/⌘V/⌘X/⌘A/⌘Z work in
/// every text field in Settings.
@MainActor
enum MainMenu {
    static func install(on application: NSApplication) {
        let mainMenu = NSMenu()
        // The first top-level item is always the application menu.
        mainMenu.addItem(NSMenuItem(title: "Vox", action: nil, keyEquivalent: ""))
        mainMenu.items[0].submenu = NSMenu(title: "Vox")

        let editItem = NSMenuItem(title: EditMenuSpec.title, action: nil, keyEquivalent: "")
        editItem.submenu = editMenu()
        mainMenu.addItem(editItem)
        application.mainMenu = mainMenu
    }

    static func editMenu() -> NSMenu {
        let menu = NSMenu(title: EditMenuSpec.title)
        for entry in EditMenuSpec.entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .item(let title, let action, let key, let modifiers):
                // nil target: sent down the responder chain to the focused field.
                let item = NSMenuItem(title: title, action: NSSelectorFromString(action), keyEquivalent: key)
                var mask: NSEvent.ModifierFlags = []
                for modifier in modifiers {
                    switch modifier {
                    case .command: mask.insert(.command)
                    case .shift: mask.insert(.shift)
                    }
                }
                item.keyEquivalentModifierMask = mask
                menu.addItem(item)
            }
        }
        return menu
    }
}
