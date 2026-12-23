import XCTest
@testable import VoxKit

final class PillHoverTests: XCTestCase {
    func testHoverGrowsOnlyAfterTheIntentDelay() {
        var machine = PillHoverMachine()
        XCTAssertEqual(machine.state, .collapsed)
        let effect = machine.send(.pointerEntered)
        XCTAssertEqual(machine.state, .pending)
        XCTAssertFalse(machine.state.isExpanded, "no growth before 60 ms")
        guard case .schedule(let after, .intent, let generation) = effect else { return XCTFail("\(effect)") }
        XCTAssertEqual(after, 0.060, accuracy: 0.0001)
        machine.send(.intentElapsed(generation: generation))
        XCTAssertEqual(machine.state, .expanded)
    }

    func testAPointerPassingByNeverGrowsThePill() {
        var machine = PillHoverMachine()
        guard case .schedule(_, .intent, let generation) = machine.send(.pointerEntered) else { return XCTFail() }
        machine.send(.pointerExited)
        XCTAssertEqual(machine.state, .collapsed)
        machine.send(.intentElapsed(generation: generation))
        XCTAssertEqual(machine.state, .collapsed, "a stale intent timer is ignored")
    }

    func testLeavingWaitsTheGraceThenShrinks() {
        var machine = expanded()
        let effect = machine.send(.pointerExited)
        XCTAssertEqual(machine.state, .leaving)
        XCTAssertTrue(machine.state.isExpanded, "still grown during the grace")
        guard case .schedule(let after, .grace, let generation) = effect else { return XCTFail("\(effect)") }
        XCTAssertEqual(after, 0.400, accuracy: 0.0001)
        machine.send(.graceElapsed(generation: generation))
        XCTAssertEqual(machine.state, .collapsed)
    }

    func testComingBackWithinTheGraceKeepsThePillGrown() {
        var machine = expanded()
        guard case .schedule(_, .grace, let generation) = machine.send(.pointerExited) else { return XCTFail() }
        XCTAssertEqual(machine.send(.pointerEntered), .none, "no second intent delay")
        XCTAssertEqual(machine.state, .expanded)
        machine.send(.graceElapsed(generation: generation))
        XCTAssertEqual(machine.state, .expanded, "the old grace timer is ignored")
    }

    func testADictationTakesOverFromAnyStateAndEndsWhereThePointerIs() {
        for start in [collapsedMachine(), pendingMachine(), expanded(), leavingMachine()] {
            var machine = start
            machine.send(.phaseChanged(idle: false))
            XCTAssertEqual(machine.state, .busy)
            // Pointer events while busy only track the pointer.
            machine.send(.pointerExited)
            machine.send(.pointerEntered)
            XCTAssertEqual(machine.state, .busy)
            machine.send(.phaseChanged(idle: true))
            XCTAssertEqual(machine.state, .expanded, "still under the pointer: grown at once")

            var away = start
            away.send(.phaseChanged(idle: false))
            away.send(.pointerExited)
            away.send(.phaseChanged(idle: true))
            XCTAssertEqual(away.state, .collapsed)
        }
    }

    func testTimersFromBeforeADictationAreIgnored() {
        var machine = PillHoverMachine()
        guard case .schedule(_, .intent, let generation) = machine.send(.pointerEntered) else { return XCTFail() }
        machine.send(.phaseChanged(idle: false))
        machine.send(.intentElapsed(generation: generation))
        machine.send(.graceElapsed(generation: generation))
        XCTAssertEqual(machine.state, .busy)
    }

    func testRepeatedPhaseChangesDoNotRestartTimers() {
        var machine = PillHoverMachine()
        machine.send(.phaseChanged(idle: false))
        let generation = machine.generation
        XCTAssertEqual(machine.send(.phaseChanged(idle: false)), .none)
        XCTAssertEqual(machine.generation, generation)
        var idle = PillHoverMachine()
        XCTAssertEqual(idle.send(.phaseChanged(idle: true)), .none)
        XCTAssertEqual(idle.state, .collapsed)
    }

    func testOpacity() {
        XCTAssertEqual(PillProximity.opacity(for: .collapsed, near: false), 0.45)
        XCTAssertEqual(PillProximity.opacity(for: .collapsed, near: true), 0.80)
        XCTAssertEqual(PillProximity.opacity(for: .pending, near: true), 0.80)
        XCTAssertEqual(PillProximity.opacity(for: .expanded, near: false), 1)
        XCTAssertEqual(PillProximity.opacity(for: .leaving, near: false), 1)
        XCTAssertEqual(PillProximity.opacity(for: .busy, near: false), 1)
    }

    func testNearMeansWithin80PointsOfTheCentre() {
        let pill = CGRect(x: 100, y: 100, width: 36, height: 5)
        XCTAssertTrue(PillProximity.isNear(CGPoint(x: pill.midX + 79, y: pill.midY), to: pill))
        XCTAssertFalse(PillProximity.isNear(CGPoint(x: pill.midX + 80, y: pill.midY), to: pill))
        XCTAssertTrue(PillProximity.isNear(CGPoint(x: pill.midX + 50, y: pill.midY + 50), to: pill))
        XCTAssertFalse(PillProximity.isNear(CGPoint(x: pill.midX + 60, y: pill.midY + 60), to: pill))
    }

    func testSizes() {
        XCTAssertEqual(PillHairline.size(expanded: false, vertical: false), CGSize(width: 36, height: 5))
        XCTAssertEqual(PillHairline.size(expanded: true, vertical: false), CGSize(width: 64, height: 22))
        XCTAssertEqual(PillHairline.size(expanded: false, vertical: true), CGSize(width: 5, height: 36))
        XCTAssertEqual(PillHairline.size(expanded: true, vertical: true), CGSize(width: 22, height: 64))
    }

