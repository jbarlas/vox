import Foundation

/// The single configuration document shared by the CLI and the menu bar app, so
/// a hotkey-triggered dictation and an agent's `vox record` behave identically.
public struct VoxConfig: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var model: String
    public var defaultMode: String
    /// `nil` lets whisper.cpp auto-detect. "en" pins English, which is both
    /// faster and more accurate when the user only ever dictates English.
    public var language: String?
    public var vocabulary: [String]
    public var hotkey: HotkeyConfig
    public var recording: RecordingConfig
    public var output: OutputConfig
    public var feedback: FeedbackConfig
    public var llm: LLMConfig
    public var modes: [ModeDefinition]
    /// `nil` means every Insights default (see `InsightsConfig`). Optional so
    /// configs written before Insights existed still decode.
    public var insights: InsightsConfig?

    /// The resolved Insights settings.
    public var insightsSettings: InsightsConfig { insights ?? .default }
    /// Names of the built-in modes this config has already been given. A
    /// built-in added in a later release is appended once to an existing
    /// config, and stays deleted if the user then removes it. `nil` (a config
    /// from before this was tracked) means `originalBuiltInNames`.
    public var offeredBuiltInModes: [String]?
    /// Per-app modes (`AppModes.swift`). `nil` when there are none.
    public var appModes: [AppModeRule]?
    /// Per-app output settings (`AppProfiles.swift`): paste, copy only or
    /// neither, and restore clipboard. `nil` when there are none. The mode
    /// stays in `appModes` and privacy in `insights.excludedApps`.
    public var appProfiles: [AppOutputRule]?
    /// Whether vocabulary seeded from the user's notes may go to an LLM
    /// endpoint that isn't on this Mac (see `LLMGlossary`). `nil`/false sends
    /// them only to a loopback endpoint; hand-added terms are sent either way.
    ///
    /// Spelled `Llm`, not `LLM`: the snake_case key strategy writes
    /// `send_seeded_vocab_to_remote_llm` either way, but reads it back as
    /// `…Llm`, so an `LLM` spelling never decoded (it always read back off).
    public var sendSeededVocabToRemoteLlm: Bool?

    public var sendsSeededVocabToRemoteLLM: Bool { sendSeededVocabToRemoteLlm ?? false }
    /// The menu bar app's live preview (`LivePreview.swift`). `nil` is off;
    /// the CLI never reads it.
    public var livePreview: LivePreviewConfig?
    /// The evaluation engine's schedule and candidates (`EvaluationConfig`).
    public var evaluation: EvaluationConfig?

    public init(
        schemaVersion: Int = VoxConfig.currentSchemaVersion,
        model: String = ModelCatalog.defaultModelID,
        defaultMode: String = ModeDefinition.raw.name,
        language: String? = "en",
        vocabulary: [String] = [],
        hotkey: HotkeyConfig = .default,
        recording: RecordingConfig = .default,
        output: OutputConfig = .default,
        feedback: FeedbackConfig = .default,
        llm: LLMConfig = .default,
        modes: [ModeDefinition] = ModeDefinition.builtIns,
        insights: InsightsConfig? = nil,
        offeredBuiltInModes: [String]? = ModeDefinition.builtIns.map(\.name).sorted()
    ) {
        self.schemaVersion = schemaVersion
        self.model = model
        self.defaultMode = defaultMode
        self.language = language
        self.vocabulary = vocabulary
        self.hotkey = hotkey
        self.recording = recording
        self.output = output
        self.feedback = feedback
        self.llm = llm
        self.modes = modes
        self.insights = insights
        self.offeredBuiltInModes = offeredBuiltInModes
    }

    /// Every section is optional on read so a config written by an older build
    /// keeps working when a new section is added; only `schemaVersion` guards
    /// compatibility, and it guards it in one direction.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = VoxConfig()
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? defaults.schemaVersion
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? defaults.model
        defaultMode = try container.decodeIfPresent(String.self, forKey: .defaultMode)
            ?? defaults.defaultMode
        language = try container.decodeIfPresent(String.self, forKey: .language)
        vocabulary = try container.decodeIfPresent([String].self, forKey: .vocabulary) ?? []
        // An existing file with no `hotkey` section was written when
        // press-and-hold was the default; keep it rather than switching that
        // user to the newer hold-or-double-tap default.
        hotkey = try container.decodeIfPresent(HotkeyConfig.self, forKey: .hotkey) ?? .legacyDefault
        recording = try container.decodeIfPresent(RecordingConfig.self, forKey: .recording) ?? .default
        output = try container.decodeIfPresent(OutputConfig.self, forKey: .output) ?? .default
        feedback = try container.decodeIfPresent(FeedbackConfig.self, forKey: .feedback) ?? .default
        llm = try container.decodeIfPresent(LLMConfig.self, forKey: .llm) ?? .default
        modes = try container.decodeIfPresent([ModeDefinition].self, forKey: .modes)
            ?? ModeDefinition.builtIns
        insights = try container.decodeIfPresent(InsightsConfig.self, forKey: .insights)
        // Never fails the config: a bad rule is dropped on its own.
        appModes = AppModeRule.decodeLeniently(from: container, forKey: .appModes)
        appProfiles = AppOutputRule.decodeLeniently(from: container, forKey: .appProfiles)
        sendSeededVocabToRemoteLlm = try container.decodeIfPresent(Bool.self, forKey: .sendSeededVocabToRemoteLlm)
        livePreview = try container.decodeIfPresent(LivePreviewConfig.self, forKey: .livePreview)
        evaluation = try? container.decodeIfPresent(EvaluationConfig.self, forKey: .evaluation)
        let offered = try container.decodeIfPresent([String].self, forKey: .offeredBuiltInModes)
            ?? ModeDefinition.originalBuiltInNames
        for builtIn in ModeDefinition.builtIns
        where !offered.contains(builtIn.name) && mode(named: builtIn.name) == nil {
            modes.append(builtIn)
        }
        offeredBuiltInModes = Array(Set(offered).union(ModeDefinition.builtIns.map(\.name))).sorted()
    }

    /// What the app runs on while config.json can't be read: defaults, but
    /// with everything that keeps or analyses dictations off. The user's
    /// own choices (history off, Insights off, excluded apps) are unknown
    /// then, so Vox assumes the most private ones: no session history, no
    /// stats rows, no app names, no LLM analysis. Never saved.
    public static var unreadableFallback: VoxConfig {
        var config = VoxConfig()
        config.output.keepSessionHistory = false
        config.insights = InsightsConfig(enabled: false, recordApp: false, llmAnalysis: false, llmSchedule: .manual)
        return config
    }

    /// Every top-level key this build reads and writes, as spelled in
    /// config.json: each stored property, through VoxJSON's own key strategy
    /// (so it can't drift from what the encoder writes).
    public static let knownJSONKeys: Set<String> = {
        let names = Mirror(reflecting: VoxConfig()).children.compactMap(\.label)
        guard let data = try? VoxJSON.encoder().encode(KeyProbe(names: names)),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        return Set(object.keys)
    }()

    private struct KeyProbe: Encodable {
        struct Key: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        let names: [String]
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            for name in names { try container.encode(0, forKey: Key(stringValue: name)) }
        }
    }

    public func mode(named name: String) -> ModeDefinition? {
        modes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    public var resolvedModel: WhisperModel? {
        ModelCatalog.model(id: model)
    }

    /// Adds `mode`, or replaces the one currently named `existingName` — which
    /// is how a rename is expressed, since a mode is identified by its name.
    ///
    /// Shared by `vox modes add` and the app's Modes settings so both reject
    /// the same edits, rather than the UI discovering them from a failed save.
    public mutating func setMode(_ mode: ModeDefinition, replacing existingName: String? = nil) throws {
        try mode.validate()
        try validateEndpoint(of: mode)
        let previousName = existingName ?? mode.name
        let isRename = previousName.caseInsensitiveCompare(mode.name) != .orderedSame
        if isRename, self.mode(named: mode.name) != nil {
            throw VoxError.config("A mode named '\(mode.name)' already exists")
        }
        if let index = index(ofModeNamed: previousName) {
            modes[index] = mode
        } else {
            modes.append(mode)
        }
        // `defaultMode` refers to a mode by name, so a rename that didn't
        // follow it here would leave a config that no longer validates.
        if defaultMode.caseInsensitiveCompare(previousName) == .orderedSame {
            defaultMode = mode.name
        }
        if isRename { renameAppModes(from: previousName, to: mode.name) }
    }

    public mutating func removeMode(named name: String) throws {
        guard let index = index(ofModeNamed: name) else {
            throw VoxError.config("Unknown mode '\(name)'")
        }
        guard defaultMode.caseInsensitiveCompare(name) != .orderedSame else {
            throw VoxError.config(
                "Cannot remove '\(name)' while it is the default mode",
                detail: "Make another mode the default first."
            )
        }
        modes.remove(at: index)
        dropAppModes(using: name)
    }

    /// `base`, or `base 2`, `base 3`… — whichever is free.
    public func unusedModeName(basedOn base: String) -> String {
        guard mode(named: base) != nil else { return base }
        var suffix = 2
        while mode(named: "\(base) \(suffix)") != nil {
            suffix += 1
        }
        return "\(base) \(suffix)"
    }

    private func index(ofModeNamed name: String) -> Int? {
        modes.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// A mode's endpoint override is held to the same cleartext rule as the
    /// global one — a per-mode field must not become a way around it.
    private func validateEndpoint(of mode: ModeDefinition) throws {
        guard mode.baseURL != nil else { return }
        try llm.effective(for: mode).validateEndpointSecurity(label: "Mode '\(mode.name)' base_url")
    }

    /// Rejects documents that would fail confusingly deeper in the pipeline.
    public func validate() throws {
        guard schemaVersion <= VoxConfig.currentSchemaVersion else {
            throw VoxError.config(
                "Config schema version \(schemaVersion) is newer than this build supports (\(VoxConfig.currentSchemaVersion))",
                detail: "Upgrade Vox or delete the config file to regenerate it."
            )
        }
        guard ModelCatalog.model(id: model) != nil else {
            throw VoxError.config(
                "Unknown model '\(model)'",
                detail: "Known models: \(ModelCatalog.all.map(\.id).joined(separator: ", "))"
            )
        }
        guard mode(named: defaultMode) != nil else {
            throw VoxError.config(
                "Default mode '\(defaultMode)' is not defined",
                detail: "Defined modes: \(modes.map(\.name).joined(separator: ", "))"
            )
        }
        var seen = Set<String>()
        for mode in modes {
            let key = mode.name.lowercased()
            guard seen.insert(key).inserted else {
                throw VoxError.config("Duplicate mode name '\(mode.name)'")
            }
            try mode.validate()
            try validateEndpoint(of: mode)
        }
        try recording.validate()
        try feedback.validate()
        try livePreview?.validate()
        try hotkey.validate()
        try output.validate()
        try insights?.validate()
        // Same cleartext rule as modes: the override must not be a way around it.
        if let baseURL = insights?.analysisLLM?.baseURL, !baseURL.isEmpty {
            try insightsSettings.effectiveLLM(base: llm)
                .validateEndpointSecurity(label: "insights.analysis_llm.base_url")
        }
    }
}

/// Audible and on-screen confirmation that Vox is listening. Purely a menu bar
/// app concern: the CLI writes to stderr instead and stays quiet.
public struct FeedbackConfig: Codable, Sendable, Equatable {
    /// Names of the sounds shipped in `/System/Library/Sounds`, which
    /// `NSSound(named:)` resolves without bundling any audio.
    public static let systemSoundNames = [
        "Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero",
        "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink",
    ]

    public var soundsEnabled: Bool
    /// `nil` plays nothing for that event. Any name under `/System/Library/Sounds`
    /// or `~/Library/Sounds` works, not only `systemSoundNames`.
    public var startSound: String?
    /// Plays the instant recording ends, before transcription or a mode
    /// starts — confirms the mic closed, not that output is ready.
    public var stopSound: String?
    /// Plays once the transcript (and mode, if any) has actually finished and
    /// been delivered. Distinct from `stopSound`: an LLM mode can easily run
    /// several seconds after recording stops, and without this there was no
    /// audible cue at all for when a dictation was actually done.
    public var doneSound: String?
    public var errorSound: String?
    /// The floating waveform strip at the top of the screen while recording.
    public var showOverlay: Bool
    /// The persistent Vox pill (always on screen, draggable). While it is on
    /// it is the HUD. `nil` is off.
    public var showPill: Bool?

    public var showsPill: Bool { showPill ?? false }
    /// Whether the text bubbles (live preview, and what was just pasted)
    /// appear in screen shares, screenshots and recordings. `nil`/false keeps
    /// them out (`NSWindow.sharingType = .none`): dictated text is private
    /// by default. The pill itself always shows.
    public var showTextInScreenCapture: Bool?

    public var showsTextInScreenCapture: Bool { showTextInScreenCapture ?? false }

    public init(
        soundsEnabled: Bool = true,
        startSound: String? = "Morse",
        stopSound: String? = "Pop",
        doneSound: String? = "Glass",
        errorSound: String? = "Basso",
        showOverlay: Bool = true
    ) {
        self.soundsEnabled = soundsEnabled
        self.startSound = startSound
        self.stopSound = stopSound
        self.doneSound = doneSound
        self.errorSound = errorSound
        self.showOverlay = showOverlay
    }

    public static let `default` = FeedbackConfig()

    public func validate() throws {
        for name in [startSound, stopSound, doneSound, errorSound].compactMap({ $0 }) where name.isEmpty {
            throw VoxError.config(
                "feedback sound names must be non-empty",
                detail: "Use null to disable a sound."
            )
        }
    }
}

public struct HotkeyConfig: Codable, Sendable, Equatable {
    public enum Activation: String, Codable, Sendable, CaseIterable {
        /// Records while the chord is held, transcribes on release.
        case pressAndHold
        /// First press starts, second press stops.
        case toggle
        /// Hold to talk, or double-tap to record hands-free until the next
        /// press (see `HotkeyActivationMachine`).
        case holdOrDoubleTap

        /// An activation this build doesn't know (written by a newer Vox)
        /// decodes as `.pressAndHold` instead of failing the whole config.
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Activation(rawValue: raw) ?? .pressAndHold
        }
    }

    /// Carbon/`CGKeyCode` virtual key code. 49 is Space.
    public var keyCode: UInt16
    /// The modifiers a Carbon hotkey registration can express. Anything else
    /// would have to be silently dropped, turning ⌥Space into bare Space.
    public static let supportedModifiers: Set<String> = [
        "command", "option", "control", "shift",
    ]

    /// Any of `supportedModifiers`.
    public var modifiers: [String]
    public var activation: Activation
    public var enabled: Bool

    public init(keyCode: UInt16, modifiers: [String], activation: Activation, enabled: Bool = true) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.activation = activation
        self.enabled = enabled
    }

    /// Control+Option+Space, hold or double-tap: not claimed by macOS or
    /// common editors, and holding matches how dictation is actually used
    /// mid-thought. Only new configs get this default — `activation` is
    /// always written to `config.json`, and a file with no `hotkey` section
    /// at all decodes as `legacyDefault`, so an existing file never switches.
    public static let `default` = HotkeyConfig(
        keyCode: 49,
        modifiers: ["control", "option"],
        activation: .holdOrDoubleTap
    )

    /// The default before `holdOrDoubleTap` existed.
    public static let legacyDefault = HotkeyConfig(
        keyCode: 49,
        modifiers: ["control", "option"],
        activation: .pressAndHold
    )

    public func validate() throws {
        for modifier in modifiers where !Self.supportedModifiers.contains(modifier.lowercased()) {
            throw VoxError.config(
                "Unsupported hotkey modifier '\(modifier)'",
                detail: "Supported: \(Self.supportedModifiers.sorted().joined(separator: ", "))"
            )
        }
        // A bare key (no modifier) would register globally and swallow ordinary
        // typing, so reject it when the hotkey is enabled.
        guard !enabled || !modifiers.isEmpty else {
            throw VoxError.config(
                "An enabled hotkey needs at least one modifier",
                detail: "Supported: \(Self.supportedModifiers.sorted().joined(separator: ", "))"
            )
        }
    }
}

