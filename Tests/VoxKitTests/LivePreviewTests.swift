import XCTest

@testable import VoxKit

final class LivePreviewSchedulerTests: XCTestCase {
    private let rate = 16_000.0
    private let buffer = 1_365  // one capture-tap buffer, ~85 ms
    private let loud = -20.0
    private let quiet = -70.0

    private func scheduler(interval: Double = 0.75) -> LivePreviewScheduler {
        var scheduler = LivePreviewScheduler(sampleRate: rate, interval: interval)
        scheduler.start()
        return scheduler
    }

    /// Appends `seconds` of audio at `level`, one tap buffer at a time,
    /// ticking after each like the session does. Returns the first request.
    @discardableResult
    private func feed(
        _ scheduler: inout LivePreviewScheduler, _ total: inout Int, seconds: Double, level: Double, now: Date
    ) -> LivePreviewRequest? {
        var first: LivePreviewRequest?
        let end = total + Int(seconds * rate)
        while total < end {
            total += buffer
            scheduler.audioDidGrow(totalSamples: total, levelDB: level)
            if let request = scheduler.tick(now: now).request, first == nil { first = request }
        }
        return first
    }

    func testSilenceIsNeverDecoded() {
        var s = scheduler()
        var total = 0
        XCTAssertNil(feed(&s, &total, seconds: 5, level: quiet, now: Date()))
    }

    func testFirstPartialCoversTheChunkWithATrimmedAudioContext() throws {
        var s = scheduler()
        var total = 0
        let request = try XCTUnwrap(feed(&s, &total, seconds: 1, level: loud, now: Date()))
        XCTAssertFalse(request.commitsChunk)
        XCTAssertEqual(request.sampleRange.lowerBound, 0)
        XCTAssertGreaterThanOrEqual(request.sampleCount, Int(0.5 * rate))
        // Well under the padded 30 s window's 1500 frames.
        XCTAssertLessThan(request.audioContext, 200)
        XCTAssertEqual(LivePreviewScheduler.audioContext(samples: Int(30 * rate), sampleRate: rate), 1500)
        XCTAssertEqual(LivePreviewScheduler.audioContext(samples: Int(6 * rate), sampleRate: rate), 364)
    }

    func testOneDecodeInFlightAndTheIntervalIsRespected() throws {
        var s = scheduler()
        var total = 0
        let start = Date()
        let first = try XCTUnwrap(feed(&s, &total, seconds: 0.6, level: loud, now: start))
        XCTAssertNil(feed(&s, &total, seconds: 1, level: loud, now: start), "a decode is already in flight")
        s.complete(first, text: "hello")
        XCTAssertNil(feed(&s, &total, seconds: 0.2, level: loud, now: start.addingTimeInterval(0.3)), "interval not elapsed")
        XCTAssertNotNil(feed(&s, &total, seconds: 0.2, level: loud, now: start.addingTimeInterval(1)))
    }

    func testAPauseCommitsTheChunkAndTheNextChunkStartsAfterIt() throws {
        var s = scheduler()
        var total = 0
        let now = Date()
        let partial = try XCTUnwrap(feed(&s, &total, seconds: 1.5, level: loud, now: now))
        // Speech goes on while that decode runs, so it no longer covers it all.
        feed(&s, &total, seconds: 0.5, level: loud, now: now)
        s.complete(partial, text: "Let's move the")
        let commit = try XCTUnwrap(feed(&s, &total, seconds: 0.5, level: quiet, now: now))
        XCTAssertTrue(commit.commitsChunk)
        XCTAssertEqual(commit.sampleRange.lowerBound, 0)
        let snapshot = try XCTUnwrap(s.complete(commit, text: "Let's move the design review"))
        XCTAssertEqual(snapshot.committed, "Let's move the design review")
        XCTAssertEqual(snapshot.volatile, "")

        let next = try XCTUnwrap(feed(&s, &total, seconds: 1, level: loud, now: now.addingTimeInterval(5)))
        XCTAssertGreaterThanOrEqual(next.sampleRange.lowerBound, commit.sampleRange.upperBound)
        let after = try XCTUnwrap(s.complete(next, text: "to Thursday"))
        XCTAssertEqual(after.text, "Let's move the design review to Thursday")
    }

