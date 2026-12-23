import Darwin
import Foundation

/// "A dictation is in progress", for processes other than the app: the app
/// writes `VOX_HOME/dictating` (its pid and the start time) when a
/// dictation starts and removes it when it ends, and `vox eval run` checks
/// it before every request, so a manual run from the terminal stops for a
/// dictation just as the app's own does.
///
/// A marker left by an app that crashed is ignored: its pid is gone, or it
/// is older than `staleAfter`.
public struct DictationActivity: Sendable {
    public let paths: VoxPaths
    /// No dictation lasts this long; an older marker is stale.
    public static let staleAfter: TimeInterval = 15 * 60

    public init(paths: VoxPaths) { self.paths = paths }

    var file: URL { paths.supportDirectory.appendingPathComponent("dictating") }

    struct Marker: Codable {
        var pid: Int32
        var startedAt: Date
    }

    public func markStarted(pid: Int32 = ProcessInfo.processInfo.processIdentifier, now: Date = Date()) {
        guard let data = try? VoxJSON.encoder().encode(Marker(pid: pid, startedAt: now)) else { return }
        try? SecureFile.writeAtomically(data, to: file)
    }

    public func markFinished() {
        try? FileManager.default.removeItem(at: file)
    }

    /// Whether a live process says it is dictating now.
    public func isActive(now: Date = Date()) -> Bool {
        guard let data = try? Data(contentsOf: file),
            let marker = try? VoxJSON.decoder().decode(Marker.self, from: data)
        else { return false }
        guard now.timeIntervalSince(marker.startedAt) < Self.staleAfter else { return false }
        return Self.processExists(marker.pid)
    }

    static func processExists(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}
