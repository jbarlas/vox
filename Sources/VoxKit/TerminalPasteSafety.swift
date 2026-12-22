import Foundation

/// A shell runs whatever ends in a newline. Pasting a transcript that ends in
/// one into a terminal would execute the last line — so for a known terminal,
/// trailing newlines (and whitespace) are stripped before pasting. A
/// multi-line paste still needs the user's Return to run its last line;
/// shells with bracketed paste won't run the inner lines either.
public enum TerminalPasteSafety {
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "io.alacritty",
        "com.mitchellh.ghostty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
    ]

    public static func isTerminal(_ bundleID: String?) -> Bool {
        bundleID.map(terminalBundleIDs.contains) ?? false
    }

    public static func prepare(_ text: String, forBundleID bundleID: String?) -> String {
        guard isTerminal(bundleID) else { return text }
        var trimmed = Substring(text)
        while let last = trimmed.last, last.isWhitespace || last.isNewline { trimmed.removeLast() }
        return String(trimmed)
    }
}