    func testAPauseAfterADecodeThatHeardEverythingCommitsWithoutAnotherDecode() throws {
        var s = scheduler()
        var total = 0
        let now = Date()
        // Stops feeding the moment the first decode starts.
        let partial = try XCTUnwrap(feed(&s, &total, seconds: 0.5, level: loud, now: now))
        XCTAssertEqual(partial.sampleRange.upperBound, total)
        s.complete(partial, text: "Send the draft")
        // The decode covered all speech; the pause commits it directly.
        var committed: LivePreviewSnapshot?
        let end = total + Int(0.5 * rate)
        while total < end {
            total += buffer
            s.audioDidGrow(totalSamples: total, levelDB: quiet)
            let tick = s.tick(now: now)
            XCTAssertNil(tick.request)
            if let snapshot = tick.snapshot { committed = snapshot }
        }
        XCTAssertEqual(committed?.committed, "Send the draft")
    }

    func testNobodyPausingIsCutAtTwelveSeconds() throws {
        var s = scheduler()
        var total = 0
        var now = Date()
        var commit: LivePreviewRequest?
        while total < Int(14 * rate), commit == nil {
            total += buffer
            s.audioDidGrow(totalSamples: total, levelDB: loud)
            now = now.addingTimeInterval(1)
            if let request = s.tick(now: now).request {
                if request.commitsChunk { commit = request } else { s.complete(request, text: "words") }
            }
        }
        let cut = try XCTUnwrap(commit)
        XCTAssertEqual(cut.sampleRange, 0..<Int(12 * rate))
    }

    func testWordsTwoDecodesAgreeOnBecomeStable() throws {
        var s = scheduler(interval: 0.25)
        var total = 0
        var now = Date()
        let first = try XCTUnwrap(feed(&s, &total, seconds: 0.6, level: loud, now: now))
        var snapshot = try XCTUnwrap(s.complete(first, text: "Let's move the"))
        XCTAssertEqual(snapshot.stable, "")
        XCTAssertEqual(snapshot.volatile, "Let's move the")
        now = now.addingTimeInterval(1)
        let second = try XCTUnwrap(feed(&s, &total, seconds: 0.6, level: loud, now: now))
        snapshot = try XCTUnwrap(s.complete(second, text: "Let's move the design review,"))
        XCTAssertEqual(snapshot.stable, "Let's move the")
        XCTAssertEqual(snapshot.volatile, "design review,")
        // A later decode that disagrees can't take stable words back.
        now = now.addingTimeInterval(1)
        let third = try XCTUnwrap(feed(&s, &total, seconds: 0.6, level: loud, now: now))
        snapshot = try XCTUnwrap(s.complete(third, text: "Lets move a design review to"))
        XCTAssertEqual(snapshot.stable, "Let's move the")
        XCTAssertEqual(snapshot.volatile, "design review to")
    }

    func testStopFreezesTheTextAndDropsLateResults() throws {
        var s = scheduler()
        var total = 0
        let now = Date()
        let first = try XCTUnwrap(feed(&s, &total, seconds: 1, level: loud, now: now))
        s.complete(first, text: "Let's move")
        let late = try XCTUnwrap(feed(&s, &total, seconds: 1, level: loud, now: now.addingTimeInterval(2)))
        let frozen = s.stop()
        XCTAssertTrue(frozen.isFrozen)
        XCTAssertEqual(frozen.text, "Let's move", "stop never blanks the preview")
        XCTAssertNil(s.complete(late, text: "Let's move the design"))
        XCTAssertEqual(s.snapshot.text, "Let's move")
        XCTAssertNil(s.tick(now: now.addingTimeInterval(10)).request)
    }

    func testAResultFromAnEarlierRecordingIsIgnored() throws {
        var s = scheduler()
        var total = 0
        let old = try XCTUnwrap(feed(&s, &total, seconds: 1, level: loud, now: Date()))
        s.start()
        XCTAssertNil(s.complete(old, text: "stale"))
        XCTAssertTrue(s.snapshot.isEmpty)
    }

