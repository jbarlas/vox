/// The sections of the Vox window's sidebar, in sidebar order.
///
/// Lives in VoxKit (not VoxApp) so the ordering, grouping and identifiers can
/// be unit-tested without a Mac. `rawValue` is stable and safe to persist —
/// e.g. as the last-selected section — independent of the display title.
public enum VoxSection: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case history
    case meetings
    case insights
    case vocabulary
    case modes
    case appModes = "app-modes"
    case snippets
    case general
    case llm
    case evaluation
    case output
    case privacy

    public var id: String { rawValue }

    /// Sidebar group headers. A new section goes in whichever group its
    /// concern belongs to; a genuinely new concern gets a new group.
    public enum Group: String, CaseIterable, Hashable, Identifiable, Sendable {
        /// What you have dictated and recorded: the feed, meetings, stats.
        case activity
        /// How dictated text is shaped: vocabulary, modes, per-app modes.
        case writing
        /// How Vox itself behaves, and what it keeps.
        case settings

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .activity: return "Activity"
            case .writing: return "Writing"
            case .settings: return "Settings"
            }
        }

        /// Sections in this group, in sidebar order.
        public var sections: [VoxSection] {
            VoxSection.allCases.filter { $0.group == self }
        }
    }

    public var group: Group {
        switch self {
        case .history, .meetings, .insights: return .activity
        case .vocabulary, .modes, .appModes, .snippets: return .writing
        case .general, .llm, .evaluation, .output, .privacy: return .settings
        }
    }

    public var title: String {
        switch self {
        case .history: return "History"
        case .meetings: return "Meetings"
        case .insights: return "Insights"
        case .vocabulary: return "Vocabulary"
        case .modes: return "Modes"
        case .appModes: return "Apps"
        case .snippets: return "Snippets"
        case .general: return "General"
        case .llm: return "LLM"
        case .evaluation: return "Evaluation"
        case .output: return "Output"
        case .privacy: return "Privacy & data"
        }
    }

    /// SF Symbol name for the sidebar row.
    public var systemImage: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .meetings: return "person.2.wave.2"
        case .insights: return "chart.bar.xaxis"
        case .vocabulary: return "text.book.closed"
        case .modes: return "wand.and.stars"
        case .appModes: return "app.badge"
        case .snippets: return "text.quote"
        case .general: return "gearshape"
        case .llm: return "cloud"
        case .evaluation: return "checkmark.seal"
        case .output: return "doc.on.clipboard"
        case .privacy: return "hand.raised"
        }
    }

    /// A short tag shown after the title in the sidebar ("Soon" for a
    /// section that is only a placeholder so far).
    public var badge: String? {
        switch self {
        case .snippets: return "Soon"
        default: return nil
        }
    }

    /// The section shown when the window first opens.
    public static let initial: VoxSection = .history

    /// Resolves a persisted identifier, falling back to `initial` for an
    /// unknown or missing value. Identifiers from the old Settings window
    /// map to where their controls live now.
    public static func resolve(_ rawValue: String?) -> VoxSection {
        guard let rawValue else { return initial }
        if let section = VoxSection(rawValue: rawValue) { return section }
        switch rawValue {
        case "feedback": return .general
        // The old Settings window's App modes section (#57) stored this.
        case "appModes": return .appModes
        default: return initial
        }
    }
}
