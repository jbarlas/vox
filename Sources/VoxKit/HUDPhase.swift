import Foundation

/// What the floating dictation HUD is showing. Platform-independent so the
/// transitions can be unit-tested without AppKit; `RecordingOverlayController`
/// only renders whatever phase `HUDStateMachine` hands it.
public enum HUDPhase: Equatable, Sendable {
    case hidden
    /// The dictation has begun but the microphone isn't open yet (model
    /// resolution, audio engine start).
    case starting
    case recording(since: Date)
    case transcribing
    /// An LLM request for `mode` (going to `model`, when known) is in flight.
    case refining(mode: String, model: String?, since: Date)
    case succeeded(HUDOutcome)
    case failed(HUDFailure)

    /// Order of the in-flight phases. Stage callbacks hop to the main actor
    /// in separate tasks, so one can land late; ranking them keeps the HUD
    /// from ever stepping backwards (e.g. "Transcribing" after "Refining").
    var progressRank: Int {
        switch self {
        case .hidden: return 0
        case .starting: return 1
        case .recording: return 2
        case .transcribing: return 3
        case .refining: return 4
        case .succeeded, .failed: return 5
        }
    }

    public var isTerminal: Bool { progressRank == 5 }
}

public struct HUDOutcome: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case success
        /// Nothing went wrong, but nothing useful came out either.
        case notice
    }

    public var style: Style
    public var title: String
    public var detail: String?

    public init(style: Style = .success, title: String, detail: String? = nil) {
        self.style = style
        self.title = title
        self.detail = detail
    }
}

public struct HUDFailure: Equatable, Sendable {
    /// What went wrong, short enough for one line ("LLM timed out after 60s").
    public var title: String
    /// Second line when there is no fallback note.
    public var detail: String?
    /// Set when the transcript was still delivered (cleaned up without AI,
    /// or raw), so the user knows
    /// they didn't lose what they said. Shown in place of `detail`, which is
    /// why the reason itself lives in `title`.
    public var fallbackNote: String?

    public init(title: String, detail: String? = nil, fallbackNote: String? = nil) {
        self.title = title
        self.detail = detail
        self.fallbackNote = fallbackNote
    }
}

public enum HUDEvent: Equatable, Sendable {
    case began
    case recordingStarted(at: Date)
    /// Recording is now hands-free (double-tap or toggle activation): it
    /// keeps going after the hotkey is released.
    case recordingLocked
    case transcriptionStarted
    /// An LLM request is actually on the wire. Raw/cleanup modes, a blank
    /// transcript, and a client that fails setup never send one, so they
    /// never show the waiting phase.
    case llmRequestStarted(mode: String, model: String?, at: Date)
    /// The result was handed to its destination. `modeError` set means the
    /// mode failed and `fallback` was delivered instead.
    case delivered(Delivery)
    /// The dictation failed outright: nothing was delivered.
    case failed(VoxError)
    case cancelled
    /// The auto-dismiss timer for dictation `generation` fired.
    case dismissed(generation: Int)
}

public struct Delivery: Equatable, Sendable {
    public var destination: OutputConfig.Destination
    public var transcriptIsEmpty: Bool
    public var mode: String
    public var usedLLM: Bool
    public var modeError: VoxError?
    /// What was delivered in place of the mode's output; `nil` with a
    /// `modeError` means raw.
    public var fallback: ModeFallback?
    public var modeElapsed: TimeInterval
    /// Set when the text went to a pinned terminal instead of `destination`:
    /// the target's title ("vox · claude").
    public var sentTo: String?
    /// Set when a pinned send didn't happen: why. The text is held for the
    /// user (Copy, Send to…), never delivered anywhere else.
    public var notSent: String?
    /// Why the dictation skipped work; `tooShort` shows "Too short".
    public var skipReason: DictationSkipReason?
    /// The app whose profile changed the output from the default ("Copy
    /// only" in Brave), named in the HUD; `nil` when it's the default.
    public var appRule: String?
    /// Not pasted, not copied and not in History: the menu bar's last
    /// dictation is the only copy, so the HUD says where to find it.
    public var keptNowhere: Bool

    public init(
        destination: OutputConfig.Destination,
        transcriptIsEmpty: Bool,
        mode: String,
        usedLLM: Bool,
        modeError: VoxError? = nil,
        fallback: ModeFallback? = nil,
        modeElapsed: TimeInterval = 0,
        sentTo: String? = nil,
        notSent: String? = nil,
        skipReason: DictationSkipReason? = nil,
        appRule: String? = nil,
        keptNowhere: Bool = false
    ) {
        self.sentTo = sentTo
        self.notSent = notSent
        self.destination = destination
        self.transcriptIsEmpty = transcriptIsEmpty
        self.mode = mode
        self.usedLLM = usedLLM
        self.modeError = modeError
        self.fallback = fallback
        self.modeElapsed = modeElapsed
        self.skipReason = skipReason
        self.appRule = appRule
        self.keptNowhere = keptNowhere
    }
}

