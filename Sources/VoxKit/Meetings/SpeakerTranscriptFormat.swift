import Foundation

/// The export formats of a speaker transcript.
public enum SpeakerTranscriptFormat: String, CaseIterable, Sendable {
    /// Labeled text: an optional title and date, then one
    /// `[m:ss] Label: text` line per segment.
    case txt
    /// `SpeakerTranscript` as JSON (`docs/speaker-transcript-format.md`).
    case json

    public var fileExtension: String { rawValue }

    public func render(_ transcript: SpeakerTranscript, timeZone: TimeZone = .current) throws -> String {
        switch self {
        case .txt: return SpeakerTranscriptText.render(transcript, timeZone: timeZone)
        case .json: return try VoxJSON.string(transcript, pretty: true) + "\n"
        }
    }
}

public enum SpeakerTranscriptText {
    /// ```
    /// Weekly sync
    /// 2026-12-18 14:05
    ///
    /// [0:00] Speaker 1: Hey, thanks for calling back.
    /// [0:02] Alex: No problem.
    /// ```
    /// The title and date lines are left out when unknown. Notes are never
    /// included: this is the transcript only.
    public static func render(_ transcript: SpeakerTranscript, timeZone: TimeZone = .current) -> String {
        var header: [String] = []
        if let title = transcript.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            header.append(oneLine(title))
        }
        if let startedAt = transcript.startedAt {
            header.append(dateLine(startedAt, timeZone: timeZone))
        }
        let lines = transcript.segments.map { segment in
            "[\(timestamp(segment.startMs))] \(oneLine(transcript.label(for: segment))): \(oneLine(segment.text))"
        }
        let body = lines.joined(separator: "\n")
        return (header.isEmpty ? body : header.joined(separator: "\n") + "\n\n" + body) + "\n"
    }

    /// `0:02`, `12:40`, `1:02:08`.
    public static func timestamp(_ ms: Int) -> String {
        let total = max(0, ms) / 1000
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    static func dateLine(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// A segment is one line: a newline inside a name or text would start a
    /// line a reader takes for a new speaker.
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Naming speakers: `--label 'Speaker 1=Alex'` and the pane's name fields.
public enum SpeakerLabels {
    public struct Assignment: Sendable, Equatable {
        public var speakerID: String
        public var name: String?
    }

    /// Parses `Speaker 1=Alex`, `1=Alex` or `S1=Alex` (an empty name, as in
    /// `Speaker 1=`, clears it).
    public static func parse(_ argument: String) throws -> Assignment {
        guard let equals = argument.firstIndex(of: "=") else {
            throw VoxError.config("Expected SPEAKER=NAME, got '\(argument)'", detail: "For example --label 'Speaker 1=Alex'.")
        }
        let key = argument[..<equals].trimmingCharacters(in: .whitespaces)
        let name = argument[argument.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        guard let id = speakerID(key) else {
            throw VoxError.config("Unknown speaker '\(key)'", detail: "Name a speaker as 'Speaker 1', '1' or 'S1'.")
        }
        return Assignment(speakerID: id, name: name.isEmpty ? nil : name)
    }

    static func speakerID(_ key: String) -> String? {
        let lower = key.lowercased()
        let digits: Substring
        if lower.hasPrefix("speaker") {
            digits = Substring(lower.dropFirst("speaker".count).trimmingCharacters(in: .whitespaces))
        } else if lower.hasPrefix("s") {
            digits = lower.dropFirst()
        } else {
            digits = Substring(lower)
        }
        guard let number = Int(digits), number > 0 else { return nil }
        return "S\(number)"
    }

    /// Applies names; a speaker the transcript doesn't have throws, so a
    /// typo isn't silently ignored.
    public static func apply(_ assignments: [Assignment], to transcript: inout SpeakerTranscript) throws {
        for assignment in assignments {
            guard let index = transcript.speakers.firstIndex(where: { $0.id == assignment.speakerID }) else {
                let known = transcript.speakers.map(\.defaultLabel).joined(separator: ", ")
                throw VoxError.config(
                    "This transcript has no \(SpeakerTranscript.Speaker(id: assignment.speakerID).defaultLabel)",
                    detail: known.isEmpty ? "It has no speakers." : "Its speakers: \(known)."
                )
            }
            transcript.speakers[index].name = assignment.name
        }
    }
}

/// Reading a `--format json` file back.
public enum SpeakerTranscriptFile {
    /// Refuses a version this build doesn't know rather than misreading it.
    public static func read(_ data: Data) throws -> SpeakerTranscript {
        struct Header: Decodable { var version: Int? }
        let header: Header
        do {
            header = try VoxJSON.decoder().decode(Header.self, from: data)
        } catch {
            throw VoxError.config("Not a speaker transcript JSON file", detail: error.localizedDescription)
        }
        guard let version = header.version, version <= SpeakerTranscript.currentVersion, version >= 1 else {
            throw VoxError.config(
                "Unsupported speaker transcript version \(header.version.map(String.init) ?? "(none)")",
                detail: "This Vox reads version \(SpeakerTranscript.currentVersion)."
            )
        }
        do {
            return try VoxJSON.decoder().decode(SpeakerTranscript.self, from: data)
        } catch {
            throw VoxError.config("Not a speaker transcript JSON file", detail: error.localizedDescription)
        }
    }
}
