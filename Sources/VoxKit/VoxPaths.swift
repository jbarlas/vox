import Foundation

/// Resolves the on-disk locations shared by the CLI and the menu bar app.
///
/// `VOX_HOME` overrides the support directory, which keeps tests (and parallel
/// agent runs) off the real user configuration.
public struct VoxPaths: Sendable {
    public let supportDirectory: URL

    public init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
    }

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let override = environment["VOX_HOME"], !override.isEmpty {
            self.supportDirectory = URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
            return
        }
        #if os(macOS)
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        #else
        let base = URL(
            fileURLWithPath: environment["XDG_CONFIG_HOME"]
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".config").path,
            isDirectory: true
        )
        #endif
        self.supportDirectory = base.appendingPathComponent("Vox", isDirectory: true)
    }

    public var configFile: URL { supportDirectory.appendingPathComponent("config.json") }
    public var modelsDirectory: URL { supportDirectory.appendingPathComponent("models", isDirectory: true) }
    public var sessionsFile: URL { supportDirectory.appendingPathComponent("sessions.json") }
    /// Insights: one compact stats row per dictation, no transcript text.
    public var insightsFile: URL { supportDirectory.appendingPathComponent("insights.jsonl") }
    /// Insights: LLM topic/summary per analysed dictation, plus spot-check marks.
    public var insightsAnalysisFile: URL { supportDirectory.appendingPathComponent("insights-analysis.jsonl") }
    /// Written once the first backfill from `sessions.json` has run, so
    /// "Delete all Insights data" is not undone by the next launch.
    public var insightsBackfillMarker: URL { supportDirectory.appendingPathComponent(".insights-backfilled") }
    /// Kept dictation audio (`output.keep_recordings`), one compressed file
    /// per session history entry, named by its id.
    public var recordingsDirectory: URL { supportDirectory.appendingPathComponent("recordings", isDirectory: true) }
    /// Counts "Delete all recordings" runs; see `RecordingStore.commit`.
    public var recordingsGenerationFile: URL { supportDirectory.appendingPathComponent("recordings.generation") }
    /// Where a `sessions.json` that couldn't be decoded is moved before a new
    /// history is started (`sessions.corrupt-<time>.json`).
    public func corruptSessionsBackup(at date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return supportDirectory.appendingPathComponent("\(Self.corruptSessionsPrefix)\(formatter.string(from: date)).json")
    }
    public static let corruptSessionsPrefix = "sessions.corrupt-"
    public var logFile: URL { supportDirectory.appendingPathComponent("vox.log") }
    public var vocabularyDirectory: URL { supportDirectory.appendingPathComponent("vocab", isDirectory: true) }
    /// Output of `vox vocab seed`; see `CorpusVocabulary`.
    public var corpusVocabularyFile: URL { vocabularyDirectory.appendingPathComponent("corpus.json") }

    /// Sidecar files `FileLock` locks, next to the documents they guard. They
    /// are never read or written — only `flock`ed — so they stay empty.
    public var configLockFile: URL { supportDirectory.appendingPathComponent("config.json.lock") }
    public var sessionsLockFile: URL { supportDirectory.appendingPathComponent("sessions.json.lock") }
    public var corpusVocabularyLockFile: URL { vocabularyDirectory.appendingPathComponent("corpus.json.lock") }
    public var recordingsLockFile: URL { supportDirectory.appendingPathComponent("recordings.lock") }
    public var insightsLockFile: URL { supportDirectory.appendingPathComponent("insights.jsonl.lock") }

    public func modelFile(for model: WhisperModel) -> URL {
        modelsDirectory.appendingPathComponent(model.fileName)
    }

    public func createSupportDirectories() throws {
        for directory in [supportDirectory, modelsDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
