import Foundation

/// The optional live preview the menu bar app shows while recording: short
/// re-decodes of the audio captured so far, drawn dimmed in a bubble beside
/// the pill (or the HUD), so the user can see their words arrive.
///
/// Display only. Nothing here ever reaches a mode, the output router,
/// session history, recordings or the CLI's JSON: the final full pass
/// replaces it. Ported from PR #33's core, with commit points at speech
/// pauses, a trimmed `audio_ctx`, real cancellation and freeze-on-stop
/// (DESIGN.md §1).
///
/// Every field is Optional: config.json outlives the build that adds this.
public struct LivePreviewConfig: Codable, Sendable, Equatable {
    /// Off by default (`nil`).
    public var enabled: Bool?
    /// `nil` picks `defaultModelID(physicalMemory:)`: base.en, tiny.en on an
    /// 8 GB Mac. Loaded in its own whisper context, never the final model's.
    public var model: String?
    /// Seconds between partial decodes. `nil` is `defaultInterval`.
    public var intervalSeconds: Double?
    /// Keeps the text bubbles out of screen captures (`sharingType = .none`):
    /// screen shares, screenshots and the user's own recordings alike.
    public var hideFromScreenCapture: Bool?

    public init(
        enabled: Bool? = nil,
        model: String? = nil,
        intervalSeconds: Double? = nil,
        hideFromScreenCapture: Bool? = nil
    ) {
        self.enabled = enabled
        self.model = model
        self.intervalSeconds = intervalSeconds
        self.hideFromScreenCapture = hideFromScreenCapture
    }

    public static let defaultInterval: Double = 0.75

    public var isEnabled: Bool { enabled ?? false }
    public var interval: Double { intervalSeconds ?? Self.defaultInterval }
    public var hidesFromScreenCapture: Bool { hideFromScreenCapture ?? false }

    /// base.en, or tiny.en on a Mac with 8 GB or less (DESIGN.md Q3).
    public static func defaultModelID(physicalMemory: UInt64) -> String {
        physicalMemory <= 8 * 1_073_741_824 ? "tiny.en" : "base.en"
    }

    /// The preview model, or nil when there is none that fits: the catalog's
    /// small models are English-only, so a non-English `language` gets no
    /// preview unless the user named a model.
    public func resolvedModel(language: String?, physicalMemory: UInt64) -> WhisperModel? {
        if let model { return ModelCatalog.model(id: model) }
        guard language == "en" else { return nil }
        return ModelCatalog.model(id: Self.defaultModelID(physicalMemory: physicalMemory))
    }

    public func validate() throws {
        if let model, ModelCatalog.model(id: model) == nil {
            throw VoxError.config(
                "Unknown live_preview.model '\(model)'",
                detail: "Known models: \(ModelCatalog.all.map(\.id).joined(separator: ", "))"
            )
        }
        if let intervalSeconds, !(0.25...5).contains(intervalSeconds) {
            throw VoxError.config("live_preview.interval_seconds must be between 0.25 and 5")
        }
    }
}

extension VoxConfig {
    public var livePreviewSettings: LivePreviewConfig { livePreview ?? LivePreviewConfig() }
}

/// What the bubble draws. `committed` and `stable` are drawn dimmed, the
/// `volatile` tail italic; a frozen snapshot (recording stopped) has no
/// cursor and never changes again.
public struct LivePreviewSnapshot: Sendable, Equatable {
    /// Text of chunks that ended at a pause (or the 12 s cut): never decoded again.
    public var committed: String
    /// Words of the current chunk that two consecutive decodes agreed on
    /// (LocalAgreement-2): they stay even if a later decode disagrees.
    public var stable: String
    /// The rest of the current chunk's latest decode.
    public var volatile: String
    public var isFrozen: Bool
    /// The Mac was too slow to keep up; the preview stopped for this dictation.
    public var isPaused: Bool

