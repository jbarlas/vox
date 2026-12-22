import AppKit
import SwiftUI
import VoxCore
import VoxKit

/// Offscreen renders of the Insights pane for design review, used by
/// `scripts/render-insights-snapshots.sh`:
///
///     VOX_HOME=<scratch> VoxApp --render-insights-snapshots <out-dir> [--seed-demo]
///
/// Nothing is shown on screen: the views are hosted in a window that is never
/// ordered in, then drawn with `cacheDisplay` (which, unlike `ImageRenderer`,
/// draws AppKit-backed controls such as segmented pickers and text fields).
/// `VOX_HOME` is required, so a render can never read or write the real
/// support directory; `--seed-demo` fills it with synthetic sessions first.
@MainActor
enum InsightsSnapshot {
    static let flag = "--render-insights-snapshots"

    struct Size {
        let name: String
        let width: CGFloat
        let height: CGFloat
    }

    static func runIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: flag) else { return false }
        guard let home = ProcessInfo.processInfo.environment["VOX_HOME"], !home.isEmpty else {
            FileHandle.standardError.write(Data("error: set VOX_HOME to a scratch directory\n".utf8))
            exit(2)
        }
        let output = URL(fileURLWithPath: arguments.count > index + 1 ? arguments[index + 1] : ".")
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let paths = VoxPaths(supportDirectory: URL(fileURLWithPath: home))
        try? FileManager.default.createDirectory(at: paths.supportDirectory, withIntermediateDirectories: true)
        if arguments.contains("--seed-demo") { seedDemo(paths: paths, legacy: false) }
        // As if just upgraded: every session backfilled from history, no app.
        if arguments.contains("--seed-legacy") { seedDemo(paths: paths, legacy: true) }
        var range = InsightsRange.week
        var suffix = ""
        if let at = arguments.firstIndex(of: "--range"), arguments.count > at + 1,
            let chosen = InsightsRange(rawValue: arguments[at + 1])
        {
            range = chosen
            suffix = "-\(chosen.rawValue)"
        }
        if arguments.contains("--expand") { suffix += "-expanded" }

        _ = NSApplication.shared
        var config = (try? ConfigStore(paths: paths).load()) ?? VoxConfig()
        // With analysed demo sessions, show the pane as it looks with the
        // LLM analysis on.
        if arguments.contains("--analysis") || arguments.contains("--recent") {
            config.insights = with(config.insights ?? InsightsConfig()) {
                $0.llmAnalysis = true
                // The demo's Messages sessions show "Text not kept".
                $0.excludedApps = [AppExclusion(
                    bundleID: "com.apple.MobileSMS", name: "Messages", excludeFromInsights: false, skipSessionHistory: true
                )]
            }
        }
        if arguments.contains("--privacy") {
            config.output.keepRecordings = .thirtyDays
            renderPrivacy(paths: paths, config: config, to: output)
            exit(0)
        }
        if arguments.contains("--check-hover-layout") {
            exit(checkHoverLayout(paths: paths, config: config) ? 0 : 1)
        }
        if arguments.contains("--recent") {
            renderRecentSessions(paths: paths, config: config, to: output)
            exit(0)
        }
        let sizes = [
            Size(name: "default", width: SettingsWindow.defaultSize.width, height: SettingsWindow.defaultSize.height),
            Size(name: "minimum", width: SettingsWindow.minimumSize.width, height: SettingsWindow.minimumSize.height),
            // The whole scrollable pane at the default width, for review.
            Size(name: "default-full", width: SettingsWindow.defaultSize.width, height: 1500),
            Size(name: "minimum-full", width: SettingsWindow.minimumSize.width, height: 1700),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for size in sizes {
                let model = InsightsModel(paths: paths, loadConfig: { config }, saveConfig: { _ in nil }, isDictating: { false })
                model.range = range
                if let at = arguments.firstIndex(of: "--expand"), arguments.count > at + 1 {
                    model.expandedCategory = arguments[at + 1]
                }
                model.refresh()
                waitUntil(timeout: 5) { model.report.totals.sessions > 0 }
                let name = "insights\(suffix)-\(size.name)-\(appearance == .darkAqua ? "dark" : "light").png"
                render(
                    SnapshotChrome(model: model),
                    size: CGSize(width: size.width, height: size.height),
                    appearance: appearance,
                    to: output.appendingPathComponent(name)
                )
                print(output.appendingPathComponent(name).path)
            }
        }
        // The Categories sheet on its own.
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let model = InsightsModel(paths: paths, loadConfig: { config }, saveConfig: { _ in nil }, isDictating: { false })
            let name = "categories-sheet-\(appearance == .darkAqua ? "dark" : "light").png"
            render(
                CategoriesSheet(model: model, isPresented: .constant(true)),
                size: CGSize(width: 440, height: 600), appearance: appearance, to: output.appendingPathComponent(name)
            )
            print(output.appendingPathComponent(name).path)
        }
        exit(0)
    }

    /// Recent sessions on its own, at the pane's content width for the
    /// default and minimum window and a wide one, in each of its states.
    private static func renderRecentSessions(paths: VoxPaths, config: VoxConfig, to output: URL) {
        let widths: [(String, CGFloat)] = [("default", 660), ("minimum", 520), ("wide", 1000)]
        enum State: String, CaseIterable {
            case rest, hover, hoverExpanded = "hover-expanded", expanded, original, raw, failed, notKept = "not-kept", search, searchOriginal = "search-original", focus, focusExpanded = "focus-expanded"
            // A kept recording: Play and Re-transcribe with…, then a run in
            // progress, a finished one beside the text, and a failed one.
            case recording, retranscribing, retranscribed, retranscribeFailed = "retranscribe-failed"
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for state in State.allCases {
                for (sizeName, width) in widths where state == .hover || state == .rest || state == .hoverExpanded || sizeName == "default" {
                    let model = InsightsModel(paths: paths, loadConfig: { config }, saveConfig: { _ in nil }, isDictating: { false })
                    model.previewModels = ["tiny.en", "base.en", "small.en"]
                    model.range = .month
                    model.refresh()
                    waitUntil(timeout: 5) { model.recent.contains { $0.text != nil } && !model.recordedSessions.isEmpty }
                    let items = model.recent.prefix(RecentSessionsCard.shown)
                    switch state {
                    case .rest:
                        break
                    case .hoverExpanded:
                        // The row the hover render hovers, expanded: Copy stays put.
                        model.expandedSession = items.dropFirst().first { $0.text != nil }?.id
                    case .hover:
                        model.previewHover = items.dropFirst().first { $0.text != nil }?.id
                    case .focus:
                        // Tabbed to with the keyboard.
                        model.previewFocus = items.dropFirst().first { $0.text != nil }?.id
                    case .focusExpanded:
                        model.expandedSession = items.dropFirst().first { $0.text != nil }?.id
                        model.previewFocus = model.expandedSession
                    case .expanded, .original:
                        model.expandedSession = items.first { $0.text?.showsSwitch == true && $0.analysis?.status == .analyzed }?.id
                        model.previewTab = state == .original ? .original : .pasted
                    case .raw:
                        model.expandedSession = items.first { $0.row.mode == "raw" && $0.text != nil }?.id
                    case .failed:
                        model.expandedSession = items.first { $0.text?.modeFailure != nil }?.id
                    case .notKept:
                        model.expandedSession = items.first { $0.textMissing != nil }?.id
                    case .searchOriginal:
                        // "weeks" is only in the chart-ticks row's original transcript.
                        model.searchQuery = "weeks"
                        model.searchChanged()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                        waitUntil(timeout: 5) { model.recent.allSatisfy { $0.text?.contains("weeks") ?? true } }
                        model.expandedSession = model.recent.dropFirst().first { $0.text?.matchesOnlyOriginal("weeks") == true }?.id
                    case .recording, .retranscribing, .retranscribed, .retranscribeFailed:
                        let item = items.first { model.recordedSessions.contains($0.id) && $0.text?.showsSwitch == true }
                        model.expandedSession = item?.id
                        if let item, let text = item.text {
                            let original = text.original ?? text.pasted
                            let state: Retranscription.State? = switch state {
                            case .retranscribing: .running
                            case .retranscribed: .done(DemoTopics.retranscribed(original))
                            case .retranscribeFailed: .failed("Model 'medium.en' is not installed. Run `vox models download medium.en` first.")
                            default: nil
                            }
                            if let state {
                                let name = if case .failed = state { "medium.en" } else { "small.en" }
                                model.retranscriptions[item.id] = Retranscription(model: name, state: state)
                            }
                        }
                    case .search:
                        model.searchQuery = "branch"
                        model.searchChanged()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                        waitUntil(timeout: 5) { model.recent.allSatisfy { $0.text?.contains("branch") ?? true } }
                    }
                    let name = "recent-\(state.rawValue)\(state == .hover || state == .rest || state == .hoverExpanded ? "-\(sizeName)" : "")-\(appearance == .darkAqua ? "dark" : "light").png"
                    // Enough rows to include the one shown expanded.
                    let target = model.expandedSession.flatMap { id in model.recent.firstIndex { $0.id == id } } ?? 0
                    let view = RecentSessionsCard(model: model, width: width, shown: max(7, target + 3))
                        .padding(16).frame(width: width + 32)
                    let probe = NSHostingView(rootView: view.environment(\.colorScheme, .light))
                    probe.frame = NSRect(x: 0, y: 0, width: width + 32, height: 10)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                    let height = min(probe.fittingSize.height, 2600)
                    render(view, size: CGSize(width: width + 32, height: height), appearance: appearance, to: output.appendingPathComponent(name))
                    print(output.appendingPathComponent(name).path)
                }
            }
        }
    }

    /// Insights › Privacy & data, whole form, light and dark: Recordings on
    /// with synthetic recordings kept.
    private static func renderPrivacy(paths: VoxPaths, config: VoxConfig, to output: URL) {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let model = InsightsModel(paths: paths, loadConfig: { config }, saveConfig: { _ in nil }, isDictating: { false })
            model.refresh()
            waitUntil(timeout: 5) { model.recordingUsage.count > 0 }
            let name = "privacy-\(appearance == .darkAqua ? "dark" : "light").png"
            render(
                InsightsPrivacyView(model: model, onBack: {}).padding(20),
                size: CGSize(width: SettingsWindow.defaultSize.width, height: 1900),
                appearance: appearance,
                to: output.appendingPathComponent(name)
            )
            print(output.appendingPathComponent(name).path)
        }
    }

    /// Offscreen layout checks for Recent sessions rows, at the default,
    /// minimum and wide widths; prints each failure.
    /// - Hovering a row never moves or re-wraps its text.
    /// - Copy sits in the same slot collapsed-and-hovered as expanded.
    private static func checkHoverLayout(paths: VoxPaths, config: VoxConfig) -> Bool {
        final class Frames {
            var text: [UUID: CGRect] = [:]
            var slot: [UUID: CGRect] = [:]
        }
        let model = InsightsModel(paths: paths, loadConfig: { config }, saveConfig: { _ in nil }, isDictating: { false })
        model.range = .month
        model.refresh()
        waitUntil(timeout: 5) { model.recent.contains { $0.text != nil } }
        let rows = Array(model.recent.prefix(10))
        var ok = true
        func fail(_ message: String) { ok = false; print(message) }
        func settle(_ hosting: NSView) {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            hosting.layoutSubtreeIfNeeded()
        }
        var checked = 0
        for width: CGFloat in [660, 520, 1000] {
            model.previewHover = nil
            model.expandedSession = nil
            let frames = Frames()
            let view = RecentSessionsCard(model: model, width: width, shown: rows.count)
                .frame(width: width)
                .onPreferenceChange(RowTextFrameKey.self) { frames.text = $0 }
                .onPreferenceChange(CopySlotFrameKey.self) { frames.slot = $0 }
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: 2400)
            settle(hosting)
            let rest = frames.text
            for row in rows {
                model.previewHover = row.id
                settle(hosting)
                let hoverSlot = frames.slot[row.id]
                if rest[row.id] == nil || frames.text[row.id] != rest[row.id] {
                    fail("width \(Int(width)): hover moved row text \(String(describing: rest[row.id])) -> \(String(describing: frames.text[row.id]))")
                }
                // The keyboard-focus ring is drawn over the row, never in it.
                model.previewHover = nil
                model.previewFocus = row.id
                settle(hosting)
                if frames.text[row.id] != rest[row.id] {
                    fail("width \(Int(width)): focus ring moved row text \(String(describing: rest[row.id])) -> \(String(describing: frames.text[row.id]))")
                }
                model.previewFocus = nil
                model.previewHover = nil
                model.expandedSession = row.id
                settle(hosting)
                if row.text != nil, hoverSlot == nil || frames.slot[row.id] != hoverSlot {
                    fail("width \(Int(width)): Copy moved when expanding, \(String(describing: hoverSlot)) -> \(String(describing: frames.slot[row.id]))")
                }
                model.expandedSession = nil
                settle(hosting)
                checked += 1
            }
        }
        print(ok
            ? "row checks: \(checked) rows: text frame identical hovered and not; Copy identical hovered and expanded"
            : "row checks: FAILED")
        return ok
    }

    private static func waitUntil(timeout: TimeInterval, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        // Let the published values reach the views.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    private static func render<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name, to url: URL) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        // An opaque window background under the (partly translucent) views.
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(bitmap)
        let flattened = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: bitmap.pixelsWide, pixelsHigh: bitmap.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        flattened.size = host.bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: flattened)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: host.bounds.size).fill()
        }
        image.draw(in: NSRect(origin: .zero, size: host.bounds.size))
        NSGraphicsContext.restoreGraphicsState()
        try? flattened.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Synthetic sessions only: 45 days, older ones backfilled from history
    /// (no app, as on a real upgrade), the last 10 days dictated with the
    /// hotkey into a handful of apps.
    private static func seedDemo(paths: VoxPaths, legacy: Bool) {
        let store = InsightsStore(paths: paths)
        guard store.rows().isEmpty else { return }
        let apps = [
            AppRef(bundleID: "com.tinyspeck.slackmacgap", name: "Slack"),
            AppRef(bundleID: "com.apple.mail", name: "Mail"),
            AppRef(bundleID: "com.microsoft.VSCode", name: "Code"),
            AppRef(bundleID: "com.apple.Notes", name: "Notes"),
            AppRef(bundleID: "com.apple.Terminal", name: "Terminal"),
            // Set to "Don't keep in session history" in the demo config.
            AppRef(bundleID: "com.apple.MobileSMS", name: "Messages"),
        ]
        let history = SessionHistory(paths: paths, limit: nil)
        var generator = SeededGenerator(seed: 42)
        let now = Date()
        for day in 0..<45 {
            let sessions = day % 6 == 5 ? 0 : Int.random(in: 1...6, using: &generator)
            for index in 0..<sessions {
                // Today's sessions are minutes old (so Today has data even
                // just after midnight); earlier days start in the evening.
                let started = day == 0
                    ? now.addingTimeInterval(-Double(index + 1) * 240)
                    : Calendar.current.date(byAdding: .minute, value: -(day * 1440 + 60 + index * 37), to: now)!
                let words = Int.random(in: 8...180, using: &generator)
                let wpm = Double.random(in: 105...175, using: &generator)
                let audioMs = Int(Double(words) / wpm * 60_000) + 1500
                let recent = !legacy && day < 10
                let app = recent ? apps[Int.random(in: 0..<apps.count, using: &generator)] : nil
                let rawMode = app?.name == "Terminal"
                let row = InsightsRow(
                    startedAt: started,
                    audioMs: audioMs,
                    stopReason: .manual,
                    silenceTimeoutMs: 1500,
                    words: words,
                    rawWords: words + Int.random(in: 0...6, using: &generator),
                    fillers: Int.random(in: 0...4, using: &generator),
                    app: app,
                    source: recent ? .hotkey : .backfill,
                    mode: recent && !rawMode ? "smooth" : "raw",
                    modeKind: recent && !rawMode ? .llm : .raw
                )
                try? store.append(row)
                let sample = DemoTopics.samples[Int.random(in: 0..<DemoTopics.samples.count, using: &generator)]
                // Two in three recent sessions have a synthetic analysis.
                if recent, Int.random(in: 0..<3, using: &generator) > 0 {
                    try? store.appendAnalysis(DemoTopics.record(id: row.id, sample: sample, using: &generator))
                }
                // Session history holds the last 10 days' text (older
                // sessions show "not kept"), except for Messages.
                if recent, app?.name != "Messages" {
                    let failed = !rawMode && Int.random(in: 0..<12, using: &generator) == 0
                    try? history.append(SessionEntry(
                        id: row.id, startedAt: started, transcript: rawMode || failed ? sample.raw : sample.pasted,
                        rawTranscript: sample.raw, mode: row.mode ?? "raw", modeKind: row.modeKind, model: "base.en",
                        success: !failed, errorCode: failed ? .llm : nil,
                        errorMessage: failed ? "Mode 'smooth' failed: the LLM endpoint wasn't reachable" : nil,
                        createdAt: started
                    ))
                    // The last few days also keep a recording: a synthetic
                    // tone, never anyone's voice.
                    if day < 4 { keepSyntheticRecording(id: row.id, seconds: Double(audioMs) / 1000, paths: paths) }
                }
            }
        }
    }
}

