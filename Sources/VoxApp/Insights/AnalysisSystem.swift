import CoreGraphics
import Darwin
import Foundation
import VoxCore
import VoxKit

// The real system behind `InsightsAnalysisQueue`'s protocols. The queue's
// decisions are unit-tested in VoxKit with fakes; this file only reads the
// Mac's state.

// `MacSystemConditions` (memory, heat, Low Power Mode, idle time) is in
// VoxCore, shared with `vox eval run`.

/// `DispatchSource.makeMemoryPressureSource`, forwarded to the queue so a
/// warning stops a batch at once.
@MainActor
final class MemoryPressureMonitor {
    private let source: DispatchSourceMemoryPressure

    init(onChange: @escaping @MainActor (MemoryPressureLevel) -> Void) {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [source] in
            let event = source.data
            let level: MemoryPressureLevel =
                event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
            MainActor.assumeIsolated { onChange(level) }
        }
        source.resume()
    }

    deinit { source.cancel() }
}

/// `NSBackgroundActivityScheduler`: a repeating, deferrable activity whose
/// exact timing macOS chooses (it waits out battery, heat and heavy use on
/// its own as well). Its block runs on a background queue; the queue's work
/// hops to the main actor.
@MainActor
final class SystemBackgroundActivity: BackgroundActivityScheduling {
    static let identifier = "com.vox.insights.analysis"
    /// A heartbeat, not the main trigger: the queue also wakes itself after
    /// each dictation's quiet period. This catches deferred work later.
    static let interval: TimeInterval = 10 * 60
    static let tolerance: TimeInterval = 5 * 60

    private var scheduler: NSBackgroundActivityScheduler?

    func schedule(_ block: @escaping @MainActor (@escaping @MainActor (Bool) -> Void) -> Void) {
        invalidate()
        let scheduler = NSBackgroundActivityScheduler(identifier: Self.identifier)
        scheduler.repeats = true
        scheduler.interval = Self.interval
        scheduler.tolerance = Self.tolerance
        scheduler.qualityOfService = .utility
        scheduler.schedule { completion in
            Task { @MainActor in
                block { deferred in completion(deferred ? .deferred : .finished) }
            }
        }
        self.scheduler = scheduler
    }

    func invalidate() {
        scheduler?.invalidate()
        scheduler = nil
    }

    var shouldDefer: Bool { scheduler?.shouldDefer ?? false }
}