public struct RecordingConfig: Codable, Sendable, Equatable {
    /// Hard ceiling on a single recording; also the CLI's default `--timeout`.
    public var maxDurationSeconds: Double
    /// Stop after this much trailing silence. `nil` disables silence detection.
    public var silenceTimeoutSeconds: Double?
    /// RMS level (dBFS) below which audio counts as silence.
    public var silenceThresholdDB: Double
    /// `nil` uses the system default input device.
    public var inputDeviceUID: String?
    /// With no `inputDeviceUID`, record from the built-in mic rather than a
    /// Bluetooth default input that is also the output, so playback does not
    /// drop out (see `InputDeviceSelection`). `nil` means on.
    public var preferBuiltInMic: Bool?
    /// A microphone recording shorter than this is discarded without being
    /// transcribed (a misclick): nothing is pasted and the HUD says "Too
    /// short". `nil` means `DictationGate.defaultMinimumDurationSeconds`;
    /// 0 turns it off.
    public var minDurationSeconds: Double?

    public var preferBuiltInMicOverBluetooth: Bool { preferBuiltInMic ?? true }
    public var minimumDurationSeconds: Double { minDurationSeconds ?? DictationGate.defaultMinimumDurationSeconds }

    public init(
        maxDurationSeconds: Double = 120,
        silenceTimeoutSeconds: Double? = 2.0,
        silenceThresholdDB: Double = -45,
        inputDeviceUID: String? = nil,
        preferBuiltInMic: Bool? = nil
    ) {
        self.maxDurationSeconds = maxDurationSeconds
        self.silenceTimeoutSeconds = silenceTimeoutSeconds
        self.silenceThresholdDB = silenceThresholdDB
        self.inputDeviceUID = inputDeviceUID
        self.preferBuiltInMic = preferBuiltInMic
    }