    func testTheLogoWaveKeepsItsDiamond() {
        XCTAssertEqual(LogoWave.envelope, [0.15, 0.29, 0.46, 0.72, 1, 0.72, 0.46, 0.29, 0.15])
        XCTAssertEqual(LogoWave.scales(at: 0.3, animated: false), LogoWave.envelope)
        for step in 0..<24 {
            let t = Double(step) * 0.05
            let scales = LogoWave.scales(at: t)
            XCTAssertEqual(scales.count, 9)
            for (scale, level) in zip(scales, LogoWave.envelope) {
                XCTAssertGreaterThanOrEqual(scale, level * 0.44 - 1e-9)
                XCTAssertLessThanOrEqual(scale, level + 1e-9)
            }
            // The outer bars never outgrow the middle one.
            XCTAssertGreaterThan(scales[4], scales[0])
            XCTAssertGreaterThan(scales[4], scales[8])
            let heights = LogoWave.heights(at: t, height: 16, barWidth: 3)
            XCTAssertTrue(heights.allSatisfy { $0 >= 3 * 1.6 && $0 <= 16 })
        }
        // It breathes with a 1.2 s period.
        XCTAssertEqual(LogoWave.scales(at: 0.25), LogoWave.scales(at: 1.45).map { $0 }, accuracy: 1e-9)
        XCTAssertNotEqual(LogoWave.scales(at: 0.25), LogoWave.scales(at: 0.55))
    }

    func testTheGradientRunsGreenTealToDeepBlue() {
        let stops = LogoWave.gradient
        XCTAssertEqual(stops.first?.location, 0)
        XCTAssertEqual(stops.last?.location, 1)
        XCTAssertEqual(stops.map(\.location), stops.map(\.location).sorted())
        let top = stops.first!.color, bottom = stops.last!.color
        XCTAssertGreaterThan(top.green, top.blue, "green at the top")
        XCTAssertGreaterThan(bottom.blue, bottom.green, "blue at the bottom")
    }

    // MARK: - Helpers

    private func collapsedMachine() -> PillHoverMachine { PillHoverMachine() }

    private func pendingMachine() -> PillHoverMachine {
        var machine = PillHoverMachine()
        machine.send(.pointerEntered)
        return machine
    }

    private func expanded() -> PillHoverMachine {
        var machine = PillHoverMachine()
        guard case .schedule(_, _, let generation) = machine.send(.pointerEntered) else { return machine }
        machine.send(.intentElapsed(generation: generation))
        return machine
    }

    private func leavingMachine() -> PillHoverMachine {
        var machine = expanded()
        machine.send(.pointerExited)
        machine.send(.pointerEntered)
        machine.send(.pointerExited)
        return machine
    }
}

private func XCTAssertEqual(_ a: [Double], _ b: [Double], accuracy: Double, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.count, b.count, file: file, line: line)
    for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: accuracy, file: file, line: line) }
}

final class PointerWatchTests: XCTestCase {
    func testThePillWatchesThePointerOnlyAsTheHairline() {
        XCTAssertTrue(PillProximity.watchesPointer(.collapsed))
        XCTAssertTrue(PillProximity.watchesPointer(.pending))
        XCTAssertFalse(PillProximity.watchesPointer(.expanded))
        XCTAssertFalse(PillProximity.watchesPointer(.leaving))
        XCTAssertFalse(PillProximity.watchesPointer(.busy))
    }

    func testLiveTextIsClickThroughUnlessThePointerIsOverAScrollingCard() {
        let live = LiveBubbleContent.live(LivePreviewSnapshot(stable: "hello there"))
        let frozen = LiveBubbleContent.frozen(LivePreviewSnapshot(stable: "hello there"))
        for content in [live, frozen, .transcribed(text: "hello", smoothing: true)] {
            XCTAssertFalse(BubbleMouse.takesMouse(content: content, scrolls: false, pointerOverCard: true), "short text: always click-through")
            XCTAssertFalse(BubbleMouse.takesMouse(content: content, scrolls: true, pointerOverCard: false), "a click beside or off the card reaches the app")
            XCTAssertTrue(BubbleMouse.takesMouse(content: content, scrolls: true, pointerOverCard: true), "over a scrolling card: it scrolls")
            XCTAssertTrue(BubbleMouse.watchesPointer(content: content, scrolls: true))
            XCTAssertFalse(BubbleMouse.watchesPointer(content: content, scrolls: false))
        }
    }

    func testTheDeliveredBubbleTakesTheMouseOnlyOverItsCard() {
        let delivered = LiveBubbleContent.delivered(text: "done")
        for scrolls in [false, true] {
            XCTAssertTrue(BubbleMouse.takesMouse(content: delivered, scrolls: scrolls, pointerOverCard: true), "Copy, ×, hover to hold")
            XCTAssertFalse(BubbleMouse.takesMouse(content: delivered, scrolls: scrolls, pointerOverCard: false), "the shadow margin passes clicks on")
            XCTAssertTrue(BubbleMouse.watchesPointer(content: delivered, scrolls: scrolls))
        }
        XCTAssertFalse(BubbleMouse.takesMouse(content: .hidden, scrolls: true, pointerOverCard: true))
        XCTAssertFalse(BubbleMouse.watchesPointer(content: .hidden, scrolls: true))
    }
}