    func testSlowDecodesDoubleTheIntervalThenPauseThePreview() throws {
        var s = scheduler(interval: 0.75)
        var total = 0
        var now = Date()
        func round(elapsed: Double) throws -> LivePreviewSnapshot {
            now = now.addingTimeInterval(10)
            let request = try XCTUnwrap(feed(&s, &total, seconds: 0.6, level: loud, now: now))
            return try XCTUnwrap(s.complete(request, text: "a b c", elapsed: elapsed))
        }
        for _ in 0..<3 { _ = try round(elapsed: 0.5) }
        XCTAssertEqual(s.interval, 1.5)
        for _ in 0..<3 { _ = try round(elapsed: 1) }
        XCTAssertEqual(s.interval, 3)
        let snapshot = try round(elapsed: 3.5)
        XCTAssertTrue(snapshot.isPaused)
        XCTAssertNil(feed(&s, &total, seconds: 2, level: loud, now: now.addingTimeInterval(20)))
    }

    func testCleanDropsMarkersAndStockSilenceLines() {
        XCTAssertEqual(LivePreviewText.clean(" [BLANK_AUDIO] "), "")
        XCTAssertEqual(LivePreviewText.clean("Thank you."), "")
        XCTAssertEqual(LivePreviewText.clean("…"), "")
        XCTAssertEqual(LivePreviewText.clean("Move it (music) to\n Thursday"), "Move it to Thursday")
        XCTAssertEqual(LivePreviewText.agreedPrefixCount(["Thursday,", "at"], ["thursday", "at", "two"]), 2)
    }
}

final class LivePreviewSessionTests: XCTestCase {
    /// DESIGN.md §2 rule 1: the pipeline never waits for the preview. A
    /// decoder that never returns on its own must not delay `stop()`, and
    /// `stop()` must cancel it.
    func testStopReturnsAtOnceWithADecodeStuckAndCancelsIt() throws {
        let started = expectation(description: "decode started")
        let cancelled = expectation(description: "decode cancelled")
        let session = LivePreviewSession(
            scheduler: LivePreviewScheduler(sampleRate: 16_000),
            decode: { _, cancel in
                started.fulfill()
                cancel.onCancel { cancelled.fulfill() }
                // Blocks "forever": far beyond the test's timeout.
                try await Task.sleep(nanoseconds: 600_000_000_000)
                return "never"
            },
            onSnapshot: { _ in }
        )
        session.start()
        var total = 0
        while total < 16_000 {
            total += 1_365
            session.audioDidGrow(totalSamples: total, levelDB: -20)
        }
        wait(for: [started], timeout: 5)
        let clock = Date()
        let frozen = session.stop()
        XCTAssertLessThan(Date().timeIntervalSince(clock), 0.05)
        XCTAssertTrue(frozen.isFrozen)
        wait(for: [cancelled], timeout: 1)
        XCTAssertFalse(session.isRecording)
    }

    /// The preview model is resident only during a dictation: the press
    /// loads it and the stop that ends the dictation unloads it, once, even
    /// if recording never started or stop() runs twice (the pipeline's
    /// explicit stop and its `defer`).
    func testThePreviewModelIsLoadedOnlyDuringADictation() {
        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var events: [String] = []
            func add(_ e: String) { lock.lock(); events.append(e); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return events }
        }
        let log = Log()
        let session = LivePreviewSession(
            scheduler: LivePreviewScheduler(sampleRate: 16_000),
            decode: { _, _ in "" },
            loadModel: { log.add("load") },
            unloadModel: { log.add("unload") },
            onSnapshot: { _ in }
        )
        session.stop()
        XCTAssertEqual(log.all, [], "no unload without a load")

        session.prepare()
        session.start()
        session.stop()
        session.stop()
        XCTAssertEqual(log.all, ["load", "unload"])

