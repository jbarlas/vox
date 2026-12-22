import AppKit
import SwiftUI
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
        if arguments.contains("--analysis") {
            config.insights = with(config.insights ?? InsightsConfig()) { $0.llmAnalysis = true }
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
        ]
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
                let row = InsightsRow(
                    startedAt: started,
                    audioMs: audioMs,
                    stopReason: .manual,
                    silenceTimeoutMs: 1500,
                    words: words,
                    rawWords: words + Int.random(in: 0...6, using: &generator),
                    fillers: Int.random(in: 0...4, using: &generator),
                    app: recent ? apps[Int.random(in: 0..<apps.count, using: &generator)] : nil,
                    source: recent ? .hotkey : .backfill,
                    mode: "raw",
                    modeKind: .raw
                )
                try? store.append(row)
                // Two in three recent sessions have a synthetic analysis.
                if recent, Int.random(in: 0..<3, using: &generator) > 0 {
                    let sample = DemoTopics.samples[Int.random(in: 0..<DemoTopics.samples.count, using: &generator)]
                    try? store.appendAnalysis(DemoTopics.record(id: row.id, sample: sample, using: &generator))
                }
            }
        }
    }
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
    struct Sample {
        let topic: String
        let summary: String
        let category: String
    }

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
    /// those differently from the keyword rules; a few spot-check marks.
    static func record<G: RandomNumberGenerator>(id: UUID, sample: Sample, using generator: inout G) -> AnalysisRecord {
        var record = AnalysisRecord(id: id, status: .analyzed, topic: sample.topic, summary: sample.summary, llmModel: "phi4-mini")
        let roll = Int.random(in: 0..<8, using: &generator)
        if roll >= 2 {
            record.category = roll == 7 ? "Research" : sample.category
            record.categorySource = .llm
        }
        if Int.random(in: 0..<4, using: &generator) == 0 {
            record.categoryVerdict = roll != 7
            record.topicVerdict = true
            record.summaryVerdict = Int.random(in: 0..<5, using: &generator) > 0
        }
        return record
    }
}