/// A sine tone the length of the dictation, encoded like a real kept
/// recording.
private func keepSyntheticRecording(id: UUID, seconds: Double, paths: VoxPaths) {
    let count = Int(min(seconds, 20) * PCMAudio.sampleRate)
    let samples = (0..<count).map { Float(sin(2 * Double.pi * 220 * Double($0) / PCMAudio.sampleRate) * 0.2) }
    let store = RecordingStore(paths: paths)
    let encoded = FileManager.default.temporaryDirectory.appendingPathComponent("vox-demo-\(id.uuidString).aac")
    defer { try? FileManager.default.removeItem(at: encoded) }
    guard (try? RecordingEncoder.writeAAC(PCMAudio(samples: samples), to: encoded)) != nil else { return }
    try? store.importFile(at: encoded, id: id)
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The Settings window's split view with only the Insights pane, so a render
/// needs no `AppState` (which would start the hotkey and audio engine).
private struct SnapshotChrome: View {
    @ObservedObject var model: InsightsModel

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: .constant(SettingsSection.insights as SettingsSection?)) {
                ForEach(SettingsSection.Group.allCases) { group in
                    Section(group.title) {
                        ForEach(group.sections) { section in
                            Label(section.title, systemImage: section.systemImage).tag(section)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            InsightsPane(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private func with<T>(_ value: T, _ mutate: (inout T) -> Void) -> T {
    var copy = value
    mutate(&copy)
    return copy
}

/// Synthetic topics and summaries for the demo data, deliberately as
/// specific as a small model's free-form topics tend to be.
enum DemoTopics {
    /// A stand-in "other model" output for an original transcript: the same
    /// words with a few plausible differences (fillers dropped, one word
    /// misheard, a compound split).
    static func retranscribed(_ original: String) -> String {
        var words = original.split(separator: " ").map(String.init)
        words.removeAll { ["um", "uh"].contains($0.lowercased()) }
        if let index = words.firstIndex(where: { $0.count > 5 && $0.allSatisfy(\.isLetter) }) {
            words[index] = words[index].lowercased() == "feature" ? "future" : String(words[index].dropLast()) + "s"
        }
        if let index = words.firstIndex(where: { $0.lowercased() == "on" }) { words[index] = "in" }
        return words.joined(separator: " ")
    }

    struct Sample {
        let topic: String
        let summary: String
        let category: String

        /// Synthetic dictated text: as pasted (after Smooth), and as heard.
        var pasted: String { DemoTopics.texts[topic]?.pasted ?? summary }
        var raw: String { DemoTopics.texts[topic]?.raw ?? summary }
    }

    static let texts: [String: (pasted: String, raw: String)] = [
        "swift build errors": ("Why does the Swift build fail after I rebased the feature branch onto main? The error is in the Package.resolved file.", "um so why does the swift build fail after I rebased the feature branch onto main, like the error is in the package dot resolved file"),
        "git rebase": ("To rebase the feature branch, check out the branch, run git fetch, then git rebase origin/main and fix any conflicts.", "so to rebase the feature branch you check out the branch run git fetch then git rebase origin main and uh fix any conflicts"),
        "terminal command": ("Can you tail the deploy logs on staging and tell me what's failing?", "can you tail the deploy logs on staging and tell me what's failing"),
        "code review reply": ("Good catch on the chart ticks. I've switched them to whole days, so the labels no longer overlap.", "good catch on the chart ticks I've switched them to whole weeks no whole days so the labels no longer overlap"),
        "slack reply": ("Hey Alex, the fix is merged and will ship tomorrow morning.", "hey alex the fix is merged and will ship tonight sorry tomorrow morning"),
        "email to landlord": ("Hi Mr. Patel,\n\nJust confirming the boiler service is on Thursday the 10th; any time after 9 works. Is there somewhere the engineer can park?\n\nThanks,\nSam", "hi mr patel just confirming the boiler service is on thursday the ninth no sorry the tenth any time after nine works um is there somewhere the engineer can park thanks sam"),
        "thank you note": ("Thanks so much for covering the on-call shift last night, Jordan. I owe you one.", "thanks so much for covering the on call shift last night jordan I owe you one"),
        "weekly plan": ("Priorities for next week:\n1. Ship the beta.\n2. Fix onboarding.\n3. Book the offsite.", "priorities for next week ship the beta fix onboarding and uh book the offsite"),
        "todo list": ("Add to my to-do list: buy groceries, and call the dentist about Thursday.", "add to my to do list buy groceries and um call the dentist about thursday"),
        "project readme": ("To set up the project, install the toolchain, run make setup, then make test to check everything works.", "to set up the project install the toolchain run make setup then make test to check everything works"),
        "blog draft": ("Blog post outline: why local dictation, how the pipeline works, and what we learned tuning small models.", "blog post outline why local dictation how the pipeline works and what we learned tuning small models"),
        "standup notes": ("Yesterday I finished the chart fix. Today I'm on the categories PR. Blocked on the signing certificate.", "yesterday I finished the chart fix today I'm on the categories PR and I'm blocked on the uh signing certificate"),
        "meeting summary": ("Design review decisions: keep two-line rows, move rating into a details view, and revisit the charts next week.", "so the design review decisions keep two line rows move rating into a details view and revisit the charts next week"),
        "model comparison": ("Compare the two local models for speed and accuracy on short dictations, twenty of each.", "compare the two local models for speed and accuracy on short dictations maybe twenty of each"),
        "rental listing": ("Bright two-bedroom flat near the station, newly painted, available from March, 1,450 a month.", "bright two bedroom flat near the station newly painted available from march fourteen fifty a month"),
        "invoice follow-up": ("Hi Dana, just following up on invoice 1042 from last month. Could you let me know when it will be paid?", "hi dana just following up on invoice ten forty two from last month could you let me know when it will be paid"),
        "dinner plans": ("Want to get dinner Friday at 7? I can book a table at the Italian place.", "want to get dinner friday at seven I can book a table at the italian place"),
    ]

    static let samples: [Sample] = [
        Sample(topic: "swift build errors", summary: "Asks why the Swift build fails after the rebase.", category: "Coding & tools"),
        Sample(topic: "git rebase", summary: "Explains how to rebase the feature branch onto main.", category: "Coding & tools"),
        Sample(topic: "terminal command", summary: "Dictates a command to tail the deploy logs.", category: "Coding & tools"),
        Sample(topic: "code review reply", summary: "Replies to a review comment about the chart ticks.", category: "Coding & tools"),
        Sample(topic: "slack reply", summary: "Tells a teammate the fix will ship tomorrow.", category: "Email & messages"),
        Sample(topic: "email to landlord", summary: "Emails the landlord about the boiler service date.", category: "Email & messages"),
        Sample(topic: "thank you note", summary: "Thanks a colleague for covering the on-call shift.", category: "Email & messages"),
        Sample(topic: "weekly plan", summary: "Lists three priorities for the coming week.", category: "Planning & tasks"),
        Sample(topic: "todo list", summary: "Adds groceries and a dentist call to the to-do list.", category: "Planning & tasks"),
        Sample(topic: "project readme", summary: "Drafts the setup section of a project README.", category: "Docs & writing"),
        Sample(topic: "blog draft", summary: "Outlines a blog post about local dictation.", category: "Docs & writing"),
        Sample(topic: "standup notes", summary: "Notes what was done yesterday and what is blocked.", category: "Meetings & notes"),
        Sample(topic: "meeting summary", summary: "Summarises decisions from the design review meeting.", category: "Meetings & notes"),
        Sample(topic: "model comparison", summary: "Compares two local models for speed and quality.", category: "Research"),
        Sample(topic: "rental listing", summary: "Describes a flat for a rental listing.", category: "Property & business"),
        Sample(topic: "invoice follow-up", summary: "Chases an unpaid invoice from last month.", category: "Property & business"),
        Sample(topic: "dinner plans", summary: "Suggests a time and place for Friday dinner.", category: "Personal"),
    ]

    /// One in four analysed before categories existed (no category: keyword
    /// fallback); the rest categorised by the LLM, about one in eight of
    /// those differently from the keyword rules; a few moved by hand.
    static func record<G: RandomNumberGenerator>(id: UUID, sample: Sample, using generator: inout G) -> AnalysisRecord {
        var record = AnalysisRecord(id: id, status: .analyzed, topic: sample.topic, summary: sample.summary, llmModel: "phi4-mini")
        let roll = Int.random(in: 0..<8, using: &generator)
        if roll >= 2 {
            record.category = roll == 7 ? "Research" : sample.category
            record.categorySource = .llm
        }
        // About one in twelve moved by hand: the model's misses.
        if roll >= 2, Int.random(in: 0..<12, using: &generator) == 0 {
            record.categoryVerdict = false
            record.categoryJudged = record.category
            record.category = sample.category == record.category ? "Docs & writing" : sample.category
            record.categorySource = .user
        }
        return record
    }
}