    public static let `default` = RecordingConfig()

    /// Acronyms need spelled-out keys: snake_case conversion is not symmetric
    /// for them. `silenceThresholdDB` encodes as `silence_threshold_db` but
    /// decodes back as `silenceThresholdDb`, so the key is written in the form
    /// the decoder produces and the encoder converts it the same way.
    enum CodingKeys: String, CodingKey {
        case maxDurationSeconds
        case silenceTimeoutSeconds
        case silenceThresholdDB = "silenceThresholdDb"
        case inputDeviceUID = "inputDeviceUid"
        case preferBuiltInMic
        case minDurationSeconds
    }

    public func validate() throws {
        guard maxDurationSeconds > 0 else {
            throw VoxError.config("recording.max_duration_seconds must be greater than 0")
        }
        if let silenceTimeoutSeconds, silenceTimeoutSeconds <= 0 {
            throw VoxError.config("recording.silence_timeout_seconds must be greater than 0 or null")
        }
        guard silenceThresholdDB < 0 else {
            throw VoxError.config("recording.silence_threshold_db must be negative (dBFS)")
        }
        if let minDurationSeconds, minDurationSeconds < 0 || minDurationSeconds >= maxDurationSeconds {
            throw VoxError.config("recording.min_duration_seconds must be 0 or more and less than recording.max_duration_seconds")
        }
    }
}