    public init(committed: String = "", stable: String = "", volatile: String = "", isFrozen: Bool = false, isPaused: Bool = false) {
        self.committed = committed
        self.stable = stable
        self.volatile = volatile
        self.isFrozen = isFrozen
        self.isPaused = isPaused
    }

    /// Committed and stable text, which is drawn in one style.
    public var settled: String { LivePreviewText.join(committed, stable) }
    public var text: String { LivePreviewText.join(settled, volatile) }
    public var isEmpty: Bool { committed.isEmpty && stable.isEmpty && volatile.isEmpty }
}

/// One preview decode to run, as a half-open sample range into the capture
/// buffer. `generation` keeps a result from an earlier recording out.
public struct LivePreviewRequest: Sendable, Equatable {
    public let id: Int
    public let generation: Int
    public let sampleRange: Range<Int>
    /// The chunk ends here: its text is frozen into `committed`.
    public let commitsChunk: Bool
    /// whisper.cpp `audio_ctx` for this chunk (encoder frames, 1500 = 30 s).
    public let audioContext: Int

    public var sampleCount: Int { sampleRange.count }
}

/// Decides when to decode, which audio, and what the bubble shows.
/// Pure state: the caller owns the buffer, the clock and the engine, so the
/// chunking rules are unit-tested without a microphone.
///
/// `start()` → `audioDidGrow` / `tick(now:)` / `complete` → `stop()`.
public struct LivePreviewScheduler: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case idle, recording, stopped }

    /// One step of the scheduler: a decode to start, and/or a new snapshot
    /// (a chunk committed at a pause without needing another decode).
    public struct Tick: Sendable, Equatable {
        public var request: LivePreviewRequest?
        public var snapshot: LivePreviewSnapshot?
    }

    public let sampleRate: Double
    /// Below this much new audio, a decode would only repeat the last one.
    public let minimumNewSamples: Int
    /// A run this long below `speechThresholdDB` is a pause: the chunk ends.
    public let pauseSamples: Int
    /// Nobody paused: cut here anyway.
    public let maxChunkSamples: Int
    public let speechThresholdDB: Double
    public static let maxInterval: Double = 3

    public private(set) var interval: Double
    public private(set) var phase: Phase = .idle
    public private(set) var snapshot = LivePreviewSnapshot()
    public private(set) var inFlight: LivePreviewRequest?
    public private(set) var completedRequestCount = 0

    private var generation = 0
    private var nextRequestID = 0
    private var totalSamples = 0
    private var chunkStart = 0
    private var lastRequestAt: Date?
    /// End of the last decode applied to the current chunk.
    private var lastDecodedEnd = 0
    /// Where the current chunk's first and latest speech-level buffer ended.
    private var firstSpeechEnd: Int?
    private var lastSpeechEnd = 0
    /// The current chunk's previous decode, for LocalAgreement-2.
    private var previousWords: [String] = []
    private var stableWords: [String] = []
    private var slowStreak = 0
    private let initialInterval: Double

    public init(
        sampleRate: Double,
        interval: Double = LivePreviewConfig.defaultInterval,
        speechThresholdDB: Double = -45,
        minimumNewSeconds: Double = 0.5,
        pauseSeconds: Double = 0.3,
        maxChunkSeconds: Double = 12
    ) {
        self.sampleRate = sampleRate
        self.initialInterval = interval
        self.interval = interval
        self.speechThresholdDB = speechThresholdDB
        self.minimumNewSamples = max(1, Int(minimumNewSeconds * sampleRate))
        self.pauseSamples = max(1, Int(pauseSeconds * sampleRate))
        self.maxChunkSamples = max(1, Int(maxChunkSeconds * sampleRate))
    }

    public var isRecording: Bool { phase == .recording }

    /// `audio_ctx` for a chunk this long: as whisper.cpp's `stream` example,
    /// the encoder sees only the frames the audio fills, plus a margin,
    /// instead of a padded 30 s window.
    public static func audioContext(samples: Int, sampleRate: Double) -> Int {
        let seconds = Double(samples) / sampleRate
        return min(1500, Int((seconds / 30 * 1500).rounded(.up)) + 64)
    }

    public mutating func start() {
        generation += 1
        phase = .recording
        snapshot = LivePreviewSnapshot()
        inFlight = nil
        totalSamples = 0
        chunkStart = 0
        lastRequestAt = nil
        lastDecodedEnd = 0
        firstSpeechEnd = nil
        lastSpeechEnd = 0
        previousWords = []
        stableWords = []
        slowStreak = 0
        interval = initialInterval
        completedRequestCount = 0
    }

    /// The recording ended. The preview freezes as it is (it is never blanked:
    /// text vanishing at stop reads as lost words) and nothing in flight may
    /// change it. Returns the frozen snapshot.
    @discardableResult
    public mutating func stop() -> LivePreviewSnapshot {
        if phase == .recording { generation += 1 }
        phase = .stopped
        inFlight = nil
        snapshot.isFrozen = true
        return snapshot
    }

    /// The buffer now holds `totalSamples`; the samples just added had this
    /// level (dBFS), which is what finds speech and pauses.
    public mutating func audioDidGrow(totalSamples newTotal: Int, levelDB: Double) {
        guard phase == .recording, newTotal > totalSamples else { return }
        totalSamples = newTotal
        if levelDB > speechThresholdDB {
            lastSpeechEnd = newTotal
            if firstSpeechEnd == nil { firstSpeechEnd = newTotal }
        }
    }

    public mutating func tick(now: Date) -> Tick {
        guard phase == .recording, !snapshot.isPaused, inFlight == nil else { return Tick() }

        // No speech in this chunk yet: never decode silence (that is where
        // "Thank you." comes from). Keep a short lead-in for the onset.
        guard firstSpeechEnd != nil else {
            chunkStart = max(chunkStart, totalSamples - pauseSamples)
            lastDecodedEnd = chunkStart
            return Tick()
        }

        let pausedFor = totalSamples - lastSpeechEnd
        if pausedFor >= pauseSamples {
            // A pause: the chunk ends just after its last speech.
            let end = min(totalSamples, lastSpeechEnd + pauseSamples / 2)
            if lastDecodedEnd >= lastSpeechEnd, !previousWords.isEmpty || !stableWords.isEmpty {
                // The last decode already heard all of it: commit what is
                // on screen, without decoding the same audio again.
                commitChunk(text: LivePreviewText.join(snapshot.stable, snapshot.volatile), end: max(end, lastDecodedEnd))
                return Tick(snapshot: snapshot)
            }
            return Tick(request: makeRequest(chunkStart..<end, commits: true, now: now))
        }

        if totalSamples - chunkStart >= maxChunkSamples {
            return Tick(request: makeRequest(chunkStart..<(chunkStart + maxChunkSamples), commits: true, now: now))
        }

        if let lastRequestAt, now.timeIntervalSince(lastRequestAt) < interval { return Tick() }
        guard totalSamples - lastDecodedEnd >= minimumNewSamples,
            totalSamples - chunkStart >= minimumNewSamples
        else { return Tick() }
        return Tick(request: makeRequest(chunkStart..<totalSamples, commits: false, now: now))
    }

    private mutating func makeRequest(_ range: Range<Int>, commits: Bool, now: Date) -> LivePreviewRequest {
        let request = LivePreviewRequest(
            id: nextRequestID,
            generation: generation,
            sampleRange: range,
            commitsChunk: commits,
            audioContext: Self.audioContext(samples: range.count, sampleRate: sampleRate)
        )
        nextRequestID += 1
        inFlight = request
        lastRequestAt = now
        return request
    }

    /// Applies a decode's text. `elapsed` (seconds) drives the busy fallback.
    /// Returns the new snapshot, or nil for a stale result (an older
    /// generation, superseded, or after `stop()`).
    @discardableResult
    public mutating func complete(_ request: LivePreviewRequest, text rawText: String, elapsed: Double = 0) -> LivePreviewSnapshot? {
        guard phase == .recording, let inFlight, inFlight == request, request.generation == generation else {
            if self.inFlight == request { self.inFlight = nil }
            return nil
        }
        self.inFlight = nil
        completedRequestCount += 1
        let text = LivePreviewText.clean(rawText)
        if request.commitsChunk {
            commitChunk(text: text, end: request.sampleRange.upperBound)
        } else {
            lastDecodedEnd = request.sampleRange.upperBound
            let words = text.split(separator: " ").map(String.init)
            let agreed = LivePreviewText.agreedPrefixCount(previousWords, words)
            if agreed > stableWords.count { stableWords = Array(words.prefix(agreed)) }
            previousWords = words
            snapshot.stable = stableWords.joined(separator: " ")
            snapshot.volatile = words.count > stableWords.count
                ? words.dropFirst(stableWords.count).joined(separator: " ")
                : ""
        }
        adapt(elapsed: elapsed)
        return snapshot
    }

    /// A failed decode: free the slot, keep what is on screen.
    public mutating func fail(_ request: LivePreviewRequest) {
        guard inFlight == request else { return }
        inFlight = nil
    }

    private mutating func commitChunk(text: String, end: Int) {
        snapshot.committed = LivePreviewText.join(snapshot.committed, text)
        snapshot.stable = ""
        snapshot.volatile = ""
        stableWords = []
        previousWords = []
        chunkStart = end
        lastDecodedEnd = end
        firstSpeechEnd = lastSpeechEnd > end ? lastSpeechEnd : nil
    }

    /// Decodes taking over half the interval three times in a row double it
    /// (up to 3 s); still slower than the interval at the cap stops the
    /// preview for this dictation. Dictation itself is never affected.
    private mutating func adapt(elapsed: Double) {
        if elapsed > interval, interval >= Self.maxInterval {
            snapshot.isPaused = true
            return
        }
        if elapsed > interval / 2 {
            slowStreak += 1
            if slowStreak >= 3 {
                interval = min(Self.maxInterval, interval * 2)
                slowStreak = 0
            }
        } else {
            slowStreak = 0
        }
    }
}

