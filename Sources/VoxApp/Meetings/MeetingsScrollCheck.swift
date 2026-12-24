import AppKit
import SwiftUI
import VoxCore
import VoxKit

/// `--check-meetings-scroll`: a synthetic long meeting (46 minutes, five
/// speakers, 600 segments; every line made up) in the real Meetings pane,
/// in an offscreen window. Times drawing the window at each step while
/// scrolling the transcript, and counts how often the pane is told to
/// redraw during 20 s of playback ticks; renders the pane scrolled partway
/// (light and dark), so the top edge shows. Scratch `VOX_HOME` only.
@MainActor
enum MeetingsScrollCheck {
    static let segmentCount = 600
    static let speakerCount = 5
    static let durationMs = 46 * 60_000

    static func run(paths: VoxPaths, to output: URL) -> Bool {
        VoxTheme.offscreenRender = true
        defer { VoxTheme.offscreenRender = false }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = MeetingStore(paths: paths)
        try? store.deleteAll()
        let id = seed(store: store)
        let state = AppState(paths: paths, tracksApps: false)
        state.meetings.refresh()
        state.meetings.selectedID = id

        var ok = true
        func expect(_ condition: Bool, _ what: String) {
            if !condition { ok = false }
            print("\(condition ? "ok  " : "FAIL") \(what)")
        }

        let size = VoxWindow.defaultSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        VoxWindowController.applyChrome(to: window)
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: VoxWindowView(state: state, pinned: .meetings).frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        settle(host)

        guard let scroll = transcriptScrollView(in: host), let document = scroll.documentView else {
            expect(false, "found the detail's scroll view")
            return false
        }
        let contentHeight = document.frame.height
        print("     transcript: \(segmentCount) segments, \(speakerCount) speakers, content \(Int(contentHeight)) pt tall")
        expect(contentHeight > 10_000, "the transcript is long enough to measure (\(Int(contentHeight)) pt)")

        // Scrolling, top to bottom in 300 pt steps: the SwiftUI work of each
        // step (scroll and lay out; rows come and go here), then drawing the
        // detail. Drawing goes to a bitmap in software (`cacheDisplay` of the
        // scroll view: no Core Animation compositing, no parent clip, and
        // real glass never draws offscreen), so compare it before and after
        // rather than read it as a frame time.
        let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds)!
        let windowBitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        var layoutTimes: [Double] = []
        var drawTimes: [Double] = []
        var y: CGFloat = 0
        while y < contentHeight - scroll.contentView.bounds.height {
            y += 300
            var start = Date()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            layoutTimes.append(Date().timeIntervalSince(start) * 1000)
            start = Date()
            scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
            drawTimes.append(Date().timeIntervalSince(start) * 1000)
        }
        print("     scroll: \(layoutTimes.count) steps; layout \(summary(layoutTimes)); draw \(summary(drawTimes))")

