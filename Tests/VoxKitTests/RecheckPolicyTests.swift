import XCTest

@testable import VoxKit

final class RecheckPolicyTests: XCTestCase {
    typealias P = RecheckPolicy

    /// The whole truth table: every job kind against every combination of
    /// the gate's inputs at and around each threshold.
    func testTruthTable() {
        let powers: [P.Power] = [.ac, .battery(level: 1), .battery(level: 0.5), .battery(level: 0.49), .battery(level: nil)]
        var rows = 0
        for kind in P.JobKind.allCases {
            let budget = P.dailyBudget(for: kind) ?? 1_000
            for dictation in [false, true] {
                for idle in [0.0, 119.9, 120, 3_600] {
                    for power in powers {
                        for lowPower in [false, true] {
                            for thermal in P.ThermalState.allCases {
                                for used in [0, budget - 1, budget, budget + 5] {
                                    let conditions = P.Conditions(
                                        dictationActive: dictation, idleSeconds: idle, power: power,
                                        lowPowerMode: lowPower, thermal: thermal, usedToday: used)
                                    XCTAssertEqual(
                                        P.decide(kind, conditions), expected(kind, conditions), "\(kind) \(conditions)")
                                    rows += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(rows, 3 * 2 * 4 * 5 * 2 * 4 * 4)
    }

    /// An independent statement of §3.2: the holds that apply, first one wins.
    private func expected(_ kind: P.JobKind, _ c: P.Conditions) -> P.Decision {
        var holds: [P.Hold] = []
        if c.dictationActive { holds.append(.dictationActive) }
        if kind != .userDiagnosis {
            let budget = kind == .recheck ? 20 : 10
            if c.usedToday >= budget { holds.append(.dailyBudgetSpent) }
            if !(c.idleSeconds >= 120) { holds.append(.userActive) }
            switch c.power {
            case .ac: break
            case .battery(let level): if !((level ?? 0) >= 0.5) || level == nil { holds.append(.lowBattery) }
            }
            if c.lowPowerMode { holds.append(.lowPowerMode) }
            if c.thermal == .serious || c.thermal == .critical { holds.append(.thermal) }
        }
        return holds.first.map(P.Decision.hold) ?? .run
    }

    func testNamedRows() {
        let ok = P.Conditions()
        XCTAssertEqual(P.decide(.recheck, ok), .run)
        XCTAssertEqual(P.decide(.autoDiagnosis, ok), .run)
        XCTAssertEqual(P.decide(.userDiagnosis, ok), .run)

        // A dictation in any process holds everything, even foreground diagnosis.
        let dictating = P.Conditions(dictationActive: true)
        for kind in P.JobKind.allCases { XCTAssertEqual(P.decide(kind, dictating), .hold(.dictationActive)) }

        // Foreground diagnosis skips the idle and power gate and the budget.
        let worst = P.Conditions(idleSeconds: 0, power: .battery(level: 0.05), lowPowerMode: true, thermal: .critical, usedToday: 99)
        XCTAssertEqual(P.decide(.userDiagnosis, worst), .run)
        XCTAssertEqual(P.decide(.recheck, worst), .hold(.dailyBudgetSpent))

        XCTAssertEqual(P.decide(.recheck, P.Conditions(usedToday: 19)), .run)
        XCTAssertEqual(P.decide(.recheck, P.Conditions(usedToday: 20)), .hold(.dailyBudgetSpent))
        XCTAssertEqual(P.decide(.autoDiagnosis, P.Conditions(usedToday: 9)), .run)
        XCTAssertEqual(P.decide(.autoDiagnosis, P.Conditions(usedToday: 10)), .hold(.dailyBudgetSpent))

        XCTAssertEqual(P.decide(.recheck, P.Conditions(idleSeconds: 119)), .hold(.userActive))
        XCTAssertEqual(P.decide(.recheck, P.Conditions(idleSeconds: 120)), .run)

        XCTAssertEqual(P.decide(.recheck, P.Conditions(power: .battery(level: 0.5))), .run)
        XCTAssertEqual(P.decide(.recheck, P.Conditions(power: .battery(level: 0.49))), .hold(.lowBattery))
        XCTAssertEqual(P.decide(.recheck, P.Conditions(power: .battery(level: nil))), .hold(.lowBattery))

        XCTAssertEqual(P.decide(.recheck, P.Conditions(lowPowerMode: true)), .hold(.lowPowerMode))

        XCTAssertEqual(P.decide(.recheck, P.Conditions(thermal: .fair)), .run)
        XCTAssertEqual(P.decide(.recheck, P.Conditions(thermal: .serious)), .hold(.thermal))
        XCTAssertEqual(P.decide(.recheck, P.Conditions(thermal: .critical)), .hold(.thermal))
    }

    func testBudgets() {
        XCTAssertEqual(P.dailyBudget(for: .recheck), 20)
        XCTAssertEqual(P.dailyBudget(for: .autoDiagnosis), 10)
        XCTAssertNil(P.dailyBudget(for: .userDiagnosis))
    }

    func testNaNIdleTimeFailsClosed() {
        XCTAssertEqual(P.decide(.recheck, P.Conditions(idleSeconds: .nan)), .hold(.userActive))
        XCTAssertEqual(P.decide(.recheck, P.Conditions(power: .battery(level: .nan))), .hold(.lowBattery))
        XCTAssertEqual(P.decide(.userDiagnosis, P.Conditions(idleSeconds: .nan)), .run)
    }
}
