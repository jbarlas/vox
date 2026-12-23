import Foundation

/// Backs `vox config get/set/list` with a flat, dotted key namespace matching
/// the JSON field names, so the CLI never has to hand-roll parsing per field
/// and the app and CLI agree on what a key means.
public enum ConfigKeys {
    public static let all: [String] = [
        "model",
        "default_mode",
        "language",
        "vocab",
        "vocab.send_seeded_to_remote_llm",
        "hotkey.enabled",
        "hotkey.key_code",
        "hotkey.modifiers",
        "hotkey.activation",
        "recording.max_duration_seconds",
        "recording.silence_timeout_seconds",
        "recording.silence_threshold_db",
        "recording.input_device_uid",
        "recording.prefer_built_in_mic",
        "recording.min_duration_seconds",
        "output.destination",
        "output.keep_session_history",
        "output.session_history_limit",
        "output.restore_clipboard_after_paste",
        "output.keep_recordings",
        "feedback.sounds_enabled",
        "feedback.start_sound",
        "feedback.stop_sound",
        "feedback.done_sound",
        "feedback.error_sound",
        "feedback.show_overlay",
        "feedback.show_pill",
        "live_preview.enabled",
        "live_preview.model",
        "live_preview.interval_seconds",
        "feedback.show_text_in_screen_capture",
        "llm.provider",
        "llm.base_url",
        "llm.model",
        "llm.api_key_env_var",
        "llm.temperature",
        "llm.timeout_seconds",
        "llm.max_output_tokens",
        "llm.allow_insecure_http",
        "insights.enabled",
        "insights.record_app",
        "insights.llm_analysis",
        "insights.llm_schedule",
        "insights.analysis_model_source",
        "insights.retention_days",
        "insights.typing_wpm",
        "insights.categories",
        "insights.analysis_base_url",
        "insights.analysis_model",
        "insights.analysis_api_key_env_var",
        "llm.keep_alive",
        "llm.warm_on_hotkey",
        "llm.output_token_factor",
        "llm.disable_thinking",
        "llm.min_transcript_words",
        "llm.on_device_endpoints",
        "evaluation.schedule",
    ]

