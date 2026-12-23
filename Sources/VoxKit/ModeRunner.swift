import Foundation

public struct ModeResult: Sendable, Equatable {
    public let text: String
    public let mode: String
    public let kind: ModeDefinition.Kind
    /// The LLM actually used, when the mode was an LLM mode.
    public let llmModel: String?
    /// Set when the mode skipped its work: no speech (nothing delivered), or
    /// too few words for the LLM (the local cleanup delivered).
    public let skipReason: DictationSkipReason?

    public init(
        text: String, mode: String, kind: ModeDefinition.Kind, llmModel: String? = nil,
        skipReason: DictationSkipReason? = nil
    ) {
        self.text = text
        self.mode = mode
        self.kind = kind
        self.llmModel = llmModel
        self.skipReason = skipReason
    }
}

/// What a dictation delivered when its mode failed (an LLM timeout, error,
/// rejected output, unavailable model): the deterministic local cleanup of
/// whisper's transcript, or, if even that couldn't produce text, the raw
/// transcript itself.
public enum ModeFallback: String, Codable, Sendable, Equatable {
    case cleanup
    case raw
}

/// Applies a mode to a finished transcript.
///
/// Runs strictly downstream of transcription: whisper.cpp has no LLM concept,
/// and every LLM call happens here against one OpenAI-compatible endpoint.
public struct ModeRunner: Sendable {
    private let llmConfig: LLMConfig
    private let clientFactory: @Sendable (LLMConfig) throws -> ChatCompletionClient

    public init(
        llmConfig: LLMConfig,
        clientFactory: @escaping @Sendable (LLMConfig) throws -> ChatCompletionClient = {
            try LiteLLMClient(config: $0)
        }
    ) {
        self.llmConfig = llmConfig
        self.clientFactory = clientFactory
    }

    /// `vocabulary` (user terms plus corpus-seeded ones, see
    /// `VocabularyEntry.merge`) becomes spelling guidance in an LLM mode's
    /// system prompt, filtered and capped by `LLMGlossary`: seeded terms only
    /// go to an endpoint on this Mac unless `seededToRemote`, and only those
    /// the transcript sounds like. Raw and cleanup modes ignore it.
    /// `onRequest` fires with the model name immediately before an LLM
    /// request is sent — never for raw/cleanup modes, a blank transcript, or
    /// a client that fails its setup checks — so a UI can show "waiting for
    /// the LLM" only while one actually is.
    /// With `applyOutputGuard` (the default), an LLM output outside the
    /// mode's `ModeOutputGuard` throws `LLMFailureMessage.rejectedOutput`, so
    /// the caller delivers the cleanup fallback (`fallback(for:)`) instead. `vox modes eval`
    /// turns it off to see and score every output. `reassertKeepAlive: false`
    /// skips the keep_alive re-assert after the request (the engine's own
    /// model lifecycle decides what stays loaded).
    public func run(
        transcript: String,
        mode: ModeDefinition,
        vocabulary: [VocabularyEntry] = [],
        seededToRemote: Bool = false,
        applyOutputGuard: Bool = true,
        reassertKeepAlive: Bool = true,
        onRequest: (@Sendable (String) -> Void)? = nil
    ) async throws -> ModeResult {
        try mode.validate()
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        // Whisper's "." or "..." for a breath or silence is not speech, in any
        // mode: deliver nothing rather than paste a lone full stop, and never
        // spend an LLM round trip on it (it would only hallucinate content).
        guard DictationGate.hasSpeech(trimmed) else {
            return ModeResult(text: "", mode: mode.name, kind: mode.kind, skipReason: .noSpeech)
        }

        switch mode.kind {
        case .raw:
            return ModeResult(text: trimmed, mode: mode.name, kind: .raw)
        case .cleanup:
            // No vocabulary rewrite here: without sentence context a seeded
            // "Pushback" cannot be told apart from a spoken "push back".
            // Whisper's initial prompt already biased the decode.
            return ModeResult(text: TextCleanup.clean(trimmed), mode: mode.name, kind: .cleanup)
        case .llm:
            // A word or so needs no rewrite, and a slow model would make the
            // user wait seconds for a stray "Okay.": deliver the local cleanup.
            if let reason = DictationGate.llmSkipReason(for: trimmed, minimumWords: llmConfig.minimumTranscriptWords) {
                return ModeResult(
                    text: reason == .noSpeech ? "" : TextCleanup.clean(trimmed), mode: mode.name, kind: .llm,
                    llmModel: nil, skipReason: reason
                )
            }
            // Per-mode endpoint/key/model overrides resolve here, so one mode
            // can run on a hosted provider while the rest stay local.
            let effective = llmConfig.effective(for: mode)
            // Sent as a plain user-role message, a transcript that happens to
            // talk about "the LLM" or "this transcript" reads to a small
            // model as a live message directed at it, not data to edit — it
            // answers instead of editing. Delimiting it heads that off; the
            // built-in prompts below are written to match.
            let request = ChatCompletionRequest(
                model: effective.model,
                systemPrompt: Self.systemPrompt(
                    mode.prompt ?? "",
                    vocabulary: LLMGlossary.terms(
                        for: trimmed, vocabulary: vocabulary,
                        includeSeeded: effective.keepsDataOnDevice || seededToRemote
                    )
                ),
                priorTurns: (mode.examples ?? []).map {
                    ChatCompletionRequest.Turn(user: Self.wrap($0.input), assistant: $0.output)
                },
                userText: Self.wrap(trimmed),
                temperature: effective.temperature,
                maxOutputTokens: effective.outputTokenLimit(forInputWords: ModeOutputCheck.wordCount(trimmed)),
                disableThinking: effective.disableThinking ?? false
            )
            let client = try clientFactory(effective)
            onRequest?(effective.model)
            let completion = Self.stripArtifacts(try await client.complete(request))
            // Ollama's /v1 endpoint ignores keep_alive and resets the model's
            // expiry to the server default on every request; re-assert it.
            // The evaluation engine turns this off: a re-assert landing after
            // it unloads a candidate would load the candidate again.
            if reassertKeepAlive, effective.keepAlive != nil, effective.isLoopbackEndpoint {
                Task.detached(priority: .utility) { await OllamaControl.preload(config: effective) }
            }
            // A whitespace-only reply would otherwise "succeed" and replace
            // a real transcript with nothing; failing here sends the caller
            // down the cleanup fallback instead.
            guard !completion.isEmpty else {
                throw VoxError.llm(LLMFailureMessage.emptyResponse, detail: "The reply was only whitespace")
            }
            if applyOutputGuard, let outputGuard = mode.effectiveOutputGuard {
                let check = ModeOutputCheck.evaluate(raw: trimmed, output: completion, guard: outputGuard)
                guard check.isOK else {
                    throw VoxError.llm(LLMFailureMessage.rejectedOutput, detail: check.summary)
                }
            }
            return ModeResult(
                text: completion,
                mode: mode.name,
                kind: .llm,
                llmModel: effective.model
            )
        }
    }