        // Pressed, but the microphone failed before recording started.
        session.prepare()
        session.stop()
        XCTAssertEqual(log.all, ["load", "unload", "load", "unload"])
    }

    func testDecodeErrorsAreSwallowedAndTheNextTickRetries() throws {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var calls = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
        }
        let counter = Counter()
        let second = expectation(description: "retried")
        let shown = expectation(description: "snapshot")
        shown.assertForOverFulfill = false
        let session = LivePreviewSession(
            scheduler: LivePreviewScheduler(sampleRate: 16_000, interval: 0.25),
            decode: { _, _ in
                let call = counter.next()
                if call == 1 { throw VoxError(code: .transcription, message: "boom") }
                if call == 2 { second.fulfill() }
                if call > 2 { try await Task.sleep(nanoseconds: 60_000_000_000) }
                return "hello there"
            },
            onSnapshot: { snapshot in if snapshot.text == "hello there" { shown.fulfill() } }
        )
        session.start()
        var total = 0
        let deadline = Date().addingTimeInterval(5)
        while counter.calls < 2, Date() < deadline {
            total += 1_365
            session.audioDidGrow(totalSamples: total, levelDB: -20)
            Thread.sleep(forTimeInterval: 0.1)
        }
        wait(for: [second, shown], timeout: 5)
        session.stop()
    }

    func testCancelRunsHandlersOnceAndLateHandlersImmediately() {
        let cancel = LivePreviewCancel()
        var count = 0
        cancel.onCancel { count += 1 }
        cancel.cancel()
        cancel.cancel()
        XCTAssertEqual(count, 1)
        cancel.onCancel { count += 1 }
        XCTAssertEqual(count, 2)
        XCTAssertTrue(cancel.isCancelled)
    }
}

final class LiveBubbleStateMachineTests: XCTestCase {
    private let live = LivePreviewSnapshot(stable: "Let's move the", volatile: "design review")

    func testRawStreamsThenFreezesThenSwapsToTheFinalText() {
        var bubble = LiveBubbleStateMachine()
        bubble.send(.began(previewOn: true, showsDelivered: true))
        XCTAssertEqual(bubble.content, .hidden, "nothing until there are words")
        bubble.send(.preview(live))
        XCTAssertEqual(bubble.content, .live(live))
        bubble.send(.recordingStopped)
        guard case .frozen(let frozen) = bubble.content else { return XCTFail("\(bubble.content)") }
        XCTAssertTrue(frozen.isFrozen)
        XCTAssertEqual(frozen.text, live.text, "the words stay")
        // A partial that lands after stop doesn't unfreeze it.
        bubble.send(.preview(LivePreviewSnapshot(volatile: "late")))
        XCTAssertEqual(bubble.content, .frozen(frozen))
        bubble.send(.transcribed("Let's move the design review to Thursday."))
        XCTAssertEqual(bubble.content, .transcribed(text: "Let's move the design review to Thursday.", smoothing: false))
        bubble.send(.smoothingStarted)
        XCTAssertEqual(bubble.content, .transcribed(text: "Let's move the design review to Thursday.", smoothing: true))
        let effect = bubble.send(.delivered(text: "Let's move the design review to Thursday afternoon."))
        XCTAssertEqual(bubble.content, .delivered(text: "Let's move the design review to Thursday afternoon."))
        XCTAssertEqual(effect, .scheduleDismiss(after: 3, generation: bubble.generation))
        XCTAssertTrue(bubble.content.acceptsMouse)
    }

    func testHoverHoldsTheDeliveredBubble() {
        var bubble = LiveBubbleStateMachine()
        bubble.send(.began(previewOn: false, showsDelivered: true))
        guard case .scheduleDismiss(_, let first) = bubble.send(.delivered(text: "Pasted text")) else { return XCTFail() }
        XCTAssertEqual(bubble.send(.hoverChanged(true)), .none)
        bubble.send(.dismissed(generation: first))
        XCTAssertEqual(bubble.content, .delivered(text: "Pasted text"), "held while hovered")
        guard case .scheduleDismiss(let delay, let second) = bubble.send(.hoverChanged(false)) else { return XCTFail() }
        XCTAssertEqual(delay, 3)
        bubble.send(.dismissed(generation: first))
        XCTAssertTrue(bubble.content.isVisible, "a stale timer can't close it")
        bubble.send(.dismissed(generation: second))
        XCTAssertEqual(bubble.content, .hidden)
    }

