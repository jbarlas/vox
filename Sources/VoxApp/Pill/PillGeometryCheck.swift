import AppKit
import VoxKit

/// `--check-pill-geometry`: drives the real `PillController` (never ordered
/// in) to every edge and corner of every connected display and checks the
/// pill, idle, hovered, recording and vertical, stays inside the display's
/// usable area. Exits non-zero on any frame that leaves it.
@MainActor
enum PillGeometryCheck {
    final class NoHost: PillHost {
        func pillStartOrStop() {}
        func pillHide() {}
        func pillOpenVox() {}
        func pillOpenSettings() {}
    }

    static func run() -> Bool {
        var ok = true
        let suite = "ai.vox.pill-geometry.\(ProcessInfo.processInfo.processIdentifier)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = NoHost()
        let spots: [(String, Double, Double)] = [
            ("bottom-left", 0, 0), ("bottom", 0.5, 0), ("bottom-right", 1, 0),
            ("left", 0, 0.5), ("centre", 0.5, 0.5), ("right", 1, 0.5),
            ("top-left", 0, 1), ("top", 0.5, 1), ("top-right", 1, 1),
        ]
        for screen in NSScreen.screens {
            let usable = PillController.usableArea(of: screen)
            for (name, x, y) in spots {
                defaults.set([PillController.key(for: screen): [x, y]], forKey: PillController.positionsKey)
                defaults.set(PillController.key(for: screen), forKey: PillController.displayKey)
                let pill = PillController(host: host, defaults: defaults, ordersFront: false)
                pill.setEnabled(true)
                func check(_ step: String, wait: TimeInterval = 0.05, size expected: CGSize? = nil) {
                    RunLoop.main.run(until: Date().addingTimeInterval(wait))
                    guard let frame = pill.panel?.frame else { ok = false; return print("\(name) \(step): no panel") }
                    let body = frame.insetBy(dx: PillController.shadowPadding, dy: PillController.shadowPadding)
                    if !usable.insetBy(dx: -0.5, dy: -0.5).contains(body) {
                        ok = false
                        print("\(screen.localizedName) \(name) \(step): pill \(body) leaves \(usable)")
                    }
                    if let expected, abs(body.width - expected.width) > 0.5 || abs(body.height - expected.height) > 0.5 {
                        ok = false
                        print("\(screen.localizedName) \(name) \(step): pill is \(body.size), expected \(expected)")
                    }
                }
                // Style A through the real hover timers: the hairline, grown
                // 60 ms after the pointer enters, still grown inside the
                // 400 ms grace, the hairline again after it.
                let vertical = pill.model.vertical
                check("idle", size: PillHairline.size(expanded: false, vertical: vertical))
                pill.sendHover(.pointerEntered)
                check("hover intent", wait: 0.01, size: PillHairline.size(expanded: false, vertical: vertical))
                check("hovered", wait: 0.15, size: PillHairline.size(expanded: true, vertical: vertical))
                pill.sendHover(.pointerExited)
                check("leave grace", wait: 0.15, size: PillHairline.size(expanded: true, vertical: vertical))
                check("unhovered", wait: 0.4, size: PillHairline.size(expanded: false, vertical: vertical))
                pill.send(.began)
                pill.send(.recordingStarted(at: Date()))
                check("recording")
                pill.send(.cancelled)
                check("after")
                // The bubble beside it, short and long (capped, scrolling).
                let bubble = LiveTextBubbleController(ordersFront: false) { pill.anchor() }
                let long = String(repeating: "and then we still need the pricing page and the screenshots ", count: 8)
                for (step, text) in [("short", "Let's move the design review"), ("long", long)] {
                    bubble.send(.began(previewOn: true, showsDelivered: true))
                    bubble.send(.preview(LivePreviewSnapshot(stable: text)))
                    bubble.send(.recordingStopped)
                    bubble.send(.delivered(text: text))
                    // Hovered (Copy and × shown): the pointer over the card.
                    if let frame = bubble.panel?.frame { bubble.simulatePointer(at: NSPoint(x: frame.midX, y: frame.midY)) }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    if let frame = bubble.panel?.frame {
                        let card = frame.insetBy(dx: LiveBubbleCard.shadowRoom, dy: LiveBubbleCard.shadowRoom)
                        if !usable.insetBy(dx: -0.5, dy: -0.5).contains(card) {
                            ok = false
                            print("\(screen.localizedName) \(name) bubble \(step): \(card) leaves \(usable)")
                        }
                        // Sized to its content (once stuck at the panel's first size).
                        if card.width < LiveBubbleLayout.minWidth - 0.5 || card.height < 30 {
                            ok = false
                            print("\(screen.localizedName) \(name) bubble \(step): \(card.size) is not sized to its text")
                        }
                    } else { ok = false; print("\(name) bubble \(step): no panel") }
                    bubble.send(.close)
                }
                pill.setEnabled(false)
            }
        }
        print("pill geometry: \(NSScreen.screens.count) display(s), 9 spots each, pill and bubble: " + (ok ? "OK" : "FAILED"))
        return ok
    }
}