        // Playback, with the playing lines on screen: 100 ticks of 200 ms
        // (what the ticker does), then 20 ticks of a whole line each. Counts
        // model publishes (each redraws the whole detail) and row redraws,
        // and checks, in the drawn pane, that one line is highlighted, that
        // it moves on with the playhead, and that Stop clears it.
        let firstMs = 60_000
        let first = state.meetings.selected?.transcript.segmentIndex(at: firstMs) ?? 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, rowTop(first, in: scroll) - 100)))
        scroll.reflectScrolledClipView(scroll.contentView)
        settle(host)
        host.cacheDisplay(in: host.bounds, to: windowBitmap)
        state.meetings.advancePlayheadForCheck(meeting: id, ms: firstMs)
        settle(host)
        var modelPublishes = 0
        let watchers = [
            state.meetings.objectWillChange.sink { modelPublishes += 1 },
        ]
        rowsDrawn = 0
        var tickTimes: [Double] = []
        // Timed: the tick and the update it causes (one run-loop pass and
        // layout). Then, untimed, a moment for anything late and a drawing,
        // so the highlight checks below see what's on screen.
        func tick(_ ms: Int) {
            let start = Date()
            state.meetings.advancePlayheadForCheck(meeting: id, ms: ms)
            RunLoop.main.run(until: Date())
            host.layoutSubtreeIfNeeded()
            tickTimes.append(Date().timeIntervalSince(start) * 1000)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            host.cacheDisplay(in: host.bounds, to: windowBitmap)
        }
        for step in 1...100 { tick(firstMs + step * 200) }
        let lastMs = firstMs + 100 * 200
        let expected = state.meetings.selected?.transcript.segmentIndex(at: lastMs)
        let ticked = highlightRuns(in: windowBitmap, scroll: scroll, host: host)
        expect(ticked.count == 1, "one line is drawn highlighted after the ticks (\(ticked.count))")
        _ = expected
        print("     playback: 100 ticks (20 s): \(modelPublishes) model publishes, \(rowsDrawn) row redraws; per tick \(summary(tickTimes))")
        // One line on: the highlight moves down by about a row.
        tick(lastMs + durationMs / segmentCount)
        let moved = highlightRuns(in: windowBitmap, scroll: scroll, host: host)
        expect(moved.count == 1 && ticked.count == 1 && moved[0].lowerBound > ticked[0].upperBound,
               "the highlight moves to the next line (\(ticked.map(\.description)) -> \(moved.map(\.description)))")
        state.meetings.stopPlayback()
        settle(host)
        host.cacheDisplay(in: host.bounds, to: windowBitmap)
        expect(highlightRuns(in: windowBitmap, scroll: scroll, host: host).isEmpty, "stopping playback clears the highlight")
        let lineMs = durationMs / segmentCount
        modelPublishes = 0
        rowsDrawn = 0
        tickTimes = []
        for step in 1...20 { tick(lastMs + (step + 1) * lineMs) }
        print("     playback: 20 line changes: \(modelPublishes) model publishes, \(rowsDrawn) row redraws; per change \(summary(tickTimes))")
        watchers.forEach { $0.cancel() }
        state.meetings.stopPlayback()

        // Anything else the pane shows changing (an import's progress bar
        // while this meeting is open): 50 updates.
        state.meetings.showJobForRender(title: "Another meeting", progress: .transcribing(0))
        settle(host)
        var progressTimes: [Double] = []
        for step in 1...50 {
            let start = Date()
            state.meetings.showJobForRender(title: "Another meeting", progress: .transcribing(Double(step) / 50))
            RunLoop.main.run(until: Date())
            host.layoutSubtreeIfNeeded()
            progressTimes.append(Date().timeIntervalSince(start) * 1000)
        }
        state.meetings.showJobForRender(title: nil, progress: nil)
        print("     another import's progress: 50 updates; per update \(summary(progressTimes))")

        // Find (⌘F). Typing "vendor" a letter at a time, faster than the
        // debounce: the model never publishes (the detail isn't redrawn),
        // one search runs, and only rows on screen whose marks change redraw.
        let find = state.meetings.find
        find.open()
        settle(host)
        modelPublishes = 0
        rowsDrawn = 0
        var findPublishes = 0
        let findWatcher = find.objectWillChange.sink { findPublishes += 1 }
        let modelWatcher = state.meetings.objectWillChange.sink { modelPublishes += 1 }
        let typingStart = Date()
        var typed = typingStart
        for prefix in ["v", "ve", "ven", "vend", "vendo", "vendor"] {
            typed = Date()
            find.query = prefix
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
        }
        while find.matches.isEmpty && Date().timeIntervalSince(typed) < 3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        let resultMs = Date().timeIntervalSince(typed) * 1000
        host.layoutSubtreeIfNeeded()
        let vendorLines = state.meetings.selected?.transcript.segments.filter { $0.text.contains("vendor") }.count ?? 0
        print(String(format: "     find: typed 6 letters in %.0f ms; matches %.0f ms after the last (150 ms debounce); %d matches; %d row redraws, %d find publishes",
                     typed.timeIntervalSince(typingStart) * 1000, resultMs, find.matches.count, rowsDrawn, findPublishes))
        expect(find.matches.count == vendorLines && vendorLines > 0, "find: every \"vendor\" found (\(find.matches.count) of \(vendorLines))")
        expect(modelPublishes == 0, "find: typing never redraws the detail (\(modelPublishes) model publishes)")
        expect(rowsDrawn < 40, "find: only rows on screen redraw while typing (\(rowsDrawn))")
        expect(resultMs < 1_000, String(format: "find: results within a second of the last letter (%.0f ms)", resultMs))

        // A match far down: opening there scrolls to it.
        let far = state.meetings.selected?.transcript.segments.indices.last { state.meetings.selected?.transcript.segments[$0].text.contains("vendor") == true } ?? 0
        find.open(query: "vendor", at: far)
        settle(host)
        settle(host)
        let visible = scroll.contentView.bounds
        let target = rowTop(find.currentSegment ?? 0, in: scroll)
        expect(find.currentSegment == far, "find: opening at line \(far) makes its match current (\(find.countText))")
        expect(abs(visible.midY - target) < visible.height, "find: the current match is scrolled into view (row ~\(Int(target)) pt, view \(Int(visible.minY))–\(Int(visible.maxY)))")

        // Previous match: the old current row and the new one redraw, plus
        // rows the jump scrolls on screen (it's 5 lines up), never the rest.
        settle(host)
        rowsDrawn = 0
        modelPublishes = 0
        find.step(-1)
        settle(host)
        expect(rowsDrawn <= 10, "find: the previous match redraws only its rows and those scrolled in (\(rowsDrawn))")
        expect(modelPublishes == 0, "find: stepping never redraws the detail (\(modelPublishes) model publishes)")

        // Only Matching Lines folds the rest away.
        find.onlyMatching = true
        settle(host)
        let folded = document.frame.height
        expect(folded < contentHeight / 2, "find: only matching lines (\(Int(folded)) pt of \(Int(contentHeight)))")
        find.close()
        settle(host)
        // Rows not built yet are estimated, so not to the point.
        expect(document.frame.height > contentHeight * 0.8, "find: closing shows every line again (\(Int(document.frame.height)) pt)")
        findWatcher.cancel()
        modelWatcher.cancel()

        // The pane scrolled partway, light and dark: the top edge.
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let url = output.appendingPathComponent("meetings-long-scrolled-\(appearance == .darkAqua ? "dark" : "light").png")
            InsightsSnapshot.render(
                VoxWindowView(state: state, pinned: .meetings), size: size, appearance: appearance,
                to: url, hiddenTitleBar: true, desktop: true
            ) { host in
                guard let scroll = transcriptScrollView(in: host) else { return }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 1_000))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            print(url.path)
        }
        try? store.delete(id)
        return ok
    }

    /// Transcript row bodies evaluated since the last reset
    /// (`TranscriptRow` reports them in offscreen renders).
    private(set) static var rowsDrawn = 0

    static func rowDrawn(_ index: Int, current: Bool) {
        rowsDrawn += 1
    }

    /// The highlighted rows as drawn: runs of the highlight's tint down a
    /// column just inside the transcript card's left edge (light
    /// appearance), in bitmap pixels.
    private static func highlightRuns(in bitmap: NSBitmapImageRep, scroll: NSScrollView, host: NSView) -> [ClosedRange<Int>] {
        let frame = scroll.convert(scroll.bounds, to: host)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        // The detail's 20 pt padding, the card's 14, then 3 into the row.
        let x = Int((frame.minX + 37) * scale)
        let top = Int((host.bounds.height - frame.maxY) * scale), bottom = Int((host.bounds.height - frame.minY) * scale)
        var runs: [ClosedRange<Int>] = []
        var start: Int?
        for y in max(0, top)..<min(bitmap.pixelsHigh, bottom) {
            let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
            let tinted = color.map { $0.blueComponent - $0.redComponent > 0.03 && $0.blueComponent - $0.greenComponent > 0.03 } ?? false
            if tinted, start == nil { start = y }
            if !tinted, let first = start {
                if y - first > Int(20 * scale) { runs.append(first...(y - 1)) }
                start = nil
            }
        }
        return runs
    }

    /// Where row `index` starts in the scroll view's content, estimated from
    /// the content height (rows are about the same height).
    private static func rowTop(_ index: Int, in scroll: NSScrollView) -> CGFloat {
        let height = scroll.documentView?.frame.height ?? 0
        return 800 + (height - 800) * CGFloat(index) / CGFloat(segmentCount)
    }

    private static func summary(_ times: [Double]) -> String {
        let sorted = times.sorted()
        func at(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        return String(format: "median %.1f ms, p95 %.1f ms, max %.1f ms", at(0.5), at(0.95), sorted.last ?? 0)
    }

    private static func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
    }

    /// The scroll view with the tallest content: the meeting detail's.
    static func transcriptScrollView(in view: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView,
               (scroll.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) {
                best = scroll
            }
            view.subviews.forEach(visit)
        }
        visit(view)
        return best
    }

    /// The long synthetic meeting; returns its id.
    private static func seed(store: MeetingStore) -> UUID {
        let phrases = [
            "Let's go through the schedule for next quarter.",
            "I think the second milestone is at risk, mostly because of the vendor timeline.",
            "Can we get a status update on the integration work?",
            "Sure. We finished the first pass last week and we're testing it now, with a few open questions about the data format that we still need to settle with the other team.",
            "Okay.",
            "That makes sense to me.",
            "Who owns the follow-up with the vendor?",
            "I can take that one and report back on Thursday.",
            "One more thing: the budget review moved to the fourteenth.",
            "Got it, I'll update the calendar invite.",
        ]
        let spacing = durationMs / segmentCount
        let segments = (0..<segmentCount).map { index in
            SpeakerTranscript.Segment(
                speaker: "S\((index * 7 + index / 3) % speakerCount + 1)",
                startMs: index * spacing,
                endMs: index * spacing + spacing - 300,
                text: phrases[(index * 3 + index / 5) % phrases.count]
            )
        }
        let record = MeetingRecord(
            createdAt: Date(),
            audioFile: nil,
            transcript: SpeakerTranscript(
                title: "Quarterly planning (synthetic)", startedAt: Date().addingTimeInterval(-7_200), durationMs: durationMs,
                language: "en", engine: .init(model: "large-v3-turbo", diarizer: "fluidaudio"),
                speakers: (1...speakerCount).map { .init(id: "S\($0)", name: $0 == 1 ? "Me" : nil) },
                segments: segments
            )
        )
        try? store.save(record)
        return record.id
    }
}
