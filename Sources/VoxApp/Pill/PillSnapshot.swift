import AppKit
import SwiftUI
import VoxKit

/// Offscreen renders and checks for the Vox pill and its text bubble, used
/// by `scripts/render-insights-snapshots.sh`:
///
///     VOX_HOME=<scratch> VoxApp --render-pill <out-dir>
///     VOX_HOME=<scratch> VoxApp --check-pill-presence
///
/// Nothing is shown: the real views are laid out with the real placement
/// geometry on a synthetic desktop (a 720×405 "display") and drawn with
/// `cacheDisplay`. The check drives the real `PillController` and
/// `LiveTextBubbleController` — their panels never ordered in — through
/// every state with a recording host. Synthetic text only.
@MainActor
enum PillSnapshot {
    static func runIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        let render = arguments.firstIndex(of: "--render-pill")
        let check = arguments.contains("--check-pill-presence")
        let geometry = arguments.contains("--check-pill-geometry")
        guard render != nil || check || geometry else { return false }
        guard let home = ProcessInfo.processInfo.environment["VOX_HOME"], !home.isEmpty else {
            FileHandle.standardError.write(Data("error: set VOX_HOME to a scratch directory\n".utf8))
            exit(2)
        }
        _ = home
        _ = NSApplication.shared
        if check { exit(checkPresence() ? 0 : 1) }
        if geometry { exit(PillGeometryCheck.run() ? 0 : 1) }
        if let render {
            let output = URL(fileURLWithPath: arguments.count > render + 1 ? arguments[render + 1] : ".")
            try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            renderAll(to: output)
        }
        exit(0)
    }

    // MARK: - Scenes

    static let display = CGSize(width: 720, height: 405)
    /// The display's visible frame: a menu bar's height off the top, a Dock's
    /// off the bottom.
    static let visible = CGRect(x: 0, y: 40, width: 720, height: 405 - 40 - 24)

    static let sentence = "Let's move the design review to Thursday afternoon and send"
    static let long = "Okay so for the launch checklist we still need the copy review, the pricing page and the screenshots, and then let's move the design review to Thursday afternoon and send"
    static let final = "Let's move the design review to Thursday afternoon and send the draft to the team."
    static let smoothed = "Let's move the design review to Thursday afternoon, and send the draft to the team before then."

    static func live(_ text: String, stableWords: Int) -> LivePreviewSnapshot {
        let words = text.split(separator: " ")
        return LivePreviewSnapshot(
            stable: words.prefix(stableWords).joined(separator: " "),
            volatile: words.dropFirst(stableWords).joined(separator: " ")
        )
    }

    struct Scene {
        enum Where { case bottom, top, right, left }
        var name: String
        var caption: String
        var detail: String
        var spot: Where = .bottom
        var phase: HUDPhase = .hidden
        /// Seconds since recording began, resolved when drawn (renders are slow).
        var elapsed: TimeInterval = 7
        var locked = false
        var hovered = false
        /// The pointer within 80 pt: the hairline at 80% instead of 45%.
        var near = false
        var bubble: LiveBubbleContent = .hidden
        var bubbleHovered = false
        /// The capsule HUD instead of the pill (pill off).
        var capsuleHUD = false
    }

    static func scenes() -> (pill: [Scene], afterPaste: [Scene]) {
        // Placeholder date: `SceneView` re-bases it on `elapsed` when drawn.
        let since = Date.distantPast
        let frozen = { () -> LivePreviewSnapshot in var s = live(sentence, stableWords: 7); s.isFrozen = true; return s }()
        let pill: [Scene] = [
            Scene(name: "1-idle", caption: "Idle", detail: "36×5 pt glass hairline, 45%"),
            Scene(name: "1b-near", caption: "Pointer near", detail: "within 80 pt: 80%", near: true),
            Scene(name: "2-hover", caption: "Hover", detail: "64×22 pt, the logo's nine bars", hovered: true),
            Scene(name: "3-recording", caption: "Recording", detail: "the HUD capsule, logo-style wave", phase: .recording(since: since)),
            Scene(name: "4-live-bottom", caption: "Live text · bottom", detail: "bubble above, raw text dimmed",
                  phase: .recording(since: since), bubble: .live(live(sentence, stableWords: 7))),
            Scene(name: "5-live-top", caption: "Live text · top", detail: "bubble below", spot: .top,
                  phase: .recording(since: since), bubble: .live(live(sentence, stableWords: 7))),
            Scene(name: "6-side-idle", caption: "Side · idle", detail: "vertical hairline, 5×36 pt", spot: .right, near: true),
            Scene(name: "7-side-hover", caption: "Side · hover", detail: "22×64 pt, the bars turned", spot: .right, hovered: true),
            Scene(name: "8-side-live", caption: "Side · live text", detail: "vertical waveform, bubble beside", spot: .right,
                  phase: .recording(since: since), bubble: .live(live(sentence, stableWords: 7))),
            Scene(name: "9-long-partial", caption: "Long partial", detail: "capped at 3 lines; scrolls, following the newest words",
                  phase: .recording(since: since), elapsed: 16, bubble: .live(live(long, stableWords: 24))),
            Scene(name: "10-transcribing", caption: "Transcribing", detail: "bubble frozen, no cursor",
                  phase: .transcribing, bubble: .frozen(frozen)),
            Scene(name: "11-final-raw", caption: "Final text", detail: "crossfades in, solid",
                  phase: .transcribing, bubble: .transcribed(text: final, smoothing: false)),
            Scene(name: "12-smoothing", caption: "Smoothing", detail: "\"Smoothing…\" over the raw final",
                  phase: .refining(mode: "Smooth", model: "phi4-mini", since: Date().addingTimeInterval(-1.2)),
                  bubble: .transcribed(text: final, smoothing: true)),
            Scene(name: "13-done", caption: "Done", detail: "cleaned text, held 3 s",
                  phase: .succeeded(HUDOutcome(title: "Pasted", detail: "Refined with Smooth · 1.4s")), bubble: .delivered(text: smoothed)),
            Scene(name: "14-done-preview-off", caption: "Done · preview off", detail: "today's Pasted",
                  phase: .succeeded(HUDOutcome(title: "Pasted"))),
            Scene(name: "15-llm-failed", caption: "LLM failed", detail: "raw text pasted instead",
                  phase: .failed(HUDFailure(title: "LLM unreachable", fallbackNote: "Raw transcript pasted instead")),
                  bubble: .delivered(text: final)),
            Scene(name: "16-side-transcribing", caption: "Side · transcribing", detail: "spinner disc", spot: .right,
                  phase: .transcribing, bubble: .frozen(frozen)),
            Scene(name: "17-capsule-hud", caption: "Pill off", detail: "bubble under today's capsule HUD", spot: .top,
                  phase: .recording(since: since), bubble: .live(live(sentence, stableWords: 7)), capsuleHUD: true),
        ]
        let afterPaste: [Scene] = [
            Scene(name: "1-pasted", caption: "Pasted", detail: "just the text; fades after 3 s", bubble: .delivered(text: final)),
            Scene(name: "2-hover", caption: "Hover", detail: "holds; Copy and a quiet ×", bubble: .delivered(text: final), bubbleHovered: true),
            Scene(name: "3-side", caption: "Side edge", detail: "beside the vertical pill", spot: .left, bubble: .delivered(text: final)),
            Scene(name: "4-top", caption: "Top edge", detail: "below the pill", spot: .top, bubble: .delivered(text: smoothed)),
        ]
        return (pill, afterPaste)
    }

    /// The pill's (unpadded) rect and edge for a scene, in display coordinates.
    static func layout(_ scene: Scene, pillSize: CGSize) -> (pill: CGRect, edge: PillPlacement.Edge) {
        let position: PillPlacement.Position
        switch scene.spot {
        case .bottom: position = .bottomCenter
        case .top: position = PillPlacement.Position(x: 0.5, y: 1)
        case .right: position = PillPlacement.Position(x: 1, y: 0.5)
        case .left: position = PillPlacement.Position(x: 0, y: 0.45)
        }
        let pill = position.frame(size: pillSize, in: visible)
        return (pill, PillPlacement.nearestEdge(of: pill, in: visible))
    }

    static func measure<V: View>(_ view: V) -> CGSize {
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    static func meter() -> MeterBox {
        let box = MeterBox()
        var t = 0.0
        for _ in 0..<160 {
            let envelope = max(0, sin(t * 5.3)) * 0.7 + max(0, sin(t * 1.7)) * 0.3
            box.meter.ingest(db: -58 + 52 * envelope)
            box.meter.advance(by: 1.0 / 24)
            t += 1.0 / 24
        }
        // The render's own frames must not let the level decay to silence.
        box.meter.hold = 3600
        return box
    }

    struct SceneView: View {
        let scene: Scene

        var body: some View {
            let model = PillModel()
            var scene = scene
            if case .recording = scene.phase { scene.phase = .recording(since: Date().addingTimeInterval(-scene.elapsed)) }
            if case .refining(let mode, let llm, _) = scene.phase {
                scene.phase = .refining(mode: mode, model: llm, since: Date().addingTimeInterval(-1.2))
            }
            model.phase = scene.phase
            model.locked = scene.locked
            model.hovered = scene.hovered
            model.near = scene.near
            model.vertical = scene.spot == .left || scene.spot == .right
            let meter = PillSnapshot.meter()
            let pillView: AnyView = scene.capsuleHUD
                ? AnyView(HUDCapsule(phase: scene.phase, meter: meter, locked: scene.locked).padding(PillController.shadowPadding))
                : AnyView(PillRootView(model: model.withMeter(meter)))
            let outer = PillSnapshot.measure(pillView)
            let inner = CGSize(width: outer.width - 2 * PillController.shadowPadding, height: outer.height - 2 * PillController.shadowPadding)
            let placed = PillSnapshot.layout(scene, pillSize: inner)
            let pillFrame = scene.capsuleHUD
                ? CGRect(x: visible.midX - inner.width / 2, y: visible.maxY - 18 - inner.height, width: inner.width, height: inner.height)
                : placed.pill
            let edge = scene.capsuleHUD ? PillPlacement.Edge.top : placed.edge
            let width = LiveBubbleLayout.width(for: scene.bubble, edge: edge)
            let viewport = LiveBubbleLayout.viewport(
                for: scene.bubble, width: width, hovered: scene.bubbleHovered, pill: pillFrame, edge: edge, in: visible
            )
            let card = LiveBubbleCard(content: scene.bubble, edge: edge, width: width, viewport: viewport, hovered: scene.bubbleHovered).fixedSize()
            let cardOuter = PillSnapshot.measure(card)
            let room = LiveBubbleCard.shadowRoom
            let bubbleFrame = BubblePlacement.frame(
                size: CGSize(width: cardOuter.width - 2 * room, height: cardOuter.height - 2 * room),
                pill: pillFrame, edge: edge, in: visible
            ).insetBy(dx: -room, dy: -room)
            return ZStack(alignment: .topLeading) {
                Wallpaper()
                FakeAppWindow()
                    .frame(width: 330, height: 150)
                    .position(x: 230, y: 125)
                if scene.bubble.isVisible {
                    card.position(x: bubbleFrame.midX, y: display.height - bubbleFrame.midY)
                }
                pillView.position(x: pillFrame.midX, y: display.height - pillFrame.midY)
            }
            .frame(width: display.width, height: display.height)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    /// The synthetic desktop (`InsightsSnapshot`'s stand-in colours).
    struct Wallpaper: View {
        @Environment(\.colorScheme) private var scheme
        var body: some View {
            let dark = scheme == .dark
            LinearGradient(
                colors: dark
                    ? [Color(red: 0.20, green: 0.12, blue: 0.45), Color(red: 0.42, green: 0.14, blue: 0.48), Color(red: 0.10, green: 0.16, blue: 0.42)]
                    : [Color(red: 0.62, green: 0.62, blue: 0.96), Color(red: 0.94, green: 0.72, blue: 0.86), Color(red: 0.96, green: 0.78, blue: 0.80)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        }
    }

    /// A plain note window, so the pill has something to sit over.
    struct FakeAppWindow: View {
        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0.opacity(0.8)).frame(width: 9, height: 9) }
                    Spacer()
                    Text("Weekly sync — notes").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                }
                Text("Agenda").font(.system(size: 12, weight: .bold))
                Text("• Launch checklist status").font(.system(size: 11))
                Text("• |").font(.system(size: 11))
                Spacer()
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: .textBackgroundColor)).shadow(radius: 6, y: 2))
        }
    }

    struct Sheet: View {
        let title: String
        let subtitle: String
        let scenes: [Scene]

        var body: some View {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 26, weight: .bold))
                    Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(display.width), spacing: 22), count: 4), alignment: .leading, spacing: 22) {
                    ForEach(Array(scenes.enumerated()), id: \.offset) { index, scene in
                        VStack(alignment: .leading, spacing: 6) {
                            (Text("\(index + 1) \(scene.caption)  ").font(.system(size: 13, weight: .bold))
                                + Text(scene.detail).font(.system(size: 12)).foregroundColor(.secondary))
                            SceneView(scene: scene)
                        }
                    }
                }
            }
            .padding(28)
        }
    }

    static func renderAll(to output: URL) {
        VoxTheme.offscreenRender = true
        defer { VoxTheme.offscreenRender = false }
        let (pill, afterPaste) = scenes()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for (prefix, list) in [("pill", pill), ("after-paste", afterPaste)] {
                for scene in list {
                    let url = output.appendingPathComponent("\(prefix)-\(scene.name)-\(scheme).png")
                    InsightsSnapshot.render(SceneView(scene: scene), size: display, appearance: appearance, to: url, desktop: true)
                    print(url.path)
                }
            }
            let sheets: [(String, String, String, [Scene])] = [
                ("sheet-pill", "Vox pill and live text (built)", "The real views and placement geometry, offscreen. Synthetic text. Real glass and blur only draw on screen.", pill),
                ("sheet-after-paste", "After the paste (built, read-only)", "The pasted text for 3 s, held while hovered; Copy and × on hover.", afterPaste),
            ]
            for (name, title, subtitle, list) in sheets {
                let rows = CGFloat((list.count + 3) / 4)
                let size = CGSize(width: 28 * 2 + 4 * display.width + 3 * 22, height: 28 * 2 + 60 + rows * (display.height + 26) + (rows - 1) * 22 + 18)
                let url = output.appendingPathComponent("\(name)-\(scheme).png")
                InsightsSnapshot.render(Sheet(title: title, subtitle: subtitle, scenes: list), size: size, appearance: appearance, to: url)
                print(url.path)
            }
        }
    }

    // MARK: - Presence check

    /// Fails on any activation, key-window or policy change, on panel flags
    /// that would let the pill or bubble take focus, and on actions that
    /// don't reach the host. Prints each failure.
    static func checkPresence() -> Bool {
        final class RecordingHost: PillHost {
            var calls: [String] = []
            func pillStartOrStop() { calls.append("start/stop") }
            func pillHide() { calls.append("hide") }
            func pillOpenVox() { calls.append("open vox") }
            func pillOpenSettings() { calls.append("settings") }
        }
        var ok = true
        func expect(_ condition: Bool, _ step: String) {
            if !condition { ok = false; print("\(step): failed") }
        }
        let wasActive = NSApp.isActive
        let policy = NSApp.activationPolicy()
        func expectNoActivation(_ step: String, _ panels: [NSPanel?]) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            expect(NSApp.isActive == wasActive, "\(step): Vox's activation changed")
            expect(NSApp.activationPolicy() == policy, "\(step): activation policy changed")
            for panel in panels.compactMap({ $0 }) {
                expect(!panel.isKeyWindow && !panel.isMainWindow, "\(step): a panel became key or main")
                expect(!panel.isVisible, "\(step): a panel was ordered in (offscreen check)")
            }
            expect(NSApp.keyWindow == nil, "\(step): a key window appeared")
        }
        func expectFlags(_ panel: NSPanel?, _ name: String) {
            guard let panel else { return expect(false, "\(name) panel created") }
            expect(panel.styleMask.contains(.nonactivatingPanel) && panel.styleMask.contains(.borderless), "\(name): non-activating borderless")
            expect(!panel.canBecomeKey && !panel.canBecomeMain, "\(name): can't become key or main")
            expect(panel.level == .statusBar, "\(name): status-bar level")
            expect(
                panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]),
                "\(name): every Space, full screen, out of Mission Control and ⌘`"
            )
            expect(!panel.hidesOnDeactivate, "\(name): stays when Vox isn't active")
            expect(panel.contentView?.acceptsFirstMouse(for: nil) == true, "\(name): acts on the first click")
        }

        let suite = "ai.vox.pill-check.\(ProcessInfo.processInfo.processIdentifier)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = RecordingHost()
        let pill = PillController(host: host, defaults: defaults, ordersFront: false)
        // Exercise the real pointer watcher (mouse-moved monitors) too.
        pill.watchesPointerInChecks = true
        expect(!PointerWatcher.shared.isRunning, "pointer watcher off before the pill is on")
        pill.setEnabled(true)
        expect(PointerWatcher.shared.isRunning, "pill shown (hairline): pointer watched, for the 80 pt brightening")
        expectFlags(pill.panel, "pill")
        expect(pill.panel?.ignoresMouseEvents == false, "pill: clickable (not click-through)")
        expectNoActivation("pill shown", [pill.panel])

        let anchorRect = CGRect(x: 600, y: 90, width: 280, height: 44)
        let bubble = LiveTextBubbleController(ordersFront: false) { (anchorRect, .bottom, CGRect(x: 0, y: 80, width: 1440, height: 800)) }
        bubble.watchesPointerInChecks = true
        func pointer(_ where: String) {
            guard let frame = bubble.panel?.frame else { return expect(false, "no bubble panel") }
            let room = LiveBubbleCard.shadowRoom
            switch `where` {
            case "card": bubble.simulatePointer(at: NSPoint(x: frame.midX, y: frame.midY))
            case "margin": bubble.simulatePointer(at: NSPoint(x: frame.minX + room / 2, y: frame.midY))
            default: bubble.simulatePointer(at: NSPoint(x: frame.maxX + 40, y: frame.midY))
            }
        }

        // Every HUD phase, with the bubble alongside.
        let steps: [(String, () -> Void)] = [
            ("hover", { pill.model.hovered = true }),
            ("unhover", { pill.model.hovered = false }),
            ("began", { pill.begin(); bubble.send(.began(previewOn: true, showsDelivered: true)) }),
            ("recording", { pill.send(.recordingStarted(at: Date())) }),
            ("live text", { bubble.send(.preview(live(sentence, stableWords: 4))) }),
            ("long live text", { bubble.send(.preview(live(long + " " + long, stableWords: 30))) }),
            ("live text again", { bubble.send(.preview(live(sentence, stableWords: 4))) }),
            ("locked", { pill.send(.recordingLocked) }),
            ("vertical", { pill.model.vertical = true }),
            ("horizontal", { pill.model.vertical = false }),
            ("transcribing", { pill.send(.transcriptionStarted); bubble.send(.recordingStopped) }),
            ("transcribed", { bubble.send(.transcribed(final)) }),
            ("smoothing", {
                pill.send(.llmRequestStarted(mode: "Smooth", model: "local", at: Date()))
                bubble.send(.smoothingStarted)
            }),
            ("delivered", {
                pill.send(.delivered(Delivery(destination: .autoPaste, transcriptIsEmpty: false, mode: "Smooth", usedLLM: true, modeElapsed: 1)))
                bubble.send(.delivered(text: smoothed))
            }),
            ("bubble hover", { pointer("card") }),
            ("bubble unhover", { pointer("away") }),
            ("failed", {
                pill.begin()
                pill.send(.failed(VoxError(code: .microphone, message: "Could not start the audio engine")))
                bubble.send(.ended)
            }),
            ("cancelled", { pill.begin(); pill.send(.cancelled) }),
        ]
        for (name, step) in steps {
            step()
            expectNoActivation(name, [pill.panel, bubble.panel])
            if name == "live text" || name == "transcribing" || name == "smoothing" {
                expect(bubble.panel?.ignoresMouseEvents == true, "\(name): live text is click-through")
            }
            if name == "long live text" {
                expect(bubble.model.viewport.scrolls, "long live text: capped, and scrolls")
                expect(bubble.model.viewport.height <= LiveBubbleLayout.lineHeight * CGFloat(BubblePlacement.maxLines(for: .bottom)), "long live text: height capped")
                // Click-through, so a click meant for the app beneath gets
                // there; it takes the mouse (to scroll) only with the
                // pointer over the card, not over its shadow margin.
                expect(bubble.panel?.ignoresMouseEvents == true, "long live text: click-through with the pointer away")
                expect(PointerWatcher.shared.isRunning, "long live text: pointer watched")
                pointer("card")
                expect(bubble.panel?.ignoresMouseEvents == false, "long live text: pointer over the card, takes the scroll wheel")
                expectFlags(bubble.panel, "scrolling bubble")
                pointer("margin")
                expect(bubble.panel?.ignoresMouseEvents == true, "long live text: pointer on the shadow margin, click-through")
                pointer("card")
                pointer("away")
                expect(bubble.panel?.ignoresMouseEvents == true, "long live text: pointer gone, click-through again")
                pointer("card")
            }
            if name == "live text again" {
                expect(!bubble.model.viewport.scrolls && bubble.panel?.ignoresMouseEvents == true, "short live text: click-through again")
                // Pill busy, short live text: nobody needs the pointer.
                expect(!PointerWatcher.shared.isRunning, "short live text while recording: pointer watcher stopped")
            }
            if name == "delivered" {
                expect(PointerWatcher.shared.isRunning, "delivered: pointer watched")
                pointer("away")
                expect(bubble.panel?.ignoresMouseEvents == true, "delivered: a click beside the card reaches the app beneath")
                pointer("margin")
                expect(bubble.panel?.ignoresMouseEvents == true && !bubble.model.hovered, "delivered: the shadow margin passes clicks on and doesn't hold it")
                pointer("card")
                expect(bubble.panel?.ignoresMouseEvents == false, "delivered: over the card, it takes the mouse (hover, Copy, ×)")
                expect(bubble.model.hovered, "delivered: over the card, held, Copy and × shown")
                expectFlags(bubble.panel, "bubble")
                // Hovered, the card grows (Copy row) under a still pointer:
                // still over the card, still taking the mouse.
                expect(bubble.panel?.ignoresMouseEvents == false, "delivered: still takes the mouse after growing")
                pointer("away")
            }
            if name == "bubble hover" {
                expect(bubble.content.isVisible && bubble.model.hovered, "bubble hover: held")
            }
            if name == "bubble unhover" {
                expect(!bubble.model.hovered && bubble.panel?.ignoresMouseEvents == true, "bubble unhover: click-through")
            }
        }

        // The pill's buttons and its right-click menu reach the host and
        // nothing else.
        host.calls = []
        pill.model.actions.startOrStop()
        pill.model.actions.hide()
        let menu = pill.makeMenu()
        for index in menu.items.indices where !menu.items[index].isSeparatorItem {
            menu.performActionForItem(at: index)
        }
        expect(host.calls == ["start/stop", "hide", "hide", "open vox", "settings"], "actions reach the host (got \(host.calls))")
        expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["Hide Vox pill", "Open Vox", "Settings…"], "right-click menu items")
        expectNoActivation("actions", [pill.panel, bubble.panel])

        // Dictated text is out of screen captures by default; the opt-in
        // puts it back like any window.
        expect(bubble.panel?.sharingType == NSWindow.SharingType.none, "bubble excluded from screen capture by default")
        bubble.send(.close)
        bubble.hidesFromCapture = false
        // AppKit can't take a panel back out of `.none`: the next bubble
        // gets a new one.
        bubble.send(.began(previewOn: false, showsDelivered: true))
        bubble.send(.delivered(text: final))
        expect(bubble.panel?.sharingType == .readOnly, "opt-in shows the next bubble in screen capture")
        expectFlags(bubble.panel, "rebuilt bubble")
        expectNoActivation("rebuilt bubble", [pill.panel, bubble.panel])
        bubble.hidesFromCapture = true
        expect(bubble.panel?.sharingType == NSWindow.SharingType.none, "opting out again excludes it")
        bubble.send(.close)
        pill.setEnabled(false)
        expect(!PointerWatcher.shared.isRunning, "pill off, bubble gone: pointer watcher stopped")
        expectNoActivation("pill hidden", [pill.panel, bubble.panel])

        print(ok
            ? "pill presence: every phase, hover, vertical, bubble states and actions without an activation, key window or policy change OK"
            : "pill presence: FAILED")
        return ok
    }
}

private extension PillModel {
    func withMeter(_ box: MeterBox) -> PillModel {
        meter.meter = box.meter
        return self
    }
}