    public static func get(_ key: String, from config: VoxConfig) throws -> String {
        switch key {
        case "model": return config.model
        case "default_mode": return config.defaultMode
        case "language": return config.language ?? "auto"
        case "vocab": return config.vocabulary.joined(separator: ", ")
        case "vocab.send_seeded_to_remote_llm": return String(config.sendsSeededVocabToRemoteLLM)
        case "hotkey.enabled": return String(config.hotkey.enabled)
        case "hotkey.key_code": return String(config.hotkey.keyCode)
        case "hotkey.modifiers": return config.hotkey.modifiers.joined(separator: "+")
        case "hotkey.activation": return config.hotkey.activation.rawValue
        case "recording.max_duration_seconds": return String(config.recording.maxDurationSeconds)
        case "recording.silence_timeout_seconds":
            return config.recording.silenceTimeoutSeconds.map { String($0) } ?? "off"
        case "recording.silence_threshold_db": return String(config.recording.silenceThresholdDB)
        case "recording.input_device_uid": return config.recording.inputDeviceUID ?? "default"
        case "recording.prefer_built_in_mic": return String(config.recording.preferBuiltInMicOverBluetooth)
        case "recording.min_duration_seconds": return String(config.recording.minimumDurationSeconds)
        case "output.destination": return config.output.destination.rawValue
        case "output.keep_session_history": return String(config.output.keepSessionHistory)
        case "output.session_history_limit":
            return config.output.sessionHistoryLimit.map { String($0) } ?? "off"
        case "output.restore_clipboard_after_paste": return String(config.output.restoresClipboardAfterPaste)
        // A missing key isn't "off" (that deletes): say what it is.
        case "output.keep_recordings": return config.output.keepRecordings?.rawValue ?? RecordingRetention.unsetArgument
        case "feedback.sounds_enabled": return String(config.feedback.soundsEnabled)
        case "feedback.start_sound": return config.feedback.startSound ?? "off"
        case "feedback.stop_sound": return config.feedback.stopSound ?? "off"
        case "feedback.done_sound": return config.feedback.doneSound ?? "off"
        case "feedback.error_sound": return config.feedback.errorSound ?? "off"
        case "feedback.show_overlay": return String(config.feedback.showOverlay)
        case "feedback.show_pill": return String(config.feedback.showsPill)
        case "live_preview.enabled": return String(config.livePreviewSettings.isEnabled)
        case "live_preview.model": return config.livePreview?.model ?? "default"
        case "live_preview.interval_seconds": return String(config.livePreviewSettings.interval)
        case "feedback.show_text_in_screen_capture": return String(config.feedback.showsTextInScreenCapture)
        case "llm.provider": return config.llm.provider?.id ?? "custom"
        case "llm.base_url": return config.llm.baseURL
        case "llm.model": return config.llm.model
        case "llm.api_key_env_var": return config.llm.apiKeyEnvVar ?? "none"
        case "llm.temperature": return String(config.llm.temperature)
        case "llm.timeout_seconds": return String(config.llm.timeoutSeconds)
        case "llm.max_output_tokens": return config.llm.maxOutputTokens.map { String($0) } ?? "unset"
        case "llm.allow_insecure_http": return String(config.llm.allowInsecureHTTP ?? false)
        case "insights.enabled": return String(config.insightsSettings.isEnabled)
        case "insights.record_app": return String(config.insightsSettings.recordsApp)
        case "insights.llm_analysis": return String(config.insightsSettings.analysisEnabled)
        case "insights.llm_schedule": return config.insightsSettings.schedule.rawValue
        case "insights.analysis_model_source": return config.insightsSettings.modelSource.rawValue
        case "insights.retention_days": return config.insights?.retentionDays.map { String($0) } ?? "off"
        case "insights.typing_wpm": return config.insights?.typingWPM.map { String($0) } ?? "default"
        case "insights.categories": return config.insightsSettings.categoryList.joined(separator: ", ")
        case "insights.analysis_base_url": return nonEmpty(config.insights?.analysisLLM?.baseURL) ?? "default"
        case "insights.analysis_model": return nonEmpty(config.insights?.analysisLLM?.model) ?? "default"
        case "insights.analysis_api_key_env_var":
            return nonEmpty(config.insights?.analysisLLM?.apiKeyEnvVar) ?? "default"
        case "llm.keep_alive": return config.llm.keepAlive ?? "default"
        case "llm.warm_on_hotkey": return String(config.llm.warmOnHotkey ?? true)
        case "llm.output_token_factor": return config.llm.outputTokenFactor.map { String($0) } ?? "off"
        case "llm.disable_thinking": return String(config.llm.disableThinking ?? false)
        case "llm.min_transcript_words": return String(config.llm.minimumTranscriptWords)
        case "llm.on_device_endpoints":
            let list = config.llm.onDeviceEndpoints ?? []
            return list.isEmpty ? "none" : list.joined(separator: ", ")
        case "evaluation.schedule": return config.evaluation?.effectiveSchedule.rawValue ?? EvaluationConfig().effectiveSchedule.rawValue
        default: throw unknownKey(key)
        }
    }

