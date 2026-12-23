import Foundation
import XCTest

/// Icons in the app are SF Symbols (`Image(systemName:)`, `Label(_:systemImage:)`),
/// never emoji or Unicode pictographs (▲, ✓, ⚠, ✋, 📋, …) typed into a string. A
/// glyph draws in whatever font is at hand, at the wrong weight and baseline,
/// and VoiceOver reads its Unicode name. This scans `Sources/VoxApp` outside
/// comments for arrows, shapes, dingbats, miscellaneous symbols and emoji.
///
/// Allowed: key names in shortcut text (`HotkeyManager.swift`: ↑ ↓ ← → for
/// the arrow keys, like ⌘ and ⌥), and the offscreen render harness's demo
/// text (`InsightsSnapshot.swift`, `PillSnapshot.swift`).
final class SymbolIconLintTests: XCTestCase {
    private static let sources: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/VoxApp")

    static let exempt: Set<String> = ["HotkeyManager.swift", "InsightsSnapshot.swift", "PillSnapshot.swift"]

    /// Arrows, Misc Technical (minus the modifier-key glyphs ⌘⌥⌃⇧, which are
    /// key names), Geometric Shapes, Misc Symbols, Dingbats, Misc Symbols and
    /// Arrows, and the emoji planes.
    static func isPictograph(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if [0x2318, 0x2325, 0x2303, 0x21E7].contains(v) { return false }
        return (0x2190...0x21FF).contains(v) || (0x2300...0x23FF).contains(v) || (0x25A0...0x27BF).contains(v)
            || (0x2B00...0x2BFF).contains(v) || (0x1F000...0x1FAFF).contains(v)
    }

    static func findings(in text: String, file: String) -> [String] {
        var out: [String] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let code = line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
            if let glyph = code.unicodeScalars.first(where: isPictograph) {
                out.append("\(file):\(index + 1): \"\(glyph)\" (U+\(String(glyph.value, radix: 16, uppercase: true))) — use an SF Symbol")
            }
        }
        return out
    }

    func testNoGlyphIconsInTheApp() throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && !Self.exempt.contains($0.lastPathComponent) }
        XCTAssertFalse(files.isEmpty, "found the app's sources")
        let found = try files.flatMap { try Self.findings(in: String(contentsOf: $0, encoding: .utf8), file: $0.lastPathComponent) }
        XCTAssertEqual(found, [], found.joined(separator: "\n"))
    }

    func testTheScanCatchesGlyphsButNotKeyNamesOrComments() {
        XCTAssertEqual(Self.findings(in: #"Text("▲ 12%")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Label("Privacy", title: "✋")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Text("Copied 📋")"#, file: "A.swift").count, 1)
        XCTAssertEqual(Self.findings(in: #"Text("⌘O")"#, file: "A.swift"), [])
        XCTAssertEqual(Self.findings(in: #"Text("Done") // ✓ not drawn"#, file: "A.swift"), [])
        XCTAssertEqual(Self.findings(in: #"Text("Settings › Output — on…")"#, file: "A.swift"), [])
    }
}
