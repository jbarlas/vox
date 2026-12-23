import Foundation

/// Settings for Insights (per-dictation usage stats plus an optional LLM pass
/// that tags each dictation with a topic and a one-line summary).
///
/// Every field is Optional: `config.json` predates this section and a
/// missing key must decode as "use the default", never fail. Read the
/// resolved values through the computed accessors, not the raw fields.
public struct InsightsConfig: Codable, Sendable, Equatable {
    public enum Schedule: String, Codable, Sendable, CaseIterable {
        /// After a minute without dictating, in small batches.
        case idle
        /// Right after each dictation is delivered.
        case afterEach
        /// Only from "Analyze now" or `vox stats analyze`.
        case manual
    }

    /// Stats rows at all. `nil` → on.
    public var enabled: Bool?
    /// Record the frontmost app's bundle id and name. `nil` → on.
    public var recordApp: Bool?
    /// The LLM topic/summary pass. `nil` → off (opt-in).
    public var llmAnalysis: Bool?
    public var llmSchedule: Schedule?
    /// Points the analysis pass at a different endpoint/model than the one
    /// modes use. `nil` → exactly `config.llm`.
    public var analysisLLM: AnalysisLLMOverride?
    /// Which model the analysis pass uses. `nil` → `.dictation`, unless an
    /// `analysisLLM` override was already set (then `.custom`, so an
    /// existing choice keeps working). See `InsightsAnalysisPolicy.swift`.
    public var analysisModelSource: AnalysisModelSource?
    /// Per-app rules, keyed by bundle id.
    public var excludedApps: [AppExclusion]?
    /// Drop stats rows (and their analyses) older than this. `nil` → keep
    /// forever.
    public var retentionDays: Int?
    /// The user's own typing speed, for the "× typing" comparison. `nil` →
    /// compare against `averageTypingWPM`.
    public var typingWPM: Int?
    /// High-level categories for the analysis pass, in display order.
    /// `nil` → `InsightsCategories.defaultList`. "Other" is always added.
    public var categories: [String]?

    public init(
        enabled: Bool? = nil,
        recordApp: Bool? = nil,
        llmAnalysis: Bool? = nil,
        llmSchedule: Schedule? = nil,
        analysisLLM: AnalysisLLMOverride? = nil,
        analysisModelSource: AnalysisModelSource? = nil,
        excludedApps: [AppExclusion]? = nil,
        retentionDays: Int? = nil,
        typingWPM: Int? = nil,
        categories: [String]? = nil
    ) {
        self.enabled = enabled
        self.recordApp = recordApp
        self.llmAnalysis = llmAnalysis
        self.llmSchedule = llmSchedule
        self.analysisLLM = analysisLLM
        self.analysisModelSource = analysisModelSource
        self.excludedApps = excludedApps
        self.retentionDays = retentionDays
        self.typingWPM = typingWPM
        self.categories = categories
    }

    public static let `default` = InsightsConfig()

    /// See `RecordingConfig.CodingKeys` for why acronyms are spelled out.
    enum CodingKeys: String, CodingKey {
        case enabled
        case recordApp
        case llmAnalysis
        case llmSchedule
        case analysisLLM = "analysisLlm"
        case analysisModelSource
        case excludedApps
        case retentionDays
        case typingWPM = "typingWpm"
        case categories
    }

    /// A commonly quoted average adult typing speed. Labelled as an average
    /// wherever it is shown.
    public static let averageTypingWPM = 40
    public static let retentionChoices: [Int?] = [nil, 30, 90, 365]

    public var isEnabled: Bool { enabled ?? true }
    public var recordsApp: Bool { recordApp ?? true }
    public var analysisEnabled: Bool { llmAnalysis ?? false }
    public var schedule: Schedule { llmSchedule ?? .idle }
    public var modelSource: AnalysisModelSource {
        analysisModelSource ?? ((analysisLLM?.isEmpty ?? true) ? .dictation : .custom)
    }
    public var exclusions: [AppExclusion] { excludedApps ?? [] }
    public var comparisonTypingWPM: Int { typingWPM.flatMap { $0 > 0 ? $0 : nil } ?? Self.averageTypingWPM }
    public var usesOwnTypingWPM: Bool { (typingWPM ?? 0) > 0 }
    /// The resolved category list, always ending in "Other".
    public var categoryList: [String] {
        InsightsCategories.normalize(categories ?? InsightsCategories.defaultList)
    }

