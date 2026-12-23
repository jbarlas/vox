import CoreGraphics
import Darwin
import Foundation
import VoxKit

/// Memory pressure, free memory, thermal state, Low Power Mode and how long
/// the user has been away, read on demand.
public struct MacSystemConditions: SystemConditionsSource {
    public init() {}

    public func current() -> SystemConditions {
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

    /// Free, inactive and purgeable pages: what macOS can hand out without
    /// swapping. Speculative pages are already counted in `free_count`.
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
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)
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