public struct HUDStateMachine: Sendable {
    public private(set) var phase: HUDPhase = .hidden
    /// Bumped on every `.began`, so an auto-dismiss scheduled for one
    /// dictation can never hide the next one.
    public private(set) var generation = 0
    /// The current dictation's recording is hands-free. Reset by `.began`.
    public private(set) var isLocked = false

    public init() {}

    /// What the window layer must do beyond rendering the new phase.
    public enum Effect: Equatable, Sendable {
        case none
        /// Place the panel on the screen the user is on now and bring it
        /// in front — on every new dictation, including one started while the
        /// previous result is still showing (possibly on another display).
        case present
        case hide
    }

    @discardableResult
    public mutating func send(_ event: HUDEvent) -> Effect {
        let previous = phase
        apply(event)
        if case .began = event { return .present }
        if phase == .hidden, previous != .hidden { return .hide }
        return .none
    }

    private mutating func apply(_ event: HUDEvent) {
        switch event {
        case .began:
            generation += 1
            isLocked = false
            phase = .starting
        case .recordingStarted(let at):
            advance(to: .recording(since: at))
        case .recordingLocked:
            // Only meaningful before the recording ends; a late lock must not
            // decorate "Transcribing…".
            guard phase.progressRank == 1 || phase.progressRank == 2 else { return }
            isLocked = true
        case .transcriptionStarted:
            advance(to: .transcribing)
        case .llmRequestStarted(let name, let model, let at):
            advance(to: .refining(mode: name, model: model, since: at))
        case .delivered(let delivery):
            guard phase != .hidden else { return }
            phase = Self.phase(for: delivery)
        case .failed(let error):
            guard phase != .hidden else { return }
            phase = .failed(Self.failure(for: error))
        case .cancelled:
            phase = .hidden
        case .dismissed(let generation):
            guard generation == self.generation, phase.isTerminal else { return }
            phase = .hidden
        }
    }

    private mutating func advance(to next: HUDPhase) {
        guard phase != .hidden, !phase.isTerminal, next.progressRank > phase.progressRank else { return }
        phase = next
    }

    /// How long a terminal phase stays up before it dismisses itself. `nil`
    /// for in-flight phases, which stay up until the next event.
    public static func autoDismissDelay(for phase: HUDPhase) -> TimeInterval? {
        switch phase {
        case .succeeded(let outcome): return outcome.style == .success ? 1.4 : 2.2
        case .failed(let failure): return failure.fallbackNote == nil ? 4.5 : 4.0
        default: return nil
        }
    }

    // MARK: - Copy

    static func phase(for delivery: Delivery) -> HUDPhase {
        if let reason = delivery.notSent, !delivery.transcriptIsEmpty {
            return .failed(HUDFailure(title: "Not sent", detail: reason))
        }
        if let modeError = delivery.modeError {
            var failure = llmFailure(for: modeError, elapsed: delivery.modeElapsed)
            let fallback = delivery.fallback ?? .raw
            failure.fallbackNote = delivery.sentTo == nil
                ? fallbackNote(for: delivery.destination, fallback: fallback)
                : (fallback == .cleanup ? "Cleaned up without AI and sent" : "Raw transcript sent instead")
            return .failed(failure)
        }
        if delivery.skipReason == .tooShort {
            return .succeeded(HUDOutcome(style: .notice, title: "Too short"))
        }
        if delivery.transcriptIsEmpty {
            return .succeeded(HUDOutcome(style: .notice, title: "No speech detected"))
        }
        var details: [String] = []
        if delivery.usedLLM {
            details.append("Refined with \(delivery.mode) · \(formatSeconds(delivery.modeElapsed))")
        }
        if delivery.keptNowhere {
            details.append("Not kept: copy it from the menu bar")
        } else if let app = delivery.appRule {
            details.append("Set for \(app)")
        }
        // A pinned send reports `destination: .none` with `sentTo`: it went
        // to the terminal, not only to History.
        let title = delivery.sentTo.map { "Sent to \($0)" }
            ?? (delivery.destination == .none ? "Kept in History" : deliveredTitle(for: delivery.destination))
        return .succeeded(HUDOutcome(
            style: delivery.keptNowhere ? .notice : .success,
            title: delivery.keptNowhere ? "Not pasted or copied" : title,
            detail: details.isEmpty ? nil : details.joined(separator: " · ")
        ))
    }

    static func deliveredTitle(for destination: OutputConfig.Destination) -> String {
        switch destination {
        case .clipboard, .json, .stdout: return "Copied"
        case .autoPaste: return "Pasted"
        case .none: return "Done"
        }
    }