    /// `auto`, `off`, `none`, `default`, and `unset` clear an optional field —
    /// the same words `get` prints for an absent value, so the output of `get`
    /// can always be fed back into `set`.
    public static func set(_ key: String, to value: String, in config: inout VoxConfig) throws {
        switch key {
        case "model":
            config.model = value
        case "default_mode":
            config.defaultMode = value
        case "language":
            config.language = isUnset(value) ? nil : value
        case "vocab":
            config.vocabulary = VocabInjector.normalize(
                value.split(whereSeparator: { $0 == "," || $0 == "\n" }).map(String.init)
            )
        case "hotkey.enabled":
            config.hotkey.enabled = try bool(value, key)
        case "hotkey.key_code":
            config.hotkey.keyCode = UInt16(try integer(value, key, in: 0...127))
        case "hotkey.modifiers":
            config.hotkey.modifiers = try modifiers(value)
        case "hotkey.activation":
            guard let activation = HotkeyConfig.Activation(rawValue: value) else {
                throw VoxError.config(
                    "Invalid hotkey.activation '\(value)'",
                    detail: "Expected one of: \(HotkeyConfig.Activation.allCases.map(\.rawValue).joined(separator: ", "))"
                )
            }
            config.hotkey.activation = activation
        case "recording.max_duration_seconds":
            config.recording.maxDurationSeconds = try number(value, key)
        case "recording.silence_timeout_seconds":
            config.recording.silenceTimeoutSeconds = isUnset(value) ? nil : try number(value, key)
        case "recording.silence_threshold_db":
            config.recording.silenceThresholdDB = try number(value, key)
        case "recording.input_device_uid":
            config.recording.inputDeviceUID = isUnset(value) ? nil : value
        case "recording.prefer_built_in_mic":
            config.recording.preferBuiltInMic = try bool(value, key)
        case "recording.min_duration_seconds":
            if isUnset(value) {
                config.recording.minDurationSeconds = nil
            } else {
                let seconds = try number(value, key)
                guard seconds >= 0, seconds <= 5 else {
                    throw VoxError.config("\(key) must be between 0 (off) and 5 seconds")
                }
                config.recording.minDurationSeconds = seconds
            }
        case "output.destination":
            guard let destination = OutputConfig.Destination(rawValue: value) else {
                throw VoxError.config(
                    "Invalid output.destination '\(value)'",
                    detail: "Expected one of: \(OutputConfig.Destination.allCases.map(\.rawValue).joined(separator: ", "))"
                )
            }
            config.output.destination = destination
        case "vocab.send_seeded_to_remote_llm":
            config.sendSeededVocabToRemoteLlm = try bool(value, key) ? true : nil
        case "output.keep_session_history":
            config.output.keepSessionHistory = try bool(value, key)
        case "output.session_history_limit":
            config.output.sessionHistoryLimit = isUnset(value) ? nil : try integer(value, key, in: 1...10_000)
        case "output.restore_clipboard_after_paste":
            config.output.restoreClipboardAfterPaste = try bool(value, key)
        case "output.keep_recordings":
            // `unset` (what `get` prints for a missing key) removes the key:
            // keep what is recorded, record nothing, delete nothing.
            if value.lowercased() == RecordingRetention.unsetArgument {
                config.output.keepRecordings = nil
            } else if let retention = RecordingRetention(argument: value) {
                // "off" is written out: a missing key means "not set", which
                // never deletes anything (an older Vox drops keys it doesn't know).
                config.output.keepRecordings = retention
            } else {
                throw VoxError.config(
                    "Invalid output.keep_recordings '\(value)'",
                    detail: "Expected one of: \(RecordingRetention.allCases.map(\.rawValue).joined(separator: ", ")), or unset"
                )
            }
        case "feedback.sounds_enabled":
            config.feedback.soundsEnabled = try bool(value, key)
        case "feedback.start_sound":
            config.feedback.startSound = try soundName(value, key)
        case "feedback.stop_sound":
            config.feedback.stopSound = try soundName(value, key)
        case "feedback.done_sound":
            config.feedback.doneSound = try soundName(value, key)
        case "feedback.error_sound":
            config.feedback.errorSound = try soundName(value, key)
        case "feedback.show_overlay":
            config.feedback.showOverlay = try bool(value, key)
        case "feedback.show_pill":
            config.feedback.showPill = try bool(value, key)
        case "live_preview.enabled":
            var preview = config.livePreviewSettings
            preview.enabled = try bool(value, key)
            config.livePreview = preview
        case "live_preview.model":
            let model: String? = isUnset(value) ? nil : value
            if let model, ModelCatalog.model(id: model) == nil {
                throw VoxError.config("Unknown model '\(model)'", detail: "Known models: \(ModelCatalog.all.map(\.id).joined(separator: ", "))")
            }
            var preview = config.livePreviewSettings
            preview.model = model
            config.livePreview = preview
        case "live_preview.interval_seconds":
            guard let seconds = Double(value), (0.25...5).contains(seconds) else {
                throw VoxError.config("live_preview.interval_seconds must be a number between 0.25 and 5")
            }
            var preview = config.livePreviewSettings
            preview.intervalSeconds = seconds
            config.livePreview = preview
        case "feedback.show_text_in_screen_capture":
            config.feedback.showTextInScreenCapture = try bool(value, key)
        // Sets the endpoint and the key variable that goes with it in one
        // step; the model is left alone, since no two providers share ids.
        case "llm.provider":
            guard let provider = LLMProviderCatalog.provider(id: value) else {
                throw VoxError.config(
                    "Unknown llm.provider '\(value)'",
                    detail: "Known providers: "
                        + LLMProviderCatalog.all.map(\.id).joined(separator: ", ")
                        + ". Anything else works by setting llm.base_url and "
                        + "llm.api_key_env_var directly."
                )
            }
            config.llm.apply(provider)
        case "llm.base_url":
            var candidate = config.llm
            candidate.baseURL = value
            try candidate.validateEndpointSecurity()
            config.llm.baseURL = value
        case "llm.model":
            config.llm.model = value
        case "llm.api_key_env_var":
            config.llm.apiKeyEnvVar = isUnset(value) ? nil : value
        case "llm.temperature":
            config.llm.temperature = try number(value, key)
        case "llm.timeout_seconds":
            config.llm.timeoutSeconds = try number(value, key)
        case "llm.max_output_tokens":
            config.llm.maxOutputTokens = isUnset(value) ? nil : try integer(value, key, in: 1...1_000_000)
        case "llm.allow_insecure_http":
            config.llm.allowInsecureHTTP = try bool(value, key)
        case "insights.enabled":
            let flag = try bool(value, key)
            config.insights = with(config.insights) { $0.enabled = flag }
        case "insights.record_app":
            let flag = try bool(value, key)
            config.insights = with(config.insights) { $0.recordApp = flag }
        case "insights.llm_analysis":
            let flag = try bool(value, key)
            config.insights = with(config.insights) { $0.llmAnalysis = flag }
        case "insights.llm_schedule":
            guard let schedule = InsightsConfig.Schedule(rawValue: value) else {
                throw VoxError.config(
                    "Invalid insights.llm_schedule '\(value)'",
                    detail: "Expected one of: \(InsightsConfig.Schedule.allCases.map(\.rawValue).joined(separator: ", "))"
                )
            }
            config.insights = with(config.insights) { $0.llmSchedule = schedule }
        case "insights.analysis_model_source":
            let source: AnalysisModelSource?
            if isUnset(value) {
                source = nil
            } else if let parsed = AnalysisModelSource(rawValue: value) {
                source = parsed
            } else {
                throw VoxError.config(
                    "Invalid insights.analysis_model_source '\(value)'",
                    detail: "Expected one of: \(AnalysisModelSource.allCases.map(\.rawValue).joined(separator: ", "))"
                )
            }
            config.insights = with(config.insights) { $0.analysisModelSource = source }
        case "insights.retention_days":
            let days = isUnset(value) ? nil : try integer(value, key, in: 1...36_500)
            config.insights = with(config.insights) { $0.retentionDays = days }
        case "insights.categories":
            // Comma-separated; "default" restores the built-in list.
            let names: [String]? = isUnset(value) || value.lowercased() == "default"
                ? nil
                : InsightsCategories.normalize(value.split(separator: ",").map(String.init))
            config.insights = with(config.insights) { $0.categories = names }
        case "insights.typing_wpm":
            let wpm = isUnset(value) ? nil : try integer(value, key, in: 1...300)
            config.insights = with(config.insights) { $0.typingWPM = wpm }
        case "insights.analysis_base_url":
            let url: String? = isUnset(value) ? nil : value
            if let url {
                var candidate = config.llm
                candidate.baseURL = url
                candidate.allowInsecureHTTP = config.insights?.analysisLLM?.allowInsecureHTTP
                try candidate.validateEndpointSecurity(label: "insights.analysis_base_url")
            }
            config.insights = with(config.insights) { $0.analysisLLM = withOverride($0.analysisLLM) { $0.baseURL = url } }
        case "insights.analysis_model":
            let model: String? = isUnset(value) ? nil : value
            config.insights = with(config.insights) { $0.analysisLLM = withOverride($0.analysisLLM) { $0.model = model } }
        case "insights.analysis_api_key_env_var":
            let envVar: String? = isUnset(value) ? nil : value
            config.insights = with(config.insights) {
                $0.analysisLLM = withOverride($0.analysisLLM) { $0.apiKeyEnvVar = envVar }
            }
        case "llm.keep_alive":
            config.llm.keepAlive = isUnset(value) ? nil : value
        case "llm.warm_on_hotkey":
            config.llm.warmOnHotkey = try bool(value, key)
        case "llm.output_token_factor":
            if isUnset(value) {
                config.llm.outputTokenFactor = nil
            } else {
                let factor = try number(value, key)
                guard factor >= 1 else {
                    throw VoxError.config(
                        "llm.output_token_factor must be at least 1, or off",
                        detail: "Below 1 the cap would cut off a cleanup that keeps every word."
                    )
                }
                config.llm.outputTokenFactor = factor
            }
        case "llm.disable_thinking":
            config.llm.disableThinking = try bool(value, key)
        case "llm.min_transcript_words":
            config.llm.minTranscriptWords = isUnset(value) ? nil : try integer(value, key, in: 0...50)
        case "llm.on_device_endpoints":
            if isUnset(value) {
                config.llm.onDeviceEndpoints = nil
            } else {
                let entries = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                for entry in entries where EndpointLocality.loopbackPort(ofEndpoint: entry) == nil {
                    throw VoxError.config(
                        "Invalid llm.on_device_endpoints entry '\(entry)'",
                        detail: "Only a loopback endpoint (localhost, 127.x.x.x, ::1) with a port can be on this Mac."
                    )
                }
                config.llm.onDeviceEndpoints = entries.isEmpty ? nil : entries
            }
        case "evaluation.schedule":
            let spelled = value.replacingOccurrences(of: "-", with: "_")
            guard let schedule = EvaluationConfig.Schedule(rawValue: spelled) else {
                throw VoxError.config(
                    "Invalid evaluation.schedule '\(value)'",
                    detail: "Use while_away (deep idle on power), manual, or off."
                )
            }
            var evaluation = config.evaluation ?? EvaluationConfig()
            evaluation.schedule = schedule
            config.evaluation = evaluation
        default:
            throw unknownKey(key)
        }
        try config.validate()
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func with(_ insights: InsightsConfig?, _ mutate: (inout InsightsConfig) throws -> Void) rethrows -> InsightsConfig {
        var copy = insights ?? InsightsConfig()
        try mutate(&copy)
        return copy
    }

    /// An override with every field cleared collapses back to `nil`.
    private static func withOverride(
        _ override: AnalysisLLMOverride?,
        _ mutate: (inout AnalysisLLMOverride) -> Void
    ) -> AnalysisLLMOverride? {
        var copy = override ?? AnalysisLLMOverride()
        mutate(&copy)
        return copy.isEmpty ? nil : copy
    }

    static let unsetWords: Set<String> = ["auto", "off", "none", "default", "unset", "null", ""]

    public static func isUnset(_ value: String) -> Bool {
        unsetWords.contains(value.lowercased())
    }

    static func unknownKey(_ key: String) -> VoxError {
        VoxError.config(
            "Unknown config key '\(key)'",
            detail: "Known keys: \(all.joined(separator: ", "))"
        )
    }

    static func bool(_ value: String, _ key: String) throws -> Bool {
        switch value.lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default: throw VoxError.config("\(key) expects a boolean, got '\(value)'")
        }
    }

