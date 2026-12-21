import XCTest
@testable import VoxKit

final class EditMenuSpecTests: XCTestCase {
    private var items: [(title: String, action: String, key: String, modifiers: [EditMenuSpec.Modifier])] {
        EditMenuSpec.entries.compactMap {
            if case .item(let title, let action, let key, let modifiers) = $0 { return (title, action, key, modifiers) }
            return nil
        }
    }

    func testStandardEditingShortcutsAreAllPresent() {
        let expected: [String: (String, [EditMenuSpec.Modifier])] = [
            "undo:": ("z", [.command]),
            "redo:": ("z", [.command, .shift]),
            "cut:": ("x", [.command]),
            "copy:": ("c", [.command]),
            "paste:": ("v", [.command]),
            "selectAll:": ("a", [.command]),
        ]
        for (action, (key, modifiers)) in expected {
            let item = items.first { $0.action == action }
            XCTAssertNotNil(item, "missing \(action)")
            XCTAssertEqual(item?.key, key, action)
            XCTAssertEqual(item?.modifiers, modifiers, action)
        }
    }

    func testNoTwoItemsShareAShortcut() {
        let chords = items.filter { !$0.key.isEmpty }.map { "\($0.modifiers)\($0.key)" }
        XCTAssertEqual(Set(chords).count, chords.count)
    }

    func testActionsAreObjectiveCSelectorNames() {
        for item in items {
            XCTAssertTrue(item.action.hasSuffix(":"), item.action)
        }
    }
}