    static func fallbackNote(for destination: OutputConfig.Destination, fallback: ModeFallback) -> String {
        if fallback == .cleanup {
            switch destination {
            case .clipboard, .json, .stdout: return "Cleaned up without AI and copied"
            case .autoPaste: return "Cleaned up without AI and pasted"
            case .none: return "Cleaned up without AI instead"
            }
        }
        switch destination {
        case .clipboard, .json, .stdout: return "Raw transcript copied instead"
        case .autoPaste: return "Raw transcript pasted instead"
        case .none: return "Kept the raw transcript instead"
        }
    }

    static func llmFailure(for error: VoxError, elapsed: TimeInterval) -> HUDFailure {
        switch LLMFailureKind.classify(error) {
        case .timeout:
            return HUDFailure(title: "LLM timed out after \(formatSeconds(elapsed))", detail: error.message)
        case .unreachable:
            return HUDFailure(title: "LLM unreachable", detail: "Is the endpoint running?")
        case .emptyResponse:
            return HUDFailure(title: "LLM returned an empty reply", detail: error.message)
        case .httpStatus(let status):
            return HUDFailure(title: "LLM error · HTTP \(status)", detail: error.message)
        case .invalidResponse:
            return HUDFailure(title: "LLM reply unreadable", detail: error.message)
        case .rejectedOutput:
            return HUDFailure(title: "LLM output looked wrong", detail: error.detail)
        case .misconfigured:
            return HUDFailure(title: "LLM not configured", detail: error.message)
        case .other:
            return HUDFailure(title: "LLM step failed", detail: error.message)
        }
    }

    static func failure(for error: VoxError) -> HUDFailure {
        let title: String
        switch error.code {
        case .microphone: title = "Microphone unavailable"
        // Both the microphone and auto-paste (Accessibility) report
        // `.permission`; only the message says which.
        case .permission:
            title = error.message.localizedCaseInsensitiveContains("Accessibility")
                ? "Accessibility access needed"
                : "Microphone access needed"
        case .audio: title = "Audio problem"
        case .model: title = "Model unavailable"
        case .transcription: title = "Transcription failed"
        case .output: title = "Couldn't deliver the text"
        case .config: title = "Configuration problem"
        case .llm: title = "LLM step failed"
        case .timeout: title = "Timed out"
        case .cancelled, .internalError: title = "Dictation failed"
        }
        return HUDFailure(title: title, detail: error.message)
    }

    static func formatSeconds(_ seconds: TimeInterval) -> String {
        seconds < 10
            ? String(format: "%.1fs", max(0, seconds))
            : "\(Int(seconds.rounded()))s"
    }
}

/// Coarse buckets for an LLM failure, so the HUD can say *what* went wrong
/// in a few words. Matches the messages `LiteLLMClient` throws, pinned by
/// `LLMFailureMessage` so the two can't drift apart silently.
public enum LLMFailureKind: Equatable, Sendable {
    case unreachable
    case timeout
    case emptyResponse
    case httpStatus(Int)
    case invalidResponse
    /// The reply came back but failed the mode's output guard.
    case rejectedOutput
    case misconfigured
    case other

    public static func classify(_ error: VoxError) -> LLMFailureKind {
        let message = error.message
        if error.code == .config { return .misconfigured }
        if message == LLMFailureMessage.rejectedOutput { return .rejectedOutput }
        if message.contains(LLMFailureMessage.timeoutMarker) { return .timeout }
        if message.hasPrefix(LLMFailureMessage.unreachablePrefix) { return .unreachable }
        if message == LLMFailureMessage.emptyResponse { return .emptyResponse }
        if message == LLMFailureMessage.invalidResponse { return .invalidResponse }
        if message.hasPrefix(LLMFailureMessage.httpStatusPrefix),
            let status = Int(message.dropFirst(LLMFailureMessage.httpStatusPrefix.count))
        {
            return .httpStatus(status)
        }
        // `LiteLLMClient.init`'s missing-API-key error (code .llm).
        if message.contains("is not set") || message.contains("not a valid URL") { return .misconfigured }
        return .other
    }
}

/// The user-facing messages `LiteLLMClient`/`ModeRunner` throw for each kind
/// of LLM failure, shared with `LLMFailureKind.classify`.
public enum LLMFailureMessage {
    static let timeoutMarker = "didn't respond within"
    static let unreachablePrefix = "Could not reach the LLM endpoint"
    static let httpStatusPrefix = "LLM endpoint returned HTTP "
    public static let emptyResponse = "LLM response contained no message content"
    public static let invalidResponse = "LLM response was not valid chat-completions JSON"
    /// The mode's output guard rejected the reply (length ratio, or it read
    /// as an answer rather than a cleanup).
    public static let rejectedOutput = "LLM output looked wrong"

    static func timeout(endpoint: String, seconds: TimeInterval) -> String {
        "LLM endpoint at \(endpoint) \(timeoutMarker) \(Int(seconds))s"
    }

    static func unreachable(endpoint: String) -> String {
        "\(unreachablePrefix) at \(endpoint)"
    }

    static func httpStatus(_ status: Int) -> String {
        "\(httpStatusPrefix)\(status)"
    }
}
