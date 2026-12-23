import Foundation
import XCTest

/// Icons in Vox are SF Symbols (`Image(systemName:)`, `Label(_:systemImage:)`),
/// never emoji or Unicode pictographs (▲, ✓, ⚠, ✋, ℹ, 📋, …) typed into a
/// string. A glyph draws in whatever font is at hand, at the wrong weight and
/// baseline, and VoiceOver reads its Unicode name.
///
/// This scans every target whose strings reach the owner's screen: VoxApp, and
/// VoxKit and VoxCore, which hold HUD titles, alerts, Insights text and
/// permission details. VoxCLI is left out, since terminal output can't show
/// SF Symbols. Comments are skipped; a `//` inside a string literal (a URL)
/// is not a comment. A path in settings text uses "›", not "→".
///
/// Allowed, per file and per glyph (`allowed`):
/// - `HotkeyManager.swift`: ← → ↑ ↓, the arrow keys' names in shortcut text
///   (like ⌘ and ⌥, which are never flagged).
/// - `ModeDefinition.swift`: → in the default prompts' "before → after"
///   examples, which are text for the LLM.
/// - `ModeEval.swift`: → in the developer eval report's column names.
///
/// `exempt` files are skipped whole: the offscreen render harness's demo text.
final class SymbolIconLintTests: XCTestCase {
    private static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources")

    static let targets = ["VoxApp", "VoxKit", "VoxCore"]

    static let exempt: Set<String> = ["InsightsSnapshot.swift", "PillSnapshot.swift"]

    static let allowed: [String: Set<Character>] = [
        "HotkeyManager.swift": ["←", "→", "↑", "↓"],
        "ModeDefinition.swift": ["→"],
        "ModeEval.swift": ["→"],
    ]

    /// The modifier-key glyphs are key names, not icons.
    private static let keyNames: Set<UInt32> = [0x2318, 0x2325, 0x2303, 0x21E7]

    /// Arrows, Misc Technical, Geometric Shapes, Misc Symbols, Dingbats, Misc
    /// Symbols and Arrows, the emoji planes, and anything else Unicode marks
    /// as emoji (ℹ ‼ Ⓜ 〰 …) above Latin-1, except ™.
    static func isPictograph(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if keyNames.contains(v) { return false }
        if (0x2190...0x21FF).contains(v) || (0x2300...0x23FF).contains(v) || (0x25A0...0x27BF).contains(v)
            || (0x2B00...0x2BFF).contains(v) || (0x1F000...0x1FAFF).contains(v) {
            return true
        }
        let properties = scalar.properties
        return properties.isEmojiPresentation || (properties.isEmoji && v > 0xFF && v != 0x2122)
    }

    /// The line without its `//` comment, if any. A `//` inside a string
    /// literal (as in a URL) doesn't start a comment.
    static func code(of line: String) -> String {
        var inString = false
        var escaped = false
        var previous: Character?
        var out = ""
        for character in line {
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
            } else if character == "\"" {
                inString = true
            } else if character == "/", previous == "/" {
                out.removeLast()
                return out
            }
            out.append(character)
            previous = inString ? nil : character
        }
        return out
    }

    static func findings(in text: String, file: String) -> [String] {
        let allow = allowed[file] ?? []
        var out: [String] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let flagged = code(of: line).filter { character in
                !allow.contains(character) && character.unicodeScalars.contains(where: isPictograph)
            }
            if let glyph = flagged.first {
                let codes = glyph.unicodeScalars.map { "U+" + String($0.value, radix: 16, uppercase: true) }.joined(separator: " ")
                out.append("\(file):\(index + 1): \"\(glyph)\" (\(codes)) — use an SF Symbol (or › in a settings path)")
            }
        }
        return out
    }

    func testNoGlyphIconsInUIText() throws {
        var scanned = 0
        var found: [String] = []
        for target in Self.targets {
            let folder = Self.root.appendingPathComponent(target)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" && !Self.exempt.contains($0.lastPathComponent) }
            XCTAssertFalse(files.isEmpty, "found \(target)'s sources")
            scanned += files.count
            found += try files.flatMap { try Self.findings(in: String(contentsOf: $0, encoding: .utf8), file: $0.lastPathComponent) }
        }
        XCTAssertGreaterThan(scanned, 50)
        XCTAssertEqual(found, [], found.joined(separator: "\n"))
    }

    func testTheScanCatchesGlyphsButNotKeyNamesOrComments() {
        XCTAssertEqual(Self.findings(in: #"Text("▲ 12%")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"title: "✓ Copied""#, file: "HUDStateMachine.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Text("Copied 📋")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Text("ℹ About")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Text("Wait‼")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Text("See https://example.com ▲")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Text("System Settings → Privacy")"#, file: "OutputRouter.swift").count, 1)
        // A glyph icon in the hotkey file is still caught; only the arrow keys' names pass.
        XCTAssertEqual(Self.findings(in: #"Text("✓ set")"#, file: "HotkeyManager.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"case kVK_UpArrow: return "↑""#, file: "HotkeyManager.swift"), [])
        XCTAssertEqual(Self.findings(in: #"Text("⌘O ⌥⇧⌃")"#, file: "A.swift"), [])
        XCTAssertEqual(Self.findings(in: #"Text("Done") // ✓ not drawn"#, file: "A.swift"), [])
        XCTAssertEqual(Self.findings(in: #"Text("Settings › Output — on… 3×, Vox™ 1/2")"#, file: "A.swift"), [])
        XCTAssertEqual(Self.findings(in: #"Text("say \"hi\"") // → later"#, file: "A.swift"), [])
    }
}
