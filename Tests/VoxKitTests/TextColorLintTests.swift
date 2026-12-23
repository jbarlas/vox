import Foundation
import XCTest

/// Ties the views to `VoxColorSpec` with an allowlist. `VoxColorSpecTests`
/// proves the palette meets 4.5:1; this scan of every file in
/// `Sources/VoxApp` outside the palette file (`exempt`) fails on any colour or
/// ShapeStyle that doesn't come from it:
///
/// - In a `foregroundStyle`/`foregroundColor`/`tint`/`accentColor`
///   argument, only `VoxTheme`'s text colours, `VoxTheme.accent` (tint),
///   `Color.primary`/`.primary`, `Color.white`/`.white` (on indigo),
///   `palette.…`, `nil`, and opacity on primary at ≥ 70% or a named
///   palette alpha. Any other `.member` style, `Color.`, constructor or
///   opacity fails.
/// - Anywhere: `Color.<x>` other than primary/white/black/clear, `Color(`,
///   `Color.init`, `.init(white:/red:`, `NSColor`, `HierarchicalShapeStyle`,
///   a system colour or ShapeStyle name (`.red`, `.tertiary`, `.placeholder`,
///   `.link`, …), `foregroundColor`, `.accentColor`.
/// - Tint-drawn text: `.buttonStyle(.link/.borderless/.borderlessButton)`,
///   `Link(`, a markdown link in a string, a raw `.menuStyle`, a raw
///   `TextField` (its placeholder is ~2:1).
/// - Opacity on a view (`).opacity(` or a line starting `.opacity(`): it
///   fades text below the tested values.
///
/// False positives are expected. Each needs `// contrast-ok: <reason>` on a
/// line the finding spans, and every waiver must appear in `waivers` below,
/// so a new exception shows up in review as a change to this file.
final class TextColorLintTests: XCTestCase {
    private static let sources: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/VoxApp")

    /// The palette file builds the tested colours from raw ones, and the
    /// offscreen render harness draws a stand-in desktop; neither is UI text.
    static let exempt: Set<String> = ["VoxTheme.swift", "InsightsSnapshot.swift", "PillSnapshot.swift"]

    /// Every `// contrast-ok:` in Sources/VoxApp, as "File.swift: reason".
    static let waivers: [String] = [
        "AppModesPane.swift: drawn as a primary voxButton (white on indigo)",
        "EvaluationPane.swift: chart series key, not a colour",
        "InsightsPane.swift: chart area fill",
        "InsightsPane.swift: chart rule line",
        "MainMenu.swift: a menu item kind, not a colour",
        "LiveTextBubbleView.swift: Text concatenation (macOS 13) needs foregroundColor, set to a tested colour",
        "PillView.swift: glass tint, not text",
        "PillView.swift: glyph on the indigo fill",
        "PillView.swift: the idle hairline's resting opacity, no text",
        "PopoverView.swift: glyph on the indigo fill",
        "SpeakerDetectionDownloadSheet.swift: link runs draw in the tint, set to the tested link colour",
        "RecentSessionsCard.swift: AttributedString's attribute, set to the tested colour",
        "RecentSessionsCard.swift: dashed border, not text",
        "RecentSessionsCard.swift: focus ring shown or hidden, not text",
        "RecordingOverlay.swift: HUD phase glyph, white on its tint",
        "RecordingOverlay.swift: glyph on the indigo fill",
        "RecordingOverlay.swift: pulsing recording dot, not text",
        "VoxWindowView.swift: glass tint, not text",
    ]

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// System colour and ShapeStyle names, caught anywhere as `.name`.
    /// `.secondary` and `.link` are left to the argument check: they are
    /// also Vox's button kind and a button style (caught on its own).
    static let styleNames = "tertiary|quaternary|quinary|placeholder|selection|separator|accentColor|red|orange|yellow|green|blue|indigo|purple|pink|mint|teal|cyan|gray|grey|brown"

