import Foundation

/// The standard Edit menu, as data. Vox is an `.accessory` (menu bar) app
/// with no main menu of its own, and AppKit routes ⌘C/⌘V/⌘X/⌘A/⌘Z to text
/// fields *through* the main menu's key equivalents — without these items
/// those shortcuts do nothing in Settings. Kept platform-independent so the
/// shortcut table is unit-tested; `MainMenu` in VoxApp builds the NSMenu.
public enum EditMenuSpec {
    public enum Modifier: Equatable, Sendable {
        case command
        case shift
    }

    public enum Entry: Equatable, Sendable {
        /// `action` is an Objective-C selector name sent to the first
        /// responder, which every NSTextView/NSTextField already implements.
        case item(title: String, action: String, key: String, modifiers: [Modifier])
        case separator
    }

    public static let title = "Edit"

    public static let entries: [Entry] = [
        .item(title: "Undo", action: "undo:", key: "z", modifiers: [.command]),
        .item(title: "Redo", action: "redo:", key: "z", modifiers: [.command, .shift]),
        .separator,
        .item(title: "Cut", action: "cut:", key: "x", modifiers: [.command]),
        .item(title: "Copy", action: "copy:", key: "c", modifiers: [.command]),
        .item(title: "Paste", action: "paste:", key: "v", modifiers: [.command]),
        .item(title: "Delete", action: "delete:", key: "", modifiers: []),
        .item(title: "Select All", action: "selectAll:", key: "a", modifiers: [.command]),
    ]
}
