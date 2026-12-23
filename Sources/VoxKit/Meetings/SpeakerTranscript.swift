import Foundation

/// A meeting's transcript, split into speaker turns: what
/// `MeetingTranscriber` produces, what the Meetings pane shows, and the
/// documented `--format json` export (`docs/speaker-transcript-format.md`).
///
/// Versioned: a reader checks `version` and refuses one it doesn't know.
/// A field added later must be `Optional` so older files still decode.
public struct SpeakerTranscript: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// Shown above the transcript; defaults to the audio file's name.
    public var title: String?
    /// When the meeting started, if known (the file's creation date for an
    /// imported recording).
    public var startedAt: Date?
    public var durationMs: Int
    /// The audio file's name (never its full path: exports leave the Mac).
    public var sourceFile: String?
    public var language: String?
    public var engine: Engine
    public var speakers: [Speaker]
    public var segments: [Segment]
    /// Set when diarization failed and every segment fell back to one
    /// speaker: the transcript itself is still good.
    public var diarizationError: String?
    /// "Meeting notes": an optional LLM summary, kept apart from the
    /// transcript. Never part of the labeled-text export.
    public var notes: MeetingNotes?

    public struct Engine: Codable, Sendable, Equatable {
        /// "whisper.cpp".
        public var transcriber: String
        /// Whisper model id, e.g. "large-v3-turbo".
        public var model: String?
        /// Diarizer backend name (`Diarizer.name`), e.g. "fluidaudio" or "none".
        public var diarizer: String

        public init(transcriber: String = "whisper.cpp", model: String?, diarizer: String) {
            self.transcriber = transcriber
            self.model = model
            self.diarizer = diarizer
        }
    }

    public struct Speaker: Codable, Sendable, Equatable, Identifiable {
        /// Stable within the transcript: "S1", "S2", … in order of first speech.
        public var id: String
        /// A name the user gave ("Alex"); `nil` shows the default label.
        public var name: String?

        public init(id: String, name: String? = nil) {
            self.id = id
            self.name = name
        }

        /// 1 for "S1". `nil` for an id that isn't in that shape.
        public var number: Int? {
            guard id.hasPrefix("S") else { return nil }
            return Int(id.dropFirst())
        }

        /// "Speaker 1" — what an unnamed speaker is called.
        public var defaultLabel: String {
            number.map { "Speaker \($0)" } ?? id
        }

        /// The name if one is set, otherwise "Speaker N".
        public var label: String {
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? defaultLabel : trimmed
        }
    }

    public struct Segment: Codable, Sendable, Equatable {
        /// A `Speaker.id`.
        public var speaker: String
        public var startMs: Int
        public var endMs: Int
        public var text: String

        public init(speaker: String, startMs: Int, endMs: Int, text: String) {
            self.speaker = speaker
            self.startMs = startMs
            self.endMs = endMs
            self.text = text
        }
    }

    public init(
        version: Int = SpeakerTranscript.currentVersion,
        title: String? = nil,
        startedAt: Date? = nil,
        durationMs: Int,
        sourceFile: String? = nil,
        language: String? = nil,
        engine: Engine,
        speakers: [Speaker],
        segments: [Segment],
        diarizationError: String? = nil,
        notes: MeetingNotes? = nil
    ) {
        self.version = version
        self.title = title
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.sourceFile = sourceFile
        self.language = language
        self.engine = engine
        self.speakers = speakers
        self.segments = segments
        self.diarizationError = diarizationError
        self.notes = notes
    }

    public func speaker(_ id: String) -> Speaker? {
        speakers.first { $0.id == id }
    }

    /// The label a segment is shown under.
    public func label(for segment: Segment) -> String {
        speaker(segment.speaker)?.label ?? segment.speaker
    }

    /// Share of all spoken time per speaker id, 0...1 (talk share).
    public var talkShare: [String: Double] {
        var totals: [String: Int] = [:]
        for segment in segments {
            totals[segment.speaker, default: 0] += max(0, segment.endMs - segment.startMs)
        }
        let all = totals.values.reduce(0, +)
        guard all > 0 else { return [:] }
        return totals.mapValues { Double($0) / Double(all) }
    }

    /// The index of the segment playing at `ms`: the last one that has
    /// started. `nil` before the first.
    public func segmentIndex(at ms: Int) -> Int? {
        segments.lastIndex { $0.startMs <= ms }
    }
}

/// An LLM summary of a meeting ("Meeting notes" mode).
public struct MeetingNotes: Codable, Sendable, Equatable {
    public var text: String
    /// The mode that wrote it.
    public var mode: String
    public var llmModel: String?
    public var createdAt: Date
    /// Each speaker's label when the notes were written (the notes use
    /// them), so a later rename can say the notes are out of date.
    public var speakerLabels: [String: String]?

    public init(text: String, mode: String, llmModel: String?, createdAt: Date, speakerLabels: [String: String]? = nil) {
        self.text = text
        self.mode = mode
        self.llmModel = llmModel
        self.createdAt = createdAt
        self.speakerLabels = speakerLabels
    }

    /// Whether a speaker was renamed since these notes were written.
    public func isStale(for transcript: SpeakerTranscript) -> Bool {
        guard let speakerLabels else { return false }
        return transcript.speakers.contains { speaker in
            speakerLabels[speaker.id].map { $0 != speaker.label } ?? false
        }
    }
}