    /// What a dictation delivers: the mode's output, or, when the mode
    /// failed, `fallback(for:)` of the transcript with the error.
    public struct Outcome: Sendable, Equatable {
        public let result: ModeResult
        public let error: VoxError?
        public let fallback: ModeFallback?
    }

    /// `run`, but a failure never throws: whisper has already succeeded by
    /// the time a mode runs, so a failed mode (LLM timeout, error, rejected
    /// output, unavailable model) degrades to the local cleanup of the
    /// transcript — raw if cleanup can't produce text — with the error kept
    /// so the caller can say the mode didn't run. `DictationPipeline` uses it.
    public func runOrFallBack(
        transcript: String,
        mode: ModeDefinition,
        vocabulary: [VocabularyEntry] = [],
        seededToRemote: Bool = false,
        cleanup: (String) throws -> String = { TextCleanup.clean($0) },
        onRequest: (@Sendable (String) -> Void)? = nil
    ) async -> Outcome {
        do {
            let result = try await run(
                transcript: transcript, mode: mode, vocabulary: vocabulary,
                seededToRemote: seededToRemote, onRequest: onRequest
            )
            return Outcome(result: result, error: nil, fallback: nil)
        } catch {
            // Deterministic and local: filler and stutter removal only, never
            // a vocabulary rewrite (no sentence context without the LLM).
            let degraded = Self.fallback(for: transcript, cleanup: cleanup)
            return Outcome(
                result: ModeResult(text: degraded.text, mode: mode.name, kind: mode.kind),
                error: VoxError.wrap(error, code: .llm, message: "Mode '\(mode.name)' failed"),
                fallback: degraded.fallback
            )
        }
    }

    /// The text to deliver when a mode failed: `TextCleanup` of the
    /// transcript, local and with no network. It must never lose what was
    /// said, so a cleanup that throws, or that empties a transcript with
    /// words in it, falls back to the raw transcript. `cleanup` is
    /// injectable for tests only.
    public static func fallback(
        for transcript: String,
        cleanup: (String) throws -> String = { TextCleanup.clean($0) }
    ) -> (text: String, fallback: ModeFallback) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cleaned = try? cleanup(trimmed),
            !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || trimmed.isEmpty
        else {
            return (transcript, .raw)
        }
        return (cleaned, .cleanup)
    }

    /// The system prompt with the vocabulary glossary appended. Kept as an
    /// addendum rather than woven into the mode's own prompt so a custom mode
    /// gets the same guidance without editing it.
    public static func systemPrompt(_ prompt: String, vocabulary: [String]) -> String {
        let terms = VocabInjector.normalize(vocabulary)
        guard !terms.isEmpty else { return prompt }
        // Short on purpose: it rides on every LLM-mode request, and a small
        // local model pays for each token.
        let glossary = """
            Names and terms the speaker uses: \(terms.joined(separator: ", ")). Where the transcript \
            has a misheard or split form of one that is clearly meant (e.g. "pay pal" for \
            "PayPal"), use this spelling. Leave ordinary language alone.
            """
        return prompt.isEmpty ? glossary : prompt + "\n\n" + glossary
    }

    static func wrap(_ transcript: String) -> String {
        "<transcript>\(transcript)</transcript>"
    }

    /// Removes what models wrap an answer in rather than the answer itself:
    /// a reasoning model's `<think>` block, and echoed `<transcript>` tags
    /// around the whole reply.
    static func stripArtifacts(_ completion: String) -> String {
        var text = completion
        while let open = text.range(of: "<think>"),
            let close = text.range(of: "</think>", range: open.upperBound..<text.endIndex)
        {
            text.removeSubrange(open.lowerBound..<close.upperBound)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<transcript>"), text.hasSuffix("</transcript>") {
            text = String(text.dropFirst("<transcript>".count).dropLast("</transcript>".count))
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