public struct OutputConfig: Codable, Sendable, Equatable {
    public enum Destination: String, Codable, Sendable, CaseIterable {
        case clipboard
        case autoPaste
        case stdout
        case json
        case none
    }

    public var destination: Destination
    /// Keep a local session log of transcripts, clearable from the menu bar.
    public var keepSessionHistory: Bool
    /// Oldest entries are dropped past this count. `nil` keeps every entry
    /// forever (useful for building a correction/training dataset later).
    public var sessionHistoryLimit: Int?
    /// With `autoPaste`, put back whatever was on the clipboard before the
    /// transcript was pasted. `nil` means on.
    public var restoreClipboardAfterPaste: Bool?
    /// Keep each dictation's audio next to its session history entry, for
    /// replaying and re-transcribing it. `nil` (never set, or dropped by an
    /// older Vox rewriting the file) records nothing and deletes nothing;
    /// only an explicit `.off` deletes what is kept.
    public var keepRecordings: RecordingRetention?

    public var restoresClipboardAfterPaste: Bool { restoreClipboardAfterPaste ?? true }
    public var recordingRetention: RecordingRetention { keepRecordings ?? .off }

    public init(
        destination: Destination = .clipboard,
        keepSessionHistory: Bool = true,
        sessionHistoryLimit: Int? = 50,
        restoreClipboardAfterPaste: Bool? = nil,
        keepRecordings: RecordingRetention? = nil
    ) {
        self.destination = destination
        self.keepSessionHistory = keepSessionHistory
        self.sessionHistoryLimit = sessionHistoryLimit
        self.restoreClipboardAfterPaste = restoreClipboardAfterPaste
        self.keepRecordings = keepRecordings
    }

