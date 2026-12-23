import Foundation
import XCTest

/// Ties the views to `VoxColorSpec`: `VoxColorSpecTests` proves the palette
/// meets 4.5:1, and this scan of `Sources/VoxApp` fails on any text colour
/// drawn from outside it. System colours (`.secondary`, `.tertiary`,
/// `.red`, `.orange`, the tint, `VoxTheme.accent`) fall below 4.5:1 on
/// glass, and so does a tested colour made translucent.
///
/// The scan is call-aware, not line-based: it finds each
/// `foregroundStyle(` / `tint(` call and checks its whole argument, up to
/// the matching parenthesis and across lines. A call can opt out with
/// `// contrast-ok: <reason>` on any of its lines (a chart mark, a fill),
/// so each exception is visible in review.
final class TextColorLintTests: XCTestCase {
    private static let sources: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/VoxApp")

    /// Where the palette and the styled primitives live: these may use the
    /// raw APIs, to build the tested ones.
    private static let primitives: Set<String> = ["VoxTheme.swift"]

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    /// Anything in a foreground argument that isn't a tested text colour.
    private static let badForeground: [(String, NSRegularExpression)] = [
        ("system colour", regex(#"(?<![A-Za-z])\.(secondary|tertiary|quaternary|red|orange|yellow|green|blue|indigo|purple|pink|mint|teal|cyan|gray|brown|tint)\b"#)),
        ("accent fill colour as text", regex(#"accentColor|VoxTheme\.accent\b(?!Text)"#)),
        ("constructed colour", regex(#"\bColor\(|NSColor|nsColor"#)),
        // Opacity only on primary, and only at ≥ 70% (or the palette's
        // tested quiet alpha); a translucent tested colour is untested.
        ("translucent colour", regex(#"(?<!Color\.primary)(?<!\.primary)\.opacity\("#)),
        ("primary under 70%", regex(#"primary\.opacity\(0?\.[0-6]"#)),
    ]

    /// `tint(` may only be the window's indigo, primary, or cleared.
    private static let allowedTint = regex(#"^\s*(VoxTheme\.accent|Color\.primary|nil)\s*$"#)

    private static let wholeFile: [(String, NSRegularExpression)] = [
        ("foregroundColor (use foregroundStyle with a VoxTheme colour)", regex(#"\bforegroundColor\b"#)),
        // A borderless Menu draws its label in the window's tint (indigo,
        // 1.7:1 on dark glass): use voxMenuCapsule() or voxMenuText().
        ("raw menu style (use voxMenuCapsule() or voxMenuText())", regex(#"\.menuStyle\("#)),
        // The system placeholder is ~2:1: VoxTextField draws a tested one.
        ("raw TextField (use VoxTextField)", regex(#"(?<![A-Za-z])TextField\("#)),
        ("system accent colour", regex(#"Color\.accentColor"#)),
    ]

    struct Finding: CustomStringConvertible {
        let line: Int
        let rule: String
        let code: String
        var description: String { "\(line): \(rule)\n    \(code)" }
    }

    /// The source with comments blanked out (same length, newlines kept),
    /// so offsets still map to lines.
    private static func stripComments(_ source: String) -> String {
        var out = ""
        var inLine = false, inBlock = false, inString = false
        let chars = Array(source)
        var i = 0
        while i < chars.count {
            let c = chars[i], next = i + 1 < chars.count ? chars[i + 1] : "\0"
            if inLine {
                if c == "\n" { inLine = false; out.append(c) } else { out.append(" ") }
            } else if inBlock {
                if c == "*" && next == "/" { inBlock = false; out.append("  "); i += 1 } else { out.append(c == "\n" ? "\n" : " ") }
            } else if inString {
                if c == "\\" { out.append(c); out.append(next); i += 1 } else { if c == "\"" { inString = false }; out.append(c) }
            } else if c == "/" && next == "/" {
                inLine = true; out.append(" ")
            } else if c == "/" && next == "*" {
                inBlock = true; out.append("  "); i += 1
            } else {
                if c == "\"" { inString = true }
                out.append(c)
            }
            i += 1
        }
        return out
    }

    /// Lint one file's source; exposed for the self-test.
    static func lint(_ source: String) -> [Finding] {
        let code = stripComments(source)
        let originalLines = source.components(separatedBy: "\n")
        let ns = code as NSString
        func line(at offset: Int) -> Int {
            ns.substring(to: offset).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        }
        func optedOut(_ from: Int, _ to: Int) -> Bool {
            (line(at: from)...line(at: to)).contains { originalLines[$0 - 1].contains("contrast-ok:") }
        }
        /// The argument of the call whose "(" is at `open`, to its matching ")".
        func argument(from open: Int) -> NSRange? {
            var depth = 0
            for i in open..<ns.length {
                let c = ns.character(at: i)
                if c == 40 { depth += 1 } else if c == 41 {
                    depth -= 1
                    if depth == 0 { return NSRange(location: open + 1, length: i - open - 1) }
                }
            }
            return nil
        }
        var findings: [Finding] = []
        func report(_ range: NSRange, _ rule: String) {
            guard !optedOut(range.location, range.location + range.length) else { return }
            let first = line(at: range.location)
            findings.append(Finding(line: first, rule: rule, code: originalLines[first - 1].trimmingCharacters(in: .whitespaces)))
        }
        let full = NSRange(location: 0, length: ns.length)
        for match in regex(#"\bforegroundStyle\s*\("#).matches(in: code, range: full) {
            guard let arg = argument(from: match.range.location + match.range.length - 1) else { continue }
            let text = ns.substring(with: arg)
            let span = NSRange(location: match.range.location, length: arg.location + arg.length - match.range.location)
            for (rule, pattern) in badForeground where pattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil {
                report(span, "raw text colour: \(rule) (use a VoxTheme text colour)")
            }
        }
        for match in regex(#"\.tint\s*\("#).matches(in: code, range: full) {
            guard let arg = argument(from: match.range.location + match.range.length - 1) else { continue }
            let text = ns.substring(with: arg)
            if allowedTint.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) == nil {
                report(NSRange(location: match.range.location, length: arg.location + arg.length - match.range.location), "tint other than VoxTheme.accent / Color.primary / nil")
            }
        }
        for (rule, pattern) in wholeFile {
            for match in pattern.matches(in: code, range: full) { report(match.range, rule) }
        }
        return findings.sorted { $0.line < $1.line }
    }

    func testNoRawTextColoursInViews() throws {
        let files = try FileManager.default.subpathsOfDirectory(atPath: Self.sources.path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty, "no sources at \(Self.sources.path)")
        var failures: [String] = []
        for file in files.sorted() where !Self.primitives.contains((file as NSString).lastPathComponent) {
            let source = try String(contentsOf: Self.sources.appendingPathComponent(file), encoding: .utf8)
            failures += Self.lint(source).map { "\(file):\($0)" }
        }
        XCTAssert(failures.isEmpty, "\(failures.count) text colour(s) outside the tested palette:\n" + failures.joined(separator: "\n"))
    }

    /// The scan catches what the reviews found, including the ways past a
    /// line-based regex.
    func testRulesCatchKnownMisses() {
        let bad = [
            ".foregroundStyle(.red)",
            ".foregroundStyle(.tertiary)",
            "Text(x).foregroundStyle(.secondary)",
            "Text(x).font(.caption).foregroundStyle(\n    .secondary)",
            ".foregroundStyle(selected ? .secondary : .primary)",
            ".foregroundStyle(copied ? Color.green : VoxTheme.accent)",
            ".foregroundStyle(.tint)",
            ".foregroundStyle(Color.primary.opacity(0.5))",
            ".foregroundStyle(.primary.opacity(0.4))",
            ".foregroundStyle(Color.white.opacity(0.4))",
            ".foregroundStyle(Color.black.opacity(0.5))",
            ".foregroundStyle(VoxTheme.secondaryText.opacity(0.5))",
            ".foregroundStyle(Color(nsColor: .secondaryLabelColor))",
            ".foregroundStyle(Color(white: 0.6))",
            ".foregroundStyle(flag ? Color.primary.opacity(1) : .red)",
            "Link(\"x\", destination: u).tint(.red)",
            "text.foregroundColor = .secondary",
            "Menu { } label: { }.menuStyle(.borderlessButton)",
            "TextField(\"Name\", text: $x)",
        ]
        for source in bad {
            XCTAssertFalse(Self.lint(source).isEmpty, "not caught: \(source)")
        }
        let good = [
            ".foregroundStyle(VoxTheme.secondaryText)",
            ".foregroundStyle(VoxTheme.accentText)",
            ".foregroundStyle(selected ? Color.white : Color.primary)",
            ".foregroundStyle(Color.primary.opacity(0.7))",
            ".foregroundStyle(Color.primary.opacity(selected ? 1 : palette.quietTextAlpha))",
            ".foregroundStyle(\n    hovering ? Color.white : VoxTheme.accentText\n)",
            ".tint(VoxTheme.accent)",
            ".foregroundStyle(VoxTheme.accent.opacity(0.12)) // contrast-ok: chart fill",
            "// .foregroundStyle(.red) in a comment",
            "VoxTextField(\"Name\", text: $x)",
        ]
        for source in good {
            XCTAssertTrue(Self.lint(source).isEmpty, "false positive: \(source) → \(Self.lint(source))")
        }
    }
}