    func testWithThePreviewOffNothingShowsUntilDelivery() {
        var bubble = LiveBubbleStateMachine()
        bubble.send(.began(previewOn: false, showsDelivered: true))
        bubble.send(.preview(live))
        bubble.send(.recordingStopped)
        bubble.send(.transcribed("Text"))
        XCTAssertEqual(bubble.content, .hidden)
        bubble.send(.delivered(text: "Text"))
        XCTAssertEqual(bubble.content, .delivered(text: "Text"))
    }

    func testNoBubbleWithoutPreviewOrPillAndNoneForEmptyOrFailed() {
        var bubble = LiveBubbleStateMachine()
        bubble.send(.began(previewOn: false, showsDelivered: false))
        bubble.send(.delivered(text: "Text"))
        XCTAssertEqual(bubble.content, .hidden)

        bubble.send(.began(previewOn: true, showsDelivered: true))
        bubble.send(.preview(live))
        bubble.send(.delivered(text: "  "))
        XCTAssertEqual(bubble.content, .hidden, "no speech: nothing to show")

        bubble.send(.began(previewOn: true, showsDelivered: true))
        bubble.send(.preview(live))
        bubble.send(.ended)
        XCTAssertEqual(bubble.content, .hidden)
        XCTAssertFalse(LiveBubbleContent.live(live).acceptsMouse, "live text is click-through")
    }
}

final class PillPlacementTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 80, width: 1440, height: 795)
    private let idle = CGSize(width: 68, height: 14)

    func testDefaultSpotIsBottomCentre() {
        let frame = PillPlacement.Position.bottomCenter.frame(size: idle, in: visible)
        XCTAssertEqual(frame.midX, 720)
        XCTAssertEqual(frame.minY, visible.minY + PillPlacement.edgeMargin)
        XCTAssertEqual(PillPlacement.nearestEdge(of: frame, in: visible), .bottom)
    }

    func testDropsNearAnEdgeSnapAndSideEdgesTurnVertical() {
        let nearRight = CGRect(x: 1440 - 14 - 15, y: 400, width: 14, height: 68)
        let settled = PillPlacement.settle(nearRight, in: visible)
        XCTAssertEqual(settled.maxX, visible.maxX - PillPlacement.edgeMargin)
        XCTAssertTrue(PillPlacement.isVertical(settled, in: visible))
        XCTAssertEqual(PillPlacement.nearestEdge(of: settled, in: visible), .right)

        let middle = CGRect(x: 600, y: 400, width: 68, height: 14)
        XCTAssertEqual(PillPlacement.settle(middle, in: visible), middle, "free placement away from edges")
        XCTAssertFalse(PillPlacement.isVertical(middle, in: visible))

        let offscreen = CGRect(x: -200, y: 2000, width: 68, height: 14)
        let clamped = PillPlacement.settle(offscreen, in: visible)
        XCTAssertTrue(visible.contains(clamped))
    }

    func testPositionRoundTripsAcrossAResolutionChange() {
        let frame = CGRect(x: 1000, y: 600, width: 68, height: 14)
        let position = PillPlacement.Position(frame: frame, in: visible)
        let bigger = CGRect(x: 0, y: 0, width: 2880, height: 1750)
        let moved = position.frame(size: idle, in: bigger)
        XCTAssertEqual(Double(moved.midX / bigger.width), position.x, accuracy: 0.001)
        XCTAssertEqual(PillPlacement.Position(frame: moved, in: bigger), position)
    }

    func testResizingKeepsTheEdgeSideFixed() {
        let bottom = PillPlacement.Position.bottomCenter.frame(size: idle, in: visible)
        let recording = PillPlacement.resize(bottom, to: CGSize(width: 280, height: 44), in: visible)
        XCTAssertEqual(recording.minY, bottom.minY, "a bottom pill grows up")
        XCTAssertEqual(recording.midX, bottom.midX)

        let right = CGRect(x: visible.maxX - 6 - 14, y: 400, width: 14, height: 68)
        let tall = PillPlacement.resize(right, to: CGSize(width: 44, height: 220), in: visible)
        XCTAssertEqual(tall.maxX, right.maxX, "a right-edge pill grows left")
    }

    func testBubbleSitsAwayFromTheEdgeAndFlipsWhenItDoesNotFit() {
        let size = CGSize(width: 360, height: 60)
        let bottomPill = CGRect(x: 580, y: 86, width: 280, height: 44)
        let above = BubblePlacement.frame(size: size, pill: bottomPill, edge: .bottom, in: visible)
        XCTAssertEqual(above.minY, bottomPill.maxY + BubblePlacement.gap)
        XCTAssertEqual(above.midX, bottomPill.midX)

        let topPill = CGRect(x: 580, y: visible.maxY - 50, width: 280, height: 44)
        let below = BubblePlacement.frame(size: size, pill: topPill, edge: .top, in: visible)
        XCTAssertEqual(below.maxY, topPill.minY - BubblePlacement.gap)

        let rightPill = CGRect(x: visible.maxX - 50, y: 400, width: 44, height: 220)
        let beside = BubblePlacement.frame(size: CGSize(width: 260, height: 90), pill: rightPill, edge: .right, in: visible)
        XCTAssertEqual(beside.maxX, rightPill.minX - BubblePlacement.gap)
        XCTAssertEqual(beside.midY, rightPill.midY)

        // A pill in the bottom-left corner: the bubble slides along the edge
        // to stay on screen rather than shrinking.
        let corner = CGRect(x: 6, y: 86, width: 68, height: 14)
        let slid = BubblePlacement.frame(size: size, pill: corner, edge: .bottom, in: visible)
        XCTAssertEqual(slid.size, size)
        XCTAssertEqual(slid.minX, visible.minX + BubblePlacement.inset)
        XCTAssertEqual(BubblePlacement.maxWidth(for: .left), 260)
        XCTAssertEqual(BubblePlacement.maxLines(for: .bottom), 3)
    }
}