    public static let `default` = OutputConfig()

    public func validate() throws {
        if let sessionHistoryLimit, sessionHistoryLimit <= 0 {
            throw VoxError.config("output.session_history_limit must be greater than 0 or null")
        }
    }
}

/// `ModeRunner` only ever speaks the OpenAI-compatible protocol; pointing a
/// mode at Ollama versus a remote provider is a LiteLLM routing change.
public struct LLMConfig: Codable, Sendable, Equatable {
    public var baseURL: String
    public var model: String
    /// Environment variable holding the LiteLLM key. Never the key itself: the
    /// config file is plain text and shared with the app.
    public var apiKeyEnvVar: String?
    public var temperature: Double
    public var timeoutSeconds: Double
    /// `nil` (the default) omits `max_tokens` from the request entirely, so
    /// the provider's own default/context-window ceiling applies instead of
    /// an arbitrary cap here. A reasoning model can burn through a small cap
    /// on chain-of-thought alone and never reach its actual answer.
    public var maxOutputTokens: Int?
    /// Opt out of the loopback-only rule for `http://` endpoints, for a
    /// plain-HTTP LiteLLM on a network the user considers trusted. Optional so
    /// configs written before it existed still decode; `nil` means "off".
    public var allowInsecureHTTP: Bool?
    /// Ollama `keep_alive` for the warm-up request (e.g. "30m", "-1" for
    /// forever): how long the model stays loaded after it. `nil` sends
    /// nothing, leaving Ollama's own default (5 minutes).
    public var keepAlive: String?
    /// Preload the mode's model when the hotkey goes down, so a model that
    /// was unloaded loads while the user is still speaking rather than after
    /// they stop. Only ever sent to a loopback endpoint. `nil` means on.
    public var warmOnHotkey: Bool?
    /// Caps `max_tokens` at roughly this multiple of the transcript's own
    /// token count (plus a small margin), so a model that starts rambling
    /// can't hold up the paste. Ignored when `maxOutputTokens` is set.
    /// `nil` (the default) sends no cap — see `maxOutputTokens` for why.
    public var outputTokenFactor: Double?
    /// Ask a reasoning-capable model to answer without thinking first
    /// (`reasoning_effort: "none"`), which cleanup doesn't need and which can
    /// cost several seconds. `nil` means off.
    public var disableThinking: Bool?
    /// An LLM mode sends a transcript with fewer words than this to no LLM:
    /// the local cleanup is delivered instead (one word needs no rewrite,
    /// and a slow model turns a stray "Okay." into seconds of waiting).
    /// `nil` means `DictationGate.defaultMinimumLLMWords`; 0 or 1 sends any
    /// transcript with a word in it.
    public var minTranscriptWords: Int?

