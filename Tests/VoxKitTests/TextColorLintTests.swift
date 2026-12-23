import Foundation
import XCTest

/// Ties the views to `VoxColorSpec`: `VoxColorSpecTests` proves the palette
/// meets 4.5:1, and this scan of `Sources/VoxApp` fails on any text colour
/// drawn from outside it. System colours (`.secondary`, `.tertiary`,
/// `.red`, `.orange`, the tint, `VoxTheme.accent`) fall below 4.5:1 on
/// glass. A line can opt out with `// contrast-ok: <reason>` (an icon,
/// a chart mark, a disabled state), so each exception is visible in review.
final class TextColorLintTests: XCTestCase {
    private static let sources: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/VoxApp")

    /// Where the palette and the styled primitives live: these may use the
    /// raw APIs, to build the tested ones.
    private static let primitives: Set<String> = ["VoxTheme.swift"]

    private struct Rule {
        let name: String
        let pattern: NSRegularExpression
        init(_ name: String, _ pattern: String) {
            self.name = name
            self.pattern = try! NSRegularExpression(pattern: pattern)
        }
    }

    /// Colours forbidden in a foreground (text) position.
    private static let foreground = Rule(
        "raw foreground colour (use VoxTheme.secondaryText / headerText / accentText / warningText / destructiveText)",
        #"foreground(Style|Color)\([^)]*(\.(secondary|tertiary|quaternary|red|orange|yellow|green|blue|indigo|purple|pink|mint|teal|cyan|gray|tint)\b|accentColor|VoxTheme\.accent\b(?!Text)|Color\.primary\.opacity\(0?\.[0-6])"#
    )

    private static let rules: [Rule] = [
        foreground,
        Rule("foregroundColor (use foregroundStyle with a VoxTheme colour)", #"\.foregroundColor\("#),
        // A borderless Menu draws its label in the window's tint (indigo,
        // 1.7:1 on dark glass): use voxMenuCapsule() or voxMenuText().
        Rule("raw menu style (use voxMenuCapsule() or voxMenuText())", #"\.menuStyle\("#),
        // The system placeholder is ~2:1: VoxTextField draws a tested one.
        Rule("raw TextField (use VoxTextField)", #"(?<![A-Za-z])TextField\("#),
        Rule("system accent colour", #"Color\.accentColor|\.tint\(\.accentColor\)"#),
    ]

    func testNoRawTextColoursInViews() throws {
        let files = try FileManager.default.subpathsOfDirectory(atPath: Self.sources.path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty, "no sources at \(Self.sources.path)")
        var failures: [String] = []
        for file in files.sorted() where !Self.primitives.contains((file as NSString).lastPathComponent) {
            let text = try String(contentsOf: Self.sources.appendingPathComponent(file), encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                if line.contains("contrast-ok:") { continue }
                let code = line.components(separatedBy: "//").first ?? line
                let range = NSRange(code.startIndex..., in: code)
                for rule in Self.rules where rule.pattern.firstMatch(in: code, range: range) != nil {
                    failures.append("\(file):\(index + 1): \(rule.name)\n    \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssert(failures.isEmpty, "\(failures.count) text colour(s) outside the tested palette:\n" + failures.joined(separator: "\n"))
    }

    /// The scan itself catches what the review found.
    func testRulesCatchKnownMisses() {
        let bad = [
            ".foregroundStyle(.red)",
            ".foregroundStyle(.tertiary)",
            "Text(x).foregroundStyle(.secondary)",
            ".foregroundStyle(selected ? .secondary : .primary)",
            ".foregroundStyle(copied ? Color.green : VoxTheme.accent)",
            ".foregroundStyle(.tint)",
            ".foregroundStyle(Color.primary.opacity(0.5))",
        ]
        for line in bad {
            let range = NSRange(line.startIndex..., in: line)
            XCTAssertNotNil(Self.foreground.pattern.firstMatch(in: line, range: range), line)
        }
        let good = [
            ".foregroundStyle(VoxTheme.secondaryText)",
            ".foregroundStyle(VoxTheme.accentText)",
            ".foregroundStyle(selected ? Color.white : Color.primary)",
            ".foregroundStyle(Color.primary.opacity(0.7))",
        ]
        for line in good {
            let range = NSRange(line.startIndex..., in: line)
            XCTAssertNil(Self.foreground.pattern.firstMatch(in: line, range: range), line)
        }
    }
}
