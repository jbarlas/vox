import Foundation

/// The pure idle-and-power gate for background re-transcription work
/// (TECH-DESIGN §3.2): whether a job may start now. Checked before each job
/// and between variants; the scheduler (PR 3a) reads the machine state and
/// owns the clock, so this stays a truth table.
public enum RecheckPolicy {
    public enum JobKind: Sendable, Equatable, CaseIterable {
        /// A §5.5 re-check of a vocabulary candidate. Gated, ≤ 20 a day.
        case recheck
        /// A diagnosis of a flagged dictation the scheduler started. Gated, ≤ 10 a day.
        case autoDiagnosis
        /// `vox issues diagnose`: foreground and user-requested. Skips the
        /// idle and power gate and the budget, but still waits for a dictation.
        case userDiagnosis
    }

    /// Mirrors `ProcessInfo.ThermalState`, which VoxKit can't import on Linux.
    public enum ThermalState: Sendable, Equatable, CaseIterable {
        case nominal, fair, serious, critical
    }

    public enum Power: Sendable, Equatable {
        case ac
        /// On battery, with the charge from 0 to 1, or nil when unknown.
        case battery(level: Double?)
    }

    public struct Conditions: Sendable, Equatable {
        /// Another process (or this one) holds `VOX_HOME/dictation.active`.
        public var dictationActive: Bool
        /// Seconds since the last user input. NaN fails closed.
        public var idleSeconds: Double
        public var power: Power
        public var lowPowerMode: Bool
        public var thermal: ThermalState
        /// Jobs of this kind started today, **not** counting the one being
        /// checked. Between a job's variants, pass the count from before the
        /// job began, so a job never blocks itself at its last slot.
        public var usedToday: Int

        public init(
            dictationActive: Bool = false, idleSeconds: Double = 600, power: Power = .ac,
            lowPowerMode: Bool = false, thermal: ThermalState = .nominal, usedToday: Int = 0
        ) {
            self.dictationActive = dictationActive
            self.idleSeconds = idleSeconds
            self.power = power
            self.lowPowerMode = lowPowerMode
            self.thermal = thermal
            self.usedToday = usedToday
        }
    }

    /// Why a job may not start, in the order checked.
    public enum Hold: Sendable, Equatable {
        case dictationActive
        case dailyBudgetSpent
        case userActive
        case lowBattery
        case lowPowerMode
        case thermal
    }

    public enum Decision: Sendable, Equatable {
        case run
        case hold(Hold)
    }

    public static let minimumIdleSeconds: Double = 120
    public static let minimumBatteryLevel = 0.5
    public static let dailyRechecks = 20
    public static let dailyAutoDiagnoses = 10

    public static func dailyBudget(for kind: JobKind) -> Int? {
        switch kind {
        case .recheck: return dailyRechecks
        case .autoDiagnosis: return dailyAutoDiagnoses
        case .userDiagnosis: return nil
        }
    }

    public static func decide(_ kind: JobKind, _ conditions: Conditions) -> Decision {
        // A dictation always wins, even over foreground diagnosis.
        if conditions.dictationActive { return .hold(.dictationActive) }
        guard kind != .userDiagnosis else { return .run }
        if let budget = dailyBudget(for: kind), conditions.usedToday >= budget { return .hold(.dailyBudgetSpent) }
        if !(conditions.idleSeconds >= minimumIdleSeconds) { return .hold(.userActive) }
        if case .battery(let level) = conditions.power {
            // An unknown charge on battery fails closed.
            guard let level, level >= minimumBatteryLevel else { return .hold(.lowBattery) }
        }
        if conditions.lowPowerMode { return .hold(.lowPowerMode) }
        switch conditions.thermal {
        case .nominal, .fair: return .run
        case .serious, .critical: return .hold(.thermal)
        }
    }
}