/// Text hygiene for chunk output: whisper.cpp decodes silence and cut-off
/// words into markers (`[BLANK_AUDIO]`, `(music)`) and stray punctuation.
public enum LivePreviewText {
    /// Whisper's stock lines for near-silent audio.
    static let hallucinations: Set<String> = ["thank you.", "thanks for watching!", "thank you for watching.", "you"]

    public static func clean(_ text: String) -> String {
        var result = ""
        var depth = 0
        for character in text {
            switch character {
            case "[", "(":
                depth += 1
            case "]", ")":
                depth = max(0, depth - 1)
            default:
                if depth == 0 { result.append(character) }
            }
        }
        let collapsed = result
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard collapsed.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        if hallucinations.contains(collapsed.lowercased()) { return "" }
        return collapsed
    }

    public static func join(_ lhs: String, _ rhs: String) -> String {
        switch (lhs.isEmpty, rhs.isEmpty) {
        case (true, _): return rhs
        case (_, true): return lhs
        default: return lhs + " " + rhs
        }
    }

    /// How many leading words two decodes share, ignoring case and
    /// punctuation ("Thursday," and "Thursday" agree).
    public static func agreedPrefixCount(_ lhs: [String], _ rhs: [String]) -> Int {
        var count = 0
        for (a, b) in zip(lhs, rhs) {
            guard normalized(a) == normalized(b) else { break }
            count += 1
        }
        return count
    }

    private static func normalized(_ word: String) -> String {
        String(word.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
