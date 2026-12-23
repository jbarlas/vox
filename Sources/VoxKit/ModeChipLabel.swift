/// The menu bar's mode chip, longest label first: the popover shows the
/// first that fits beside Paste/Copy. A one-time pick always keeps
/// "next only", so it never looks like the app's own mode.
public enum ModeChipLabel {
    public static func candidates(appName: String?, mode: String, picked: Bool) -> [String] {
        let place = appName ?? "Mode"
        if picked {
            return ["\(place) · \(mode) · next only", "\(mode) · next only", "next only"]
        }
        return ["\(place) · \(mode)", mode]
    }
}
