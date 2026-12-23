import Foundation

/// Where the vocabulary-suggestions, corrections and issues data lives
/// (TECH-DESIGN §4.3). Directories are created 0700 and files written with
/// `SecureFile` at 0600. Lock files sit next to what they guard and are never
/// deleted, not even by `PrivateDataEraser`: removing a lock file another
/// process holds would let the next locker lock a new inode uncontended.
public struct PrivateDataFiles: Sendable {
    public let paths: VoxPaths

    public init(paths: VoxPaths) {
        self.paths = paths
    }

    public static let lockSuffix = ".lock"

    private var home: URL { paths.supportDirectory }
    public var vocabDirectory: URL { paths.vocabularyDirectory }

    // Erase generations (FR-7.3, review R2-B1): one counter per scope.
    public func eraseGenerationFile(_ scope: EraseScope) -> URL {
        home.appendingPathComponent("erase.\(scope.rawValue)")
    }
    public var eraseLockFile: URL { home.appendingPathComponent("erase.lock") }

    // Vocabulary stores
    public var suggestionsFile: URL { vocabDirectory.appendingPathComponent("suggestions.json") }
    public var suggestionsLockFile: URL { vocabDirectory.appendingPathComponent("suggestions.lock") }
    public var rulesFile: URL { vocabDirectory.appendingPathComponent("rules.json") }
    public var rulesLockFile: URL { vocabDirectory.appendingPathComponent("rules.lock") }
    public var ruleStatsFile: URL { vocabDirectory.appendingPathComponent("rule-stats.json") }
    public var ruleStatsLockFile: URL { vocabDirectory.appendingPathComponent("rule-stats.lock") }
    public var decisionsLog: URL { vocabDirectory.appendingPathComponent("decisions.jsonl") }
    public var decisionsLockFile: URL { vocabDirectory.appendingPathComponent("decisions.lock") }
    public var correctionsLog: URL { vocabDirectory.appendingPathComponent("corrections.jsonl") }
    public var correctionsLockFile: URL { vocabDirectory.appendingPathComponent("corrections.lock") }

    // Issues (flag and diagnose)
    public var issuesDirectory: URL { home.appendingPathComponent("issues", isDirectory: true) }
    public var issuesFile: URL { issuesDirectory.appendingPathComponent("issues.json") }
    public var issuesLockFile: URL { issuesDirectory.appendingPathComponent("issues.lock") }
    public var issuesAudioDirectory: URL { issuesDirectory.appendingPathComponent("audio", isDirectory: true) }

    // Evaluation: the gold corpus of ideal outputs (`GoldStore`).
    public var evalsDirectory: URL { home.appendingPathComponent("evals", isDirectory: true) }
    public var goldFile: URL { evalsDirectory.appendingPathComponent("gold.json") }
    public var goldLockFile: URL { evalsDirectory.appendingPathComponent("gold.lock") }
    public var goldLog: URL { evalsDirectory.appendingPathComponent("gold-log.jsonl") }
    public var goldLogLockFile: URL { evalsDirectory.appendingPathComponent("gold-log.lock") }
}

extension VoxPaths {
    /// The private-data store layout (`StoreKit`).
    public var privateData: PrivateDataFiles { PrivateDataFiles(paths: self) }
}