final class LivePreviewConfigTests: XCTestCase {
    func testOffByDefaultAndAbsentFromAnOldConfig() throws {
        let old = #"{"schema_version":1,"model":"small.en","feedback":{"sounds_enabled":true,"show_overlay":true}}"#
        let config = try VoxJSON.decoder().decode(VoxConfig.self, from: Data(old.utf8))
        XCTAssertNil(config.livePreview)
        XCTAssertFalse(config.livePreviewSettings.isEnabled)
        XCTAssertFalse(config.feedback.showsPill)
        // Dictated text stays out of screen captures unless the user opts in.
        XCTAssertFalse(config.feedback.showsTextInScreenCapture)
        XCTAssertTrue(VoxConfig.knownJSONKeys.contains("live_preview"))
    }

    func testRoundTripsAndSetsThroughConfigKeys() throws {
        var config = VoxConfig()
        try ConfigKeys.set("live_preview.enabled", to: "true", in: &config)
        try ConfigKeys.set("live_preview.model", to: "tiny.en", in: &config)
        try ConfigKeys.set("feedback.show_pill", to: "on", in: &config)
        try ConfigKeys.set("feedback.show_text_in_screen_capture", to: "on", in: &config)
        XCTAssertThrowsError(try ConfigKeys.set("live_preview.model", to: "huge", in: &config))
        let data = try VoxJSON.encoder().encode(config)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"live_preview\""))
        XCTAssertTrue(json.contains("\"show_pill\""))
        let decoded = try VoxJSON.decoder().decode(VoxConfig.self, from: data)
        XCTAssertEqual(decoded.livePreview, config.livePreview)
        XCTAssertTrue(decoded.feedback.showsPill)
        XCTAssertTrue(decoded.feedback.showsTextInScreenCapture)
        XCTAssertNoThrow(try decoded.validate())
    }

    func testModelFollowsMemoryAndLanguage() {
        let preview = LivePreviewConfig(enabled: true)
        XCTAssertEqual(preview.resolvedModel(language: "en", physicalMemory: 8 << 30)?.id, "tiny.en")
        XCTAssertEqual(preview.resolvedModel(language: "en", physicalMemory: 36 << 30)?.id, "base.en")
        XCTAssertNil(preview.resolvedModel(language: nil, physicalMemory: 36 << 30), "English-only preview models")
        XCTAssertEqual(LivePreviewConfig(model: "tiny.en").resolvedModel(language: "fr", physicalMemory: 36 << 30)?.id, "tiny.en")
    }
}
