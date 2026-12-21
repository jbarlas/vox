import Foundation

/// Applies the Insights and per-app history rules to one finished dictation.
/// Shared by the app and `vox record` so both make the same decisions.
public struct InsightsRecorder: Sendable {
    public let store: InsightsStore
    public let config: InsightsConfig
    /// `recording.silence_timeout_seconds`, stored on each row for WPM.
    public let silenceTimeoutSeconds: Double?

    public init(store: InsightsStore, config: VoxConfig) {
        self.store = store
        self.config = config.insightsSettings
        self.silenceTimeoutSeconds = config.recording.silenceTimeoutSeconds
    }

    /// Whether this dictation's transcript may go into `sessions.json`.
    public func keepsSessionHistory(app: AppRef?) -> Bool {
        config.keepsSessionHistory(for: app?.bundleID)
    }

    /// Appends a stats row unless stats are off or the app is excluded.
    /// Best-effort: a failed write is dropped, never surfaced to a dictation.
    /// Returns the row written, if any.
    @discardableResult
    public func record(result: RecordResult, id: UUID, app: AppRef?, source: InsightsSource?) -> InsightsRow? {
        guard config.recordsStats(for: app?.bundleID) else { return nil }
        let row = InsightsRow(
            id: id,
            result: result,
            app: config.recordsApp ? app : nil,
            source: source,
            silenceTimeoutSeconds: silenceTimeoutSeconds
        )
        do {
            try store.append(row)
            return row
        } catch {
            return nil
        }
    }
}