    /// TEXT role (`foregroundStyle`, `foregroundColor`): only the tested
    /// text colours and primary (≥ 70%, or the tested quiet alpha). Fill and
    /// tint tokens (`VoxTheme.accent`, `warningTint`, `palette.fieldEdge`…)
    /// are rejected here. White passes only as one branch of a ternary whose
    /// other branch is a text colour (`selected ? Color.white : …`, text on
    /// the indigo selection).
    static let textToken = #"VoxTheme\.(?:secondaryText|headerText|accentText|warningText|destructiveText|previewTailText)\b"#
        + #"|(?:Color)?\.primary\.opacity\(\s*(?:0?\.[7-9]\d*|1(?:\.0*)?|palette\.quietTextAlpha|VoxColorSpec\.quietTextAlpha(?:Dark|Light)|selected \? 1 : palette\.quietTextAlpha)\s*\)"#
        + #"|(?:Color)?\.primary\b"#
    private static let allowedText = regex(textToken)
    private static let whiteBranch = [
        regex(#"\?\s*(?:Color)?\.white(?=\s*:\s*(?:\#(textToken)))"#),
        regex(#"(?<=\?)(\s*(?:\#(textToken))\s*:\s*)(?:Color)?\.white\b"#),
    ]

    /// TINT role (`tint`, `accentColor`): the indigo, primary, or cleared.
    private static let allowedTint = regex(#"VoxTheme\.accent\b|(?:Color)?\.primary\b|\bnil\b"#)

    private static let anywhere: [(String, NSRegularExpression)] = [
        ("colour outside the palette", regex(#"\bColor\.(?!primary\b|white\b|black\b|clear\b)\w+"#)),
        ("constructed colour", regex(#"\bColor\s*\(|\bColor\.init\b|\.init\(\s*(white|red|hue|nsColor)\s*:|\bNSColor\b|\bUIColor\b"#)),
        ("system ShapeStyle", regex(#"\bHierarchicalShapeStyle\b|(?<![\w)\]])\.(\#(styleNames))\b(?!\s*\()"#)),
        ("foregroundColor", regex(#"\bforegroundColor\b"#)),
        ("accentColor modifier", regex(#"\.accentColor\s*\("#)),
        ("tint-drawn button or link", regex(#"\.buttonStyle\(\s*\.(link|borderless|borderlessButton)\s*\)|\bLink\s*\("#)),
        ("raw menu style (use voxMenuCapsule() or voxMenuText())", regex(#"\.menuStyle\("#)),
        ("raw TextField (use VoxTextField)", regex(#"(?<![A-Za-z])TextField\("#)),
        ("opacity on a view", regex(#"[)}]\s*\.opacity\(|^\s*\.opacity\("#, .anchorsMatchLines)),
        ("brightness, blend or colour multiply on a view", regex(#"\.(brightness|blendMode|colorMultiply|saturation|contrast)\s*\("#)),
        ("control style that can draw its label in the tint", regex(#"\.buttonStyle\(\s*\.(bordered|borderedProminent|accessoryBar\w*)\s*\)|\.toggleStyle\(\s*\.button\s*\)"#)),
    ]

    struct Finding: CustomStringConvertible {
        let line: Int
        let rule: String
        let code: String
        var description: String { "\(line): \(rule)\n    \(code)" }
    }

    /// Comments and string contents blanked (same length, newlines kept),
    /// so offsets still map to lines and a "(" in a string can't unbalance
    /// a call. Markdown links are reported from the strings first.
    private static func blank(_ source: String) -> (code: String, markdownLinks: [Int]) {
        var out = ""
        var links: [Int] = []
        var inLine = false, inBlock = false, inString = false
        var literal = ""
        var literalStart = 0
        let chars = Array(source)
        var i = 0
        while i < chars.count {
            let c = chars[i], next = i + 1 < chars.count ? chars[i + 1] : "\0"
            if inLine {
                if c == "\n" { inLine = false; out.append(c) } else { out.append(" ") }
            } else if inBlock {
                if c == "*" && next == "/" { inBlock = false; out.append("  "); i += 1 } else { out.append(c == "\n" ? "\n" : " ") }
            } else if inString {
                if c == "\\" { out.append("  "); literal.append(c); literal.append(next); i += 1 } else if c == "\"" {
                    inString = false
                    out.append(c)
                    if literal.range(of: #"\[[^\]]+\]\([^)]+\)"#, options: .regularExpression) != nil { links.append(literalStart) }
                } else { literal.append(c); out.append(c == "\n" ? "\n" : " ") }
            } else if c == "/" && next == "/" {
                inLine = true; out.append(" ")
            } else if c == "/" && next == "*" {
                inBlock = true; out.append("  "); i += 1
            } else {
                if c == "\"" { inString = true; literal = ""; literalStart = out.utf16.count }
                out.append(c)
            }
            i += 1
        }
        return (out, links)
    }

    /// Lint one file's source; returns findings and the waivers it used.
    static func lint(_ source: String) -> (findings: [Finding], waivers: [String]) {
        let (code, markdownLinks) = blank(source)
        let originalLines = source.components(separatedBy: "\n")
        let ns = code as NSString
        var lineStarts = [0]
        for (index, unit) in code.utf16.enumerated() where unit == 10 { lineStarts.append(index + 1) }
        func line(at offset: Int) -> Int {
            var lo = 0, hi = lineStarts.count - 1
            while lo < hi { let mid = (lo + hi + 1) / 2; if lineStarts[mid] <= offset { lo = mid } else { hi = mid - 1 } }
            return lo + 1
        }
        var findings: [Finding] = []
        var used: [String] = []
        func report(_ range: NSRange, _ rule: String) {
            let lines = line(at: range.location)...line(at: range.location + max(0, range.length - 1))
            if let waived = lines.lazy.map({ originalLines[$0 - 1] }).first(where: { $0.contains("contrast-ok:") }) {
                let reason = waived.components(separatedBy: "contrast-ok:").last!.trimmingCharacters(in: .whitespaces)
                used.append(reason)
                if reason.isEmpty { findings.append(Finding(line: lines.lowerBound, rule: "waiver without a reason", code: waived)) }
                return
            }
            findings.append(Finding(line: lines.lowerBound, rule: rule, code: originalLines[lines.lowerBound - 1].trimmingCharacters(in: .whitespaces)))
        }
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
        let full = NSRange(location: 0, length: ns.length)
        func check(_ call: String, allowed: NSRegularExpression, white: Bool, rule: String) {
            for match in regex(#"\b(?:\#(call))\s*\("#).matches(in: code, range: full) {
                guard let arg = argument(from: match.range.location + match.range.length - 1) else { continue }
                var text = ns.substring(with: arg)
                // Comparisons in a condition (`kind == .original`) aren't colours.
                text = text.replacingOccurrences(of: #"[=!]=\s*\.\w+"#, with: "", options: .regularExpression)
                if white {
                    text = whiteBranch[0].stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "?")
                    text = whiteBranch[1].stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "$1")
                }
                let residue = allowed.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
                // Left over: conditions and operators are fine; any colour,
                // style member, constructor, palette member or opacity is not.
                if residue.range(of: #"(?<![\w)\]])\.\w|\bColor\b|\bVoxTheme\b|\bpalette\b|\bVoxColorSpec\b|\(|opacity"#, options: .regularExpression) != nil {
                    report(NSRange(location: match.range.location, length: arg.location + arg.length - match.range.location), rule)
                }
            }
        }
        check("foregroundStyle|foregroundColor", allowed: allowedText, white: true, rule: "text colour outside the tested text palette")
        check("tint|accentColor", allowed: allowedTint, white: false, rule: "tint other than VoxTheme.accent / primary / nil")
        for (rule, pattern) in anywhere {
            for match in pattern.matches(in: code, range: full) { report(match.range, rule) }
        }
        for offset in markdownLinks { report(NSRange(location: offset, length: 1), "markdown link (drawn in the tint)") }
        return (findings.sorted { $0.line < $1.line }, used)
    }

    func testNoColoursOutsideThePalette() throws {
        let files = try FileManager.default.subpathsOfDirectory(atPath: Self.sources.path)
            .filter { $0.hasSuffix(".swift") }.sorted()
        XCTAssertFalse(files.isEmpty, "no sources at \(Self.sources.path)")
        var failures: [String] = []
        var waivers: [String] = []
        for file in files where !Self.exempt.contains((file as NSString).lastPathComponent) {
            let source = try String(contentsOf: Self.sources.appendingPathComponent(file), encoding: .utf8)
            let result = Self.lint(source)
            failures += result.findings.map { "\(file):\($0)" }
            waivers += Set(result.waivers).sorted().map { "\((file as NSString).lastPathComponent): \($0)" }
        }
        XCTAssert(failures.isEmpty, "\(failures.count) colour use(s) outside the palette:\n" + failures.joined(separator: "\n"))
        XCTAssertEqual(waivers.sorted(), Self.waivers.sorted(), "contrast-ok waivers changed; list them in TextColorLintTests.waivers:\n" + waivers.sorted().map { "\"\($0)\"," }.joined(separator: "\n"))
    }

    /// Every pattern the reviews found, across all rounds.
    func testRegressionFixtures() {
        let bad = [
            // Round 1
            ".foregroundStyle(.red)",
            ".foregroundStyle(.tertiary)",
            "Text(x).foregroundStyle(.secondary)",
            ".foregroundStyle(.tint)",
            "Menu { } label: { }.menuStyle(.borderlessButton)",
            "TextField(\"Name\", text: $x)",
            ".foregroundStyle(copied ? Color.green : VoxTheme.accent)",
            // Round 2
            "Text(x).font(.caption).foregroundStyle(\n    .secondary)",
            ".foregroundStyle(selected ? .secondary : .primary)",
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
            // Round 3
            "Text(x).foregroundStyle(Color.red)",
            "Text(x).foregroundStyle(Color.secondary)",
            ".foregroundStyle(flag ? Color.secondary : Color.primary)",
            "Text(x).foregroundStyle(Color.gray)",
            "Text(x).foregroundStyle(HierarchicalShapeStyle.secondary)",
            "Text(x).foregroundStyle(.placeholder)",
            "Text(x).foregroundStyle(.link)",
            "Text(x).foregroundStyle(.quinary)",
            "Text(x).foregroundStyle(.selection)",
            "Text(x).foregroundStyle(Color.primary.opacity(fade))",
            "Text(x).foregroundStyle(Color.primary.opacity(1/3))",
            "Text(x).foregroundStyle(Color.primary).opacity(0.3)",
            "var tone: Color { .orange }",
            "Text(x).foregroundStyle(Color.init(white: 0.5))",
            "Text(x).foregroundStyle(.init(white: 0.5))",
            "Button(\"Docs\") {}.buttonStyle(.link)",
            "Button(\"Docs\") {}.buttonStyle(.borderless)",
            "Link(\"Docs\", destination: url)",
            "Text(\"See [the docs](https://example.com)\")",
            "Text(x).accentColor(.red)",
            ".foregroundStyle(\"(\" == s ? .secondary : .primary)",
            // Round 4
            "Text(x).foregroundStyle(VoxTheme.accent)",
            "Text(x).foregroundStyle(VoxTheme.secondaryText, VoxTheme.accent)",
            "Text(x).foregroundStyle(.white)",
            "Text(x).foregroundStyle(Color.white)",
            "Text(x).foregroundStyle(palette.fieldEdge)",
            "Text(x).foregroundStyle(palette.controlEdge ?? .primary)",
            "Text(x).foregroundStyle(Color.primary.opacity(VoxColorSpec.controlFillDark))",
            "Text(x).foregroundStyle(VoxTheme.warningTint)",
            "Text(x).foregroundStyle(VoxTheme.highlightFill)",
            "HStack { Text(x) }.opacity(0.3)",
            "Text(x).brightness(-0.4)",
            "Text(x).blendMode(.multiply)",
            "Text(x).colorMultiply(Color.black)",
            "Button(\"x\") {}.buttonStyle(.bordered)",
            "Toggle(\"x\", isOn: $on).toggleStyle(.button)",
            "Link(\"x\", destination: u).tint(VoxTheme.warningTint)",
        ]
        for source in bad {
            XCTAssertFalse(Self.lint(source).findings.isEmpty, "not caught: \(source)")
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
            "Text(\"a (b\").foregroundStyle(VoxTheme.secondaryText)",
            "voxButton(.secondary)",
            ".foregroundStyle(shown == .original ? VoxTheme.secondaryText : Color.primary)",
            "Button(\"x\") {}.buttonStyle(.plain)",
            ".foregroundStyle(selected ? Color.white : VoxTheme.secondaryText)",
            ".foregroundStyle(hovering ? Color.white : VoxTheme.accentText)",
            ".foregroundStyle(selected ? VoxTheme.accentText : .white)",
            ".tint(Color.primary)",
            ".tint(nil)",
        ]
        for source in good {
            XCTAssertTrue(Self.lint(source).findings.isEmpty, "false positive: \(source) → \(Self.lint(source).findings)")
        }
    }
}
