import CoreGraphics
import Darwin
import Foundation
import VoxKit

// The real system behind `InsightsAnalysisQueue`'s protocols. The queue's
// decisions are unit-tested in VoxKit with fakes; this file only reads the
// Mac's state.

/// Memory pressure, free memory, thermal state, Low Power Mode and how long
/// the user has been away, read on demand.
struct MacSystemConditions: SystemConditionsSource {
    func current() -> SystemConditions {
        SystemConditions(
            memoryPressure: Self.memoryPressure(),
            availableMemoryBytes: Self.availableMemory(),
            thermal: Self.thermal(ProcessInfo.processInfo.thermalState),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            userIdleSeconds: Self.userIdleSeconds()
        )
    }

    /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warn, 4 critical.
    static func memoryPressure() -> MemoryPressureLevel {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        switch level {
        case 4: return .critical
        case 2: return .warning
        default: return .normal
        }
    }

    /// Free, inactive, purgeable and speculative pages: what macOS can hand
    /// out without swapping.
    static func availableMemory() -> UInt64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
            + UInt64(stats.purgeable_count) + UInt64(stats.speculative_count)
        return pages * UInt64(pageSize)
    }

    static func thermal(_ state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .serious
        }
    }

    /// Needs no permission: it reads the time of the last input event only.
    static func userIdleSeconds() -> TimeInterval? {
        guard let anyInput = CGEventType(rawValue: ~0) else { return nil }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }
}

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