    public var minimumTranscriptWords: Int { minTranscriptWords ?? DictationGate.defaultMinimumLLMWords }
    /// Loopback endpoints (base URLs or `host:port`) the user says run models
    /// only on this Mac and never forward, beyond the ones Vox recognizes
    /// (Ollama, LM Studio). See `EndpointLocality`. `nil` means none.
    public var onDeviceEndpoints: [String]?

    public init(
        baseURL: String = "http://127.0.0.1:4000/v1",
        model: String = "ollama/llama3.1",
        apiKeyEnvVar: String? = "LITELLM_API_KEY",
        temperature: Double = 0.2,
        timeoutSeconds: Double = 60,
        maxOutputTokens: Int? = nil,
        allowInsecureHTTP: Bool? = nil,
        keepAlive: String? = nil,
        warmOnHotkey: Bool? = nil,
        outputTokenFactor: Double? = nil,
        disableThinking: Bool? = nil,
        onDeviceEndpoints: [String]? = nil
    ) {
        self.baseURL = baseURL
        self.model = model
        self.apiKeyEnvVar = apiKeyEnvVar
        self.temperature = temperature
        self.timeoutSeconds = timeoutSeconds
        self.maxOutputTokens = maxOutputTokens
        self.allowInsecureHTTP = allowInsecureHTTP
        self.keepAlive = keepAlive
        self.warmOnHotkey = warmOnHotkey
        self.outputTokenFactor = outputTokenFactor
        self.disableThinking = disableThinking
        self.onDeviceEndpoints = onDeviceEndpoints
    }