    static func number(_ value: String, _ key: String) throws -> Double {
        guard let number = Double(value) else {
            throw VoxError.config("\(key) expects a number, got '\(value)'")
        }
        return number
    }

    static func integer(_ value: String, _ key: String, in range: ClosedRange<Int>) throws -> Int {
        guard let parsed = Int(value), range.contains(parsed) else {
            throw VoxError.config(
                "\(key) expects an integer between \(range.lowerBound) and \(range.upperBound), got '\(value)'"
            )
        }
        return parsed
    }

    /// Typos here would otherwise be silent — a missing sound just does not
    /// play — so the CLI only accepts the stock macOS sounds. Editing the
    /// config file by hand still allows a custom sound from `~/Library/Sounds`.
    static func soundName(_ value: String, _ key: String) throws -> String? {
        if isUnset(value) { return nil }
        guard let match = FeedbackConfig.systemSoundNames.first(
            where: { $0.caseInsensitiveCompare(value) == .orderedSame }
        ) else {
            throw VoxError.config(
                "Unknown sound '\(value)' for \(key)",
                detail: "Expected off or one of: \(FeedbackConfig.systemSoundNames.joined(separator: ", "))"
            )
        }
        return match
    }

    /// Same set the hotkey registration can actually express, so `config set`
    /// cannot accept a modifier that would later be dropped.
    static var knownModifiers: Set<String> { HotkeyConfig.supportedModifiers }

    static func modifiers(_ value: String) throws -> [String] {
        let parts = value
            .split(whereSeparator: { $0 == "+" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        for part in parts where !knownModifiers.contains(part) {
            throw VoxError.config(
                "Unknown modifier '\(part)'",
                detail: "Expected any of: \(knownModifiers.sorted().joined(separator: ", "))"
            )
        }
        // A hotkey with no modifier would register the bare key globally and
        // intercept ordinary typing, so require at least one.
        guard !parts.isEmpty else {
            throw VoxError.config(
                "A hotkey needs at least one modifier",
                detail: "Expected any of: \(knownModifiers.sorted().joined(separator: ", "))"
            )
        }
        return parts
    }
}
