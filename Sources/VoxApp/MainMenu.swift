import AppKit
import VoxKit

/// The main menu. It shows only while the Vox window is open (Vox is then a
/// regular app; otherwise `.accessory` apps show no menu bar), but AppKit
/// matches key equivalents against it whenever a Vox window is key — that
/// is what makes ⌘C/⌘V/⌘X/⌘A/⌘Z work in every text field, and ⌘W/⌘Q
/// close the window and quit.
@MainActor
enum MainMenu {
    static func install(on application: NSApplication) {
        let mainMenu = NSMenu()
        // The first top-level item is always the application menu.
        mainMenu.addItem(NSMenuItem(title: "Vox", action: nil, keyEquivalent: ""))
        mainMenu.items[0].submenu = appMenu()

        let editItem = NSMenuItem(title: EditMenuSpec.title, action: nil, keyEquivalent: "")
        editItem.submenu = editMenu()
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        application.windowsMenu = windowMenu
        application.mainMenu = mainMenu
    }

    /// Settings, Hide and Quit; nil targets go down the responder chain to
    /// the app (and its delegate, for "Settings…").
    static func appMenu() -> NSMenu {
        let menu = NSMenu(title: "Vox")
        menu.addItem(NSMenuItem(title: "About Vox", action: #selector(AppDelegate.showAbout(_:)), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Hide Vox", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let others = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(others)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Vox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    static func editMenu() -> NSMenu {
        let menu = NSMenu(title: EditMenuSpec.title)
        for entry in EditMenuSpec.entries {
            switch entry {
            case .separator: // contrast-ok: a menu item kind, not a colour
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