    public static let `default` = LLMConfig()

    /// The `max_tokens` to send for a transcript of `inputWords` words.
    public func outputTokenLimit(forInputWords inputWords: Int) -> Int? {
        if let maxOutputTokens { return maxOutputTokens }
        guard let outputTokenFactor, outputTokenFactor > 0 else { return nil }
        // ~1.4 tokens per English word, plus room for list markup.
        return Int((Double(inputWords) * 1.4 * outputTokenFactor).rounded(.up)) + 48
    }

    /// Synthesized, except `on_device_endpoints`: a hand-edited list with a
    /// non-string entry keeps its string entries instead of failing the whole
    /// file (`ConfigStore.save` writes the skipped entries back).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        model = try c.decode(String.self, forKey: .model)
        apiKeyEnvVar = try c.decodeIfPresent(String.self, forKey: .apiKeyEnvVar)
        temperature = try c.decode(Double.self, forKey: .temperature)
        timeoutSeconds = try c.decode(Double.self, forKey: .timeoutSeconds)
        maxOutputTokens = try c.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
        allowInsecureHTTP = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureHTTP)
        keepAlive = try c.decodeIfPresent(String.self, forKey: .keepAlive)
        warmOnHotkey = try c.decodeIfPresent(Bool.self, forKey: .warmOnHotkey)
        outputTokenFactor = try c.decodeIfPresent(Double.self, forKey: .outputTokenFactor)
        disableThinking = try c.decodeIfPresent(Bool.self, forKey: .disableThinking)
        minTranscriptWords = try c.decodeIfPresent(Int.self, forKey: .minTranscriptWords)
        onDeviceEndpoints = Self.decodeEndpointsLeniently(from: c)
    }

    private struct LenientString: Decodable {
        let value: String?
        init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(String.self) }
    }

    private static func decodeEndpointsLeniently(from c: KeyedDecodingContainer<CodingKeys>) -> [String]? {
        guard c.contains(.onDeviceEndpoints), (try? c.decodeNil(forKey: .onDeviceEndpoints)) == false else { return nil }
        if let list = try? c.decode([LenientString].self, forKey: .onDeviceEndpoints) {
            return list.compactMap(\.value)
        }
        // One string instead of a list: still the user's meaning.
        return (try? c.decode(String.self, forKey: .onDeviceEndpoints)).map { [$0] }
    }

    /// See `RecordingConfig.CodingKeys` for why the acronym is spelled out.
    enum CodingKeys: String, CodingKey {
        case baseURL = "baseUrl"
        case model
        case apiKeyEnvVar
        case temperature
        case timeoutSeconds
        case maxOutputTokens
        case allowInsecureHTTP = "allowInsecureHttp"
        case keepAlive
        case warmOnHotkey
        case outputTokenFactor
        case disableThinking
        case minTranscriptWords
        case onDeviceEndpoints
    }

    /// The endpoint settings a single mode actually runs with, after its own
    /// overrides.
    ///
    /// A mode that repoints `baseURL` and names no key of its own gets no key:
    /// the global `apiKeyEnvVar` was chosen for the global endpoint, and
    /// forwarding it would hand, say, a LiteLLM key to `api.openai.com`
    /// because one mode was switched over.
    public func effective(for mode: ModeDefinition) -> LLMConfig {
        var effective = self
        if let model = mode.model { effective.model = model }
        if let temperature = mode.temperature { effective.temperature = temperature }
        if let baseURL = mode.baseURL {
            effective.baseURL = baseURL
            effective.apiKeyEnvVar = mode.apiKeyEnvVar
            // Also per-endpoint: an opt-in for a trusted-LAN proxy says nothing
            // about a host this mode was separately pointed at.
            effective.allowInsecureHTTP = nil
        } else if let apiKeyEnvVar = mode.apiKeyEnvVar {
            effective.apiKeyEnvVar = apiKeyEnvVar
        }
        return effective
    }

    /// The catalog entry this endpoint corresponds to, if any.
    public var provider: LLMProvider? {
        LLMProviderCatalog.provider(forBaseURL: baseURL)
    }

    /// Points the endpoint (and the key variable that goes with it) at
    /// `provider`, leaving the model alone — provider catalogs share no model
    /// ids, so the caller has to choose one.
    public mutating func apply(_ provider: LLMProvider) {
        baseURL = provider.baseURL
        apiKeyEnvVar = provider.apiKeyEnvVar
        allowInsecureHTTP = nil
    }

    public var chatCompletionsURL: URL? {
        URL(string: baseURL.hasSuffix("/") ? baseURL + "chat/completions" : baseURL + "/chat/completions")
    }

    /// Rejects an endpoint that would put the transcript — and the
    /// `Authorization: Bearer` header, when `apiKeyEnvVar` is set — on the wire
    /// in cleartext. `http://` is only safe when it never leaves the machine,
    /// so it is allowed for loopback hosts and otherwise requires `https://`
    /// (or an explicit `allowInsecureHTTP` opt-in for a trusted LAN).
    /// `label` names the field in the error, so a per-mode override reports the
    /// mode rather than the global key the user did not touch.
    public func validateEndpointSecurity(label: String = "llm.base_url") throws {
        guard let url = URL(string: baseURL), let scheme = url.scheme?.lowercased() else {
            throw VoxError.config("\(label) is not a valid URL", detail: baseURL)
        }
        guard scheme == "http" || scheme == "https" else {
            throw VoxError.config(
                "\(label) must be an http:// or https:// URL",
                detail: baseURL
            )
        }
        guard scheme == "http", allowInsecureHTTP != true else { return }
        guard !Self.isLoopback(url.host ?? "") else { return }
        let exposed = apiKeyEnvVar.map { "dictated transcripts and the \($0) key" } ?? "dictated transcripts"
        throw VoxError.config(
            "\(label) may only use http:// for a loopback host",
            detail: "\(baseURL) would send \(exposed) over the network in cleartext. "
                + "Use https://, or run `vox config set llm.allow_insecure_http true` "
                + "to accept that on a trusted network."
        )
    }

    /// Hosts that cannot leave the machine: `localhost` (and `*.localhost`,
    /// which RFC 6761 reserves for it), the whole `127.0.0.0/8` block, and IPv6
    /// `::1`.
    public static func isLoopback(_ host: String) -> Bool {
        let host = host.lowercased()
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        if host == "::1" || host == "[::1]" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }) else { return false }
        return octets[0] == "127"
    }
}