    public func exclusion(for bundleID: String?) -> AppExclusion? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return exclusions.first { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    /// Whether a dictation started in `bundleID` should get a stats row.
    public func recordsStats(for bundleID: String?) -> Bool {
        isEnabled && exclusion(for: bundleID)?.excludeFromInsights != true
    }

    /// Whether a dictation started in `bundleID` should be appended to
    /// `sessions.json`. Independent of `enabled`: this is a history rule.
    public func keepsSessionHistory(for bundleID: String?) -> Bool {
        exclusion(for: bundleID)?.skipSessionHistory != true
    }

    /// The endpoint the analysis pass talks to: the modes' `llm` config,
    /// with any override applied. A new `baseURL` without its own key env
    /// var gets no key, for the same reason as `LLMConfig.effective(for:)`.
    public func effectiveLLM(base: LLMConfig) -> LLMConfig {
        var effective = base
        guard let override = analysisLLM else { return effective }
        if let model = override.model, !model.isEmpty { effective.model = model }
        if let baseURL = override.baseURL, !baseURL.isEmpty {
            effective.baseURL = baseURL
            effective.apiKeyEnvVar = override.apiKeyEnvVar
            effective.allowInsecureHTTP = override.allowInsecureHTTP
        } else if let key = override.apiKeyEnvVar, !key.isEmpty {
            effective.apiKeyEnvVar = key
        }
        return effective
    }

    public func validate() throws {
        if let retentionDays, retentionDays <= 0 {
            throw VoxError.config("insights.retention_days must be greater than 0 or null")
        }
        if let typingWPM, typingWPM < 0 || typingWPM > 300 {
            throw VoxError.config("insights.typing_wpm must be between 0 and 300")
        }
    }
}

/// Analysis-only endpoint override. Every field is optional; an empty one
/// falls through to `config.llm`.
public struct AnalysisLLMOverride: Codable, Sendable, Equatable {
    public var baseURL: String?
    public var model: String?
    public var apiKeyEnvVar: String?
    public var allowInsecureHTTP: Bool?

    public init(baseURL: String? = nil, model: String? = nil, apiKeyEnvVar: String? = nil, allowInsecureHTTP: Bool? = nil) {
        self.baseURL = baseURL
        self.model = model
        self.apiKeyEnvVar = apiKeyEnvVar
        self.allowInsecureHTTP = allowInsecureHTTP
    }

    /// See `RecordingConfig.CodingKeys` for why acronyms are spelled out.
    enum CodingKeys: String, CodingKey {
        case baseURL = "baseUrl"
        case model
        case apiKeyEnvVar
        case allowInsecureHTTP = "allowInsecureHttp"
    }

    public var isEmpty: Bool {
        (baseURL ?? "").isEmpty && (model ?? "").isEmpty && (apiKeyEnvVar ?? "").isEmpty
    }
}

/// Per-app privacy rule. The two switches are independent.
public struct AppExclusion: Codable, Sendable, Equatable, Identifiable {
    public var bundleID: String
    public var name: String?
    /// No stats row and no LLM analysis.
    public var excludeFromInsights: Bool?
    /// The transcript is not appended to `sessions.json`.
    public var skipSessionHistory: Bool?

    public var id: String { bundleID }

    public init(bundleID: String, name: String? = nil, excludeFromInsights: Bool? = true, skipSessionHistory: Bool? = false) {
        self.bundleID = bundleID
        self.name = name
        self.excludeFromInsights = excludeFromInsights
        self.skipSessionHistory = skipSessionHistory
    }

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundleId"
        case name
        case excludeFromInsights
        case skipSessionHistory
    }
}

extension LLMConfig {
    /// True when `baseURL`'s host cannot leave this machine.
    public var isLoopbackEndpoint: Bool {
        LLMConfig.isLoopback(URL(string: baseURL)?.host ?? "")
    }

    public var endpointHost: String {
        URL(string: baseURL)?.host ?? baseURL
    }
}
