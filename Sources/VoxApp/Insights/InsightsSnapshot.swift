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
        if arguments.contains("--check-destructive-alerts") {
            exit(checkDestructiveAlerts(to: output) ? 0 : 1)
        }
        if arguments.contains("--check-window-presence") {
            exit(checkWindowPresence(paths: paths) ? 0 : 1)
        }
        if let at = arguments.firstIndex(of: "--check-meetings-import"), arguments.count > at + 1 {
            exit(MeetingsSnapshot.checkImport(paths: paths, file: URL(fileURLWithPath: arguments[at + 1])) ? 0 : 1)
        }
        if arguments.contains("--check-meetings-scroll") {
            exit(MeetingsScrollCheck.run(paths: paths, to: output) ? 0 : 1)
        }
        if arguments.contains("--meetings") {
            MeetingsSnapshot.render(paths: paths, to: output)
            exit(0)
        }
        if arguments.contains("--window") {
            renderWindow(paths: paths, to: output)
            exit(0)
        }
        let sizes = [
            Size(name: "default", width: VoxWindow.defaultSize.width, height: VoxWindow.defaultSize.height),
            Size(name: "minimum", width: VoxWindow.minimumSize.width, height: VoxWindow.minimumSize.height),
            // The whole scrollable pane at the default width, for review.
            Size(name: "default-full", width: VoxWindow.defaultSize.width, height: 1500),
            Size(name: "minimum-full", width: VoxWindow.minimumSize.width, height: 1700),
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
            // Flagged as wrong: a collapsed row, expanded with its issue, and the sheet.
            case flagged, flaggedExpanded = "flagged-expanded", flagSheet = "flag-sheet"
            // Ideal outputs: a row with one saved (and another marked, in
            // the collapsed list), and Edit as Ideal… open.
            case ideal, idealEdit = "ideal-edit"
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
                    var flaggedID: UUID?
                    defer { if let flaggedID { try? IssueStore(paths: paths).unflag(flaggedID) } }
                    switch state {
                    case .flagged, .flaggedExpanded:
                        // Flagged through the real store, in the scratch VOX_HOME.
                        let item = items.dropFirst().first { model.recordedSessions.contains($0.id) && $0.text?.showsSwitch == true }
                        if let item, (try? IssueStore(paths: paths).flag(item.id, said: DemoTopics.flagSaid(item.text?.original ?? ""), app: item.row.app?.bundleID)) != nil {
                            flaggedID = item.id
                            model.recordingsDidChange()
                            waitUntil(timeout: 5) { model.issues[item.id] != nil }
                            if state == .flaggedExpanded { model.expandedSession = item.id }
                        }
                    case .flagSheet:
                        guard let item = items.first(where: { model.recordedSessions.contains($0.id) && $0.text != nil }) else { continue }
                        let name = "recent-flag-sheet-\(appearance == .darkAqua ? "dark" : "light").png"
                        let sheet = FlagSheet(model: model, item: item)
                        let probe = NSHostingView(rootView: sheet)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                        render(sheet, size: CGSize(width: 460, height: probe.fittingSize.height), appearance: appearance, to: output.appendingPathComponent(name))
                        print(output.appendingPathComponent(name).path)
                        continue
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
                    case .ideal, .idealEdit:
                        let smooth = items.filter { $0.text?.showsSwitch == true && $0.text?.modeFailure == nil && $0.row.modeKind == .llm }
                        let item = smooth.first
                        model.expandedSession = item?.id
                        if state == .ideal {
                            seedIdeal(item, edit: true, paths: paths)
                            seedIdeal(smooth.dropFirst().first, edit: false, paths: paths)
                            model.recordingsDidChange()
                            waitUntil(timeout: 5) { model.ideals.count >= 2 }
                        } else {
                            _ = try? GoldStore(paths: paths).removeAll()
                            model.recordingsDidChange()
                            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                            model.previewIdealEdit = item?.id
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

    /// Saves a synthetic ideal for a demo row in the scratch `VOX_HOME`:
    /// the delivered text, or (`edit`) a lightly edited version of it.
    private static func seedIdeal(_ item: InsightsSessionItem?, edit: Bool, paths: VoxPaths) {
        guard let item, let text = item.text else { return }
        let ideal = edit ? text.pasted.replacingOccurrences(of: ".", with: "!", options: [.backwards, .anchored]) : text.pasted
        let gold = GoldCase(
            id: item.id, raw: text.original ?? text.pasted, ideal: edit && ideal == text.pasted ? ideal + " Thanks." : ideal,
            source: edit ? .edited : .marked, mode: item.row.mode ?? "smooth", app: item.row.app
        )
        _ = try? GoldStore(paths: paths).save(gold, begunAt: EraseGeneration(paths: paths).capture())
    }

    /// Vox window › Privacy & data, the whole pane, light and dark:
    /// Recordings on, with synthetic recordings kept. Writes that setting to
    /// the scratch `VOX_HOME`'s config.json (the pane reads `AppState`).
    private static func renderPrivacy(paths: VoxPaths, config: VoxConfig, to output: URL) {
        try? ConfigStore(paths: paths).save(config)
        let state = AppState(paths: paths, tracksApps: false)
        state.insights.refresh()
        waitUntil(timeout: 5) { state.insights.recordingUsage.count > 0 }
        // One dictation flagged as wrong, so Flagged clips shows.
        if let id = state.insights.recent.first(where: { state.insights.recordedSessions.contains($0.id) })?.id {
            _ = try? IssueStore(paths: paths).flag(id)
            state.insights.recordingsDidChange()
            waitUntil(timeout: 5) { state.insights.flaggedClipUsage.count > 0 }
        }
        // One ideal, a scored output and a blind pick (synthetic), so Ideal
        // outputs and Evaluation results show.
        if let item = state.insights.recent.first(where: { $0.text != nil }), let text = item.text {
            let stamp = EraseGeneration(paths: paths).capture()
            let gold = GoldCase(id: item.id, raw: text.original ?? text.pasted, ideal: text.pasted, source: .marked, mode: "smooth")
            _ = try? GoldStore(paths: paths).save(gold, begunAt: stamp)
            if let saved = GoldStore(paths: paths).cases().first {
                let output = EvalOutput(
                    candidateKey: "smooth|demo:1b|0", caseID: saved.id, caseRevision: saved.revision, output: text.pasted, error: nil,
                    latencyMs: 900, score: nil, ranAt: Date()
                )
                _ = try? EvalResultsStore(paths: paths).record([output], keepingCases: [saved.id], begunAt: stamp)
                _ = try? PickStore(paths: paths).add(
                    ComparePick(caseID: saved.id, caseRevision: saved.revision, leftKey: "a", rightKey: "b", verdict: .left), begunAt: stamp
                )
            }
            state.insights.recordingsDidChange()
            waitUntil(timeout: 5) { state.insights.evalPickCount > 0 }
        }
        VoxTheme.offscreenRender = true
        defer { VoxTheme.offscreenRender = false }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let url = output.appendingPathComponent("privacy-\(appearance == .darkAqua ? "dark" : "light").png")
            render(
                VoxWindowView(state: state, pinned: .privacy),
                size: CGSize(width: VoxWindow.defaultSize.width, height: 2000),
                appearance: appearance,
                to: url,
                hiddenTitleBar: true,
                desktop: true
            )
            print(url.path)
        }
        // The analysis queue waiting for a quiet moment, with a custom
        // analysis model (its endpoint fields showing).
        state.insights.previewQueueState(.waiting([
            .recentDictation(secondsLeft: 84),
            .modelWouldEvict(analysisModel: "phi4-mini", residentModels: ["gemma4:26b"]),
        ]))
        _ = state.insights.updateSettings { $0.llmAnalysis = true; $0.analysisModelSource = .custom }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let url = output.appendingPathComponent("privacy-waiting-\(appearance == .darkAqua ? "dark" : "light").png")
            render(
                VoxWindowView(state: state, pinned: .privacy),
                size: CGSize(width: VoxWindow.defaultSize.width, height: 2000),
                appearance: appearance,
                to: url,
                hiddenTitleBar: true,
                desktop: true
            )
            print(url.path)
        }
    }

    /// The whole Vox window on each section, and the popover, light and
    /// dark. Real Liquid Glass only draws on screen, so the script sets
    /// `VOX_NO_GLASS=1` and these show the macOS 13–15 fallback look, over a
    /// synthetic wallpaper standing in for the blurred desktop (a behind-
    /// window material is blank offscreen).
    private static func renderWindow(paths: VoxPaths, to output: URL) {
        VoxTheme.offscreenRender = true
        defer { VoxTheme.offscreenRender = false }
        let state = AppState(paths: paths, tracksApps: false)
        state.insights.range = .month
        state.insights.refresh()
        waitUntil(timeout: 5) { state.insights.recent.contains { $0.text != nil } }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for section in VoxSection.allCases {
                let url = output.appendingPathComponent("window-\(section.rawValue)-\(scheme).png")
                render(
                    VoxWindowView(state: state, pinned: section), size: VoxWindow.defaultSize, appearance: appearance,
                    to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
            }
            // Modes again on an LLM mode, for the prompt editor and fields.
            // (Selection starts on the default mode; this writes only the
            // scratch VOX_HOME's config.)
            let defaultMode = state.config.defaultMode
            if state.config.modes.contains(where: { $0.name == "smooth" }) {
                _ = state.save { $0.defaultMode = "smooth" }
                let url = output.appendingPathComponent("window-modes-llm-\(scheme).png")
                render(
                    VoxWindowView(state: state, pinned: .modes), size: VoxWindow.defaultSize, appearance: appearance,
                    to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
                _ = state.save { $0.defaultMode = defaultMode }
            }
            // Privacy & data at full height, down to the endpoint override.
            do {
                let url = output.appendingPathComponent("window-privacy-full-\(scheme).png")
                render(
                    VoxWindowView(state: state, pinned: .privacy), size: CGSize(width: VoxWindow.defaultSize.width, height: 2300),
                    appearance: appearance, to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
            }
            // General at full height with the pill and live preview on, for
            // the On screen and Live preview cards (scratch config only).
            do {
                let saved = (state.config.feedback.showPill, state.config.livePreview)
                if let error = state.save({
                    $0.feedback.showPill = true
                    $0.livePreview = LivePreviewConfig(enabled: true)
                }) { print("general-full: save failed: \(error)") }
                let url = output.appendingPathComponent("window-general-full-\(scheme).png")
                render(
                    VoxWindowView(state: state, pinned: .general), size: CGSize(width: VoxWindow.defaultSize.width, height: 2400),
                    appearance: appearance, to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
                _ = state.save {
                    $0.feedback.showPill = saved.0
                    $0.livePreview = saved.1
                }
            }
            // Increase Contrast (System Settings › Accessibility › Display):
            // the panes where drawn controls sit on cards.
            let contrast: NSAppearance.Name = appearance == .darkAqua ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua
            // Scoped, so the popover below renders without it.
            do {
                VoxTheme.forceIncreasedContrast = true
                defer { VoxTheme.forceIncreasedContrast = false }
                for section in [VoxSection.modes, .appModes, .output, .privacy] {
                    let url = output.appendingPathComponent("window-\(section.rawValue)-\(scheme)-contrast.png")
                    render(
                        VoxWindowView(state: state, pinned: section), size: VoxWindow.defaultSize, appearance: contrast,
                        to: url, hiddenTitleBar: true, desktop: true
                    )
                    print(url.path)
                }
            }
            let popover = PopoverView(state: state)
            let probe = NSHostingView(rootView: popover)
            probe.frame = NSRect(x: 0, y: 0, width: 320, height: 10)
            let url = output.appendingPathComponent("popover-\(scheme).png")
            render(popover, size: CGSize(width: 320, height: probe.fittingSize.height), appearance: appearance, to: url)
            print(url.path)
            // With a last app and a last dictation, then with a one-time
            // mode pick (the chip reads "next only" with ✕).
            for (name, pick) in [("full", nil), ("next-only", "email" as String?)] {
                let full = AppState(paths: paths, tracksApps: false)
                full.pinPopoverStateForRender(
                    app: AppRef(bundleID: "com.tinyspeck.slackmacgap", name: "Slack"),
                    transcript: "Hey team, the release is tomorrow night at 9, so please don't merge anything after 6 unless it's a fix.",
                    pickedMode: pick
                )
                let view = PopoverView(state: full)
                let fullProbe = NSHostingView(rootView: view)
                fullProbe.frame = NSRect(x: 0, y: 0, width: 320, height: 10)
                let fullURL = output.appendingPathComponent("popover-\(name)-\(scheme).png")
                render(view, size: CGSize(width: 320, height: fullProbe.fittingSize.height), appearance: appearance, to: fullURL)
                print(fullURL.path)
            }
        }
        renderMissingPermissions(paths: paths, to: output)
    }

    /// The Accessibility and Microphone warnings after Grant…, with their
    /// "already listed" hints, on a separate state so the renders above keep
    /// whatever this Mac really has granted.
    private static func renderMissingPermissions(paths: VoxPaths, to output: URL) {
        let state = AppState(paths: paths, tracksApps: false)
        let destination = state.config.output.destination
        _ = state.save { $0.output.destination = .autoPaste }
        defer { _ = state.save { $0.output.destination = destination } }
        state.pinMissingPermissionsForRender()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for section in [VoxSection.output, .general] {
                let url = output.appendingPathComponent("window-\(section.rawValue)-permissions-\(scheme).png")
                render(
                    VoxWindowView(state: state, pinned: section), size: VoxWindow.defaultSize, appearance: appearance,
                    to: url, hiddenTitleBar: true, desktop: true
                )
                print(url.path)
            }
            let popover = PopoverView(state: state)
            let probe = NSHostingView(rootView: popover)
            probe.frame = NSRect(x: 0, y: 0, width: 320, height: 10)
            let url = output.appendingPathComponent("popover-permissions-\(scheme).png")
            render(popover, size: CGSize(width: 320, height: probe.fittingSize.height), appearance: appearance, to: url)
            print(url.path)
        }
    }

    /// The confirmations before a permanent delete: critical style, Cancel
    /// first (the default button, Return) and the destructive button never
    /// the default. Renders each alert, light and dark.
    private static func checkDestructiveAlerts(to output: URL) -> Bool {
        var ok = true
        let cases: [(String, DestructiveConfirmation)] = [
            ("clear-history", .clearHistory(entries: 42, recordings: 7)),
            ("trim-history", .trimHistory(limit: 40, entries: 42)),
            ("delete-recordings", .deleteRecordings(count: 7, bytes: 210_000)),
            ("stop-keeping-recordings", .stopKeepingRecordings(count: 7, bytes: 210_000)),
            ("delete-insights", .deleteInsightsData),
            ("delete-summaries", .deleteSummaries),
            ("delete-history-backups", .deleteHistoryBackups),
            ("forget-app", .forgetApp("Slack")),
        ]
        for (name, confirmation) in cases {
            let alert = DestructiveAlert.make(confirmation)
            let buttons = alert.buttons
            func expect(_ condition: Bool, _ step: String) {
                if !condition { ok = false; print("\(name): \(step): failed") }
            }
            expect(alert.alertStyle == .critical, "critical style")
            expect(buttons.count == 2, "two buttons")
            expect(buttons.first?.title == DestructiveConfirmation.cancelTitle && buttons.first?.keyEquivalent == "\r", "Cancel is the default button")
            expect(buttons.last?.title == confirmation.confirmTitle && buttons.last?.hasDestructiveAction == true, "destructive button")
            expect(buttons.last?.keyEquivalent != "\r", "destructive button isn't the default")
            // Escape (and ⌘.) cancel; Return isn't taken by the monitor (it
            // goes to Cancel, the default button).
            func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent? {
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: alert.window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
                )
            }
            expect(key("\u{1b}", code: 53).flatMap { DestructiveAlert.escapeResponse(to: $0, in: alert) } == .alertFirstButtonReturn, "Escape cancels")
            expect(key(".", code: 47, flags: .command).flatMap { DestructiveAlert.escapeResponse(to: $0, in: alert) } == .alertFirstButtonReturn, "⌘. cancels")
            expect(key("\r", code: 36).flatMap { DestructiveAlert.escapeResponse(to: $0, in: alert) } == nil, "Return left to the default button")
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                alert.window.appearance = NSAppearance(named: appearance)
                alert.layout()
                guard let view = alert.window.contentView,
                    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                // Flatten onto the panel colour: the content view draws no
                // window background, so dark text would sit on transparency.
                guard let flat = view.bitmapImageRepForCachingDisplay(in: view.bounds),
                    let context = NSGraphicsContext(bitmapImageRep: flat)
                else { continue }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                NSColor(white: appearance == .darkAqua ? 0.19 : 0.96, alpha: 1).setFill()
                NSRect(origin: .zero, size: flat.size).fill()
                bitmap.draw(in: NSRect(origin: .zero, size: flat.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                let url = output.appendingPathComponent("alert-\(name)-\(appearance == .darkAqua ? "dark" : "light").png")
                try? flat.representation(using: .png, properties: [:])?.write(to: url)
                print(url.path)
            }
        }
        print(ok ? "destructive alerts: \(cases.count) alerts critical, Cancel default, Escape cancels, destructive button styled" : "destructive alerts: FAILED")
        return ok
    }

    /// Drives the real `VoxWindowController` and its window — never ordered
    /// in — through open / reopen / close cycles with a recording host, and
    /// checks the activation-policy calls, the window's chrome, and that a
    /// saved frame survives a reopen. Prints each failure.
    private static func checkWindowPresence(paths: VoxPaths) -> Bool {
        final class RecordingHost: ActivationHost {
            var isActive = true
            var calls: [String] = []
            func setActivationPolicy(_ policy: WindowPresence.Policy) { calls.append("policy \(policy)") }
            func activateSelf() { calls.append("activate self") }
            func yieldActivation() { calls.append("yield activation") }
            func closeAuxiliaryWindows() { calls.append("close auxiliary") }
        }
        var ok = true
        func expect(_ got: [String], _ want: [String], _ step: String) {
            if got != want { ok = false; print("\(step): got \(got), want \(want)") }
        }
        func expect(_ condition: Bool, _ step: String) {
            if !condition { ok = false; print("\(step): failed") }
        }
        let defaults = UserDefaults.standard
        let frameKey = "NSWindow Frame \(VoxWindowController.autosaveName)"
        let savedSection = defaults.object(forKey: VoxWindowView.sectionKey)
        defaults.removeObject(forKey: frameKey)
        defer {
            defaults.removeObject(forKey: frameKey)
            defaults.set(savedSection, forKey: VoxWindowView.sectionKey)
        }
        let state = AppState(paths: paths, tracksApps: false)
        let host = RecordingHost()
        var controller: VoxWindowController? = VoxWindowController(host: host, ordersFront: false) {
            NSHostingController(rootView: VoxWindowView(state: state))
        }
        // The first close goes through AppKit (`close()` posts
        // windowWillClose to the delegate). A window that was never on screen
        // gets that notification only once, so later cycles deliver it to
        // the delegate directly, as AppKit does for an on-screen window.
        var closedOnce = false
        func closeAndSettle() {
            guard let window = controller?.window else { return }
            if closedOnce {
                controller?.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
            } else {
                window.close()
                closedOnce = true
            }
            // The controller defers its close handling a main-queue turn.
            // A fixed run-loop wait isn't always enough (it wasn't on GitHub's
            // runners: the handler fired during the next step), so wait for a
            // marker queued behind it; the main queue is FIFO.
            var drained = false
            DispatchQueue.main.async { drained = true }
            waitUntil(timeout: 10) { drained }
        }

        controller?.open(section: .privacy)
        expect(host.calls, ["policy regular", "activate self"], "first open")
        expect(VoxSection.resolve(defaults.string(forKey: VoxWindowView.sectionKey)) == .privacy, "open on a section")
        if let window = controller?.window {
            expect(window.title == "Vox", "window title")
            expect(window.titleVisibility == .hidden && window.titlebarAppearsTransparent, "hidden title bar")
            expect(window.styleMask.contains(.fullSizeContentView), "full-size content")
            expect(window.contentMinSize == VoxWindow.minimumSize, "minimum size")
            expect(window.delegate === controller, "window delegate")
            // The traffic lights sit on the sidebar's glass, clear of its
            // rounded corner, at the default and the minimum size.
            for size in [VoxWindow.defaultSize, VoxWindow.minimumSize] {
                window.setContentSize(size)
                checkTrafficLights(window, size: size, expect: expect)
            }
            window.setContentSize(VoxWindow.defaultSize)
            expect(window.titlebarSeparatorStyle == .none, "no titlebar separator")
            // Full screen hides the toolbar band (the lights hide too) and
            // exit brings it back. Offscreen windows can't go full screen,
            // so this drives the delegate calls AppKit makes.
            controller?.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: window))
            expect(window.toolbar?.isVisible == false, "toolbar hidden in full screen")
            controller?.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))
            expect(window.toolbar?.isVisible == true, "toolbar back after full screen")
        } else {
            expect(false, "window created")
        }

        // Back to the open window (popover, Cmd-Tab, Dock), then Cmd-W: Vox
        // yields to whatever macOS picks next and never raises an app it
        // remembered from opening — that one may be stale or have quit.
        host.calls = []
        controller?.open()
        expect(host.calls, ["activate self"], "reopen while open")

        host.calls = []
        closeAndSettle()
        expect(host.calls, ["close auxiliary", "policy accessory", "yield activation"], "close, Vox active")

        host.calls = []
        controller?.open()
        host.isActive = false
        closeAndSettle()
        expect(host.calls, ["policy regular", "activate self", "close auxiliary", "policy accessory"], "open, close with another app active")

        // A moved window reopens where it was, in a new controller too.
        host.calls = []
        controller?.open()
        let moved = NSRect(x: 140, y: 120, width: 980, height: 700)
        controller?.window?.setFrame(moved, display: false)
        controller?.window?.saveFrame(usingName: VoxWindowController.autosaveName)
        closeAndSettle()
        controller = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        controller = VoxWindowController(host: host, ordersFront: false) {
            NSHostingController(rootView: VoxWindowView(state: state))
        }
        closedOnce = false
        controller?.open()
        expect(controller?.window?.frame == moved, "saved frame survives a reopen (\(String(describing: controller?.window?.frame)))")
        closeAndSettle()
        expect(controller?.presence.policy == .accessory, "ends menu-bar-only")

        print(ok ? "window presence: open/reopen/close cycles, chrome and frame restore OK" : "window presence: FAILED")
        return ok
    }

    /// Measures the real window's traffic lights and the laid-out sidebar
    /// panel, and expects the lights inside the panel's rounded rect.
    private static func checkTrafficLights(_ window: NSWindow, size: CGSize, expect: (Bool, String) -> Void) {
        guard let content = window.contentView else { return expect(false, "window content") }
        // An unshown window's SwiftUI content only updates when drawn.
        content.layoutSubtreeIfNeeded()
        if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
            .map { button -> CGRect in
                // Window coordinates, flipped to top-left like SwiftUI's.
                let r = button.convert(button.bounds, to: nil)
                return CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
            }
        let lights = buttons.reduce(CGRect.null) { $0.union($1) }
        let clickable = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
            .allSatisfy { button in button.superview.map { $0.bounds.contains(button.frame) } ?? false }
        expect(clickable, "every traffic light lies inside its title bar, so it draws whole and takes clicks")
        let panel = VoxSidebar.measuredFrame
        let actual = content.bounds.size
        print("traffic lights \(lights), sidebar panel \(panel) in a \(Int(actual.width))×\(Int(actual.height)) window (asked \(Int(size.width))×\(Int(size.height)))")
        expect(actual == size, "window content is \(actual), asked for \(size)")
        expect(buttons.count == 3 && !panel.isEmpty && abs(panel.maxY + 8 - actual.height) < 1, "traffic lights and sidebar measured at \(size)")
        expect(
            SidebarChrome.contains(panel: panel, radius: VoxSidebar.radius, lights, margin: 4),
            "traffic lights \(lights) on the sidebar panel \(panel) at \(size)"
        )
        // Placed by TrafficLightPlacer, not left at AppKit's spot: the row
        // starts SidebarChrome.lightsInset inside the panel's corner.
        // Right to left, from the panel's top-right corner, close nearest it.
        let inset = SidebarChrome.lightsInset
        let rightToLeft = window.windowTitlebarLayoutDirection == .rightToLeft
        let fromCorner = rightToLeft ? abs(lights.maxX - (panel.maxX - inset)) : abs(lights.minX - (panel.minX + inset))
        expect(
            fromCorner < 1 && abs(lights.minY - (panel.minY + inset)) < 1.5,
            "traffic lights \(lights) start \(inset) pt inside the panel's \(rightToLeft ? "right" : "left") corner (panel \(panel)) at \(size)"
        )
        if buttons.count == 3 {
            let inOrder = rightToLeft
                ? buttons[0].minX > buttons[1].minX && buttons[1].minX > buttons[2].minX
                : buttons[0].minX < buttons[1].minX && buttons[1].minX < buttons[2].minX
            let apart = zip(buttons, buttons.dropFirst()).allSatisfy { SidebarChrome.spacing(between: $0, and: $1) >= 2 }
            expect(inOrder && apart, "traffic lights in \(rightToLeft ? "right-to-left" : "left-to-right") order, not touching: \(buttons)")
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
        // The last pass is History's header-less card at the default width.
        for (width, showsHeader): (CGFloat, Bool) in [(660, true), (520, true), (1000, true), (660, false)] {
            model.previewHover = nil
            model.expandedSession = nil
            let frames = Frames()
            let view = RecentSessionsCard(model: model, width: width, shown: rows.count, showsHeader: showsHeader)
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

    static func waitUntil(timeout: TimeInterval, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        // Let the published values reach the views.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    static func render<V: View>(
        _ view: V, size: CGSize, appearance: NSAppearance.Name, to url: URL, hiddenTitleBar: Bool = false, desktop: Bool = false,
        prepare: ((NSView) -> Void)? = nil
    ) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: hiddenTitleBar ? [.titled, .closable, .resizable, .fullSizeContentView] : [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        if hiddenTitleBar { VoxWindowController.applyChrome(to: window) }
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        if let prepare {
            prepare(host)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            host.layoutSubtreeIfNeeded()
        }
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
        let bounds = NSRect(origin: .zero, size: host.bounds.size)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            if desktop {
                drawDesktopStandIn(in: bounds, dark: appearance == .darkAqua || appearance == .accessibilityHighContrastDarkAqua)
            } else {
                NSColor.windowBackgroundColor.setFill()
                bounds.fill()
            }
        }
        image.draw(in: bounds)
        if desktop { drawTrafficLights(of: window, in: bounds) }
        NSGraphicsContext.restoreGraphicsState()
        try? flattened.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// A synthetic wallpaper, blurred-looking, under a wash approximating the
    /// window's backdrop material — so the renders show the translucent
    /// panels as they sit on a desktop. Not a real material sample.
    private static func drawDesktopStandIn(in bounds: NSRect, dark: Bool) {
        let colors = dark
            ? [NSColor(srgbRed: 0.20, green: 0.12, blue: 0.45, alpha: 1), NSColor(srgbRed: 0.42, green: 0.14, blue: 0.48, alpha: 1), NSColor(srgbRed: 0.10, green: 0.16, blue: 0.42, alpha: 1)]
            : [NSColor(srgbRed: 0.78, green: 0.74, blue: 0.98, alpha: 1), NSColor(srgbRed: 0.96, green: 0.76, blue: 0.88, alpha: 1), NSColor(srgbRed: 0.72, green: 0.84, blue: 0.98, alpha: 1)]
        NSGradient(colors: colors)?.draw(in: bounds, angle: -35)
        (dark ? NSColor.black.withAlphaComponent(0.42) : NSColor.white.withAlphaComponent(0.45)).setFill()
        bounds.fill(using: .sourceOver)
    }

    /// The window's close / minimise / zoom buttons, which an offscreen
    /// hosting view doesn't draw, at their usual spot.
    /// Stand-ins for the traffic lights, where the window lays the real
    /// ones out (they don't draw into a cached view).
    private static func drawTrafficLights(of window: NSWindow, in bounds: NSRect) {
        let colors = [NSColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1), NSColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1), NSColor(srgbRed: 0.16, green: 0.79, blue: 0.25, alpha: 1)]
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        for (button, color) in zip(buttons, colors) {
            // Window coordinates (bottom-left), the same as the bitmap's.
            let frame = button.convert(button.bounds, to: nil)
            let side = min(frame.width, frame.height, 14) - 1
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)).fill()
        }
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
                    var entry = SessionEntry(
                        id: row.id, startedAt: started,
                        transcript: rawMode ? sample.raw : failed ? TextCleanup.clean(sample.raw) : sample.pasted,
                        rawTranscript: sample.raw, mode: row.mode ?? "raw", modeKind: row.modeKind, model: "base.en",
                        success: !failed, errorCode: failed ? .llm : nil,
                        errorMessage: failed ? "Mode 'smooth' failed: the LLM endpoint wasn't reachable" : nil,
                        createdAt: started
                    )
                    if failed { entry.fallback = .cleanup }
                    try? history.append(entry)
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
            List(selection: .constant(VoxSection.insights as VoxSection?)) {
                ForEach(VoxSection.Group.allCases) { group in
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

/// The Vox window for offscreen renders: the real detail pane, beside a
/// plain stand-in for the sidebar. The real sidebar is a system list whose
/// glass (macOS 26+) never draws offscreen; this one only shows where it is.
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
    /// A stand-in "What did you say?" for a flag render: the original
    /// transcript, fillers dropped, first letter capitalised.
    static func flagSaid(_ original: String) -> String {
        let words = original.split(separator: " ").map(String.init).filter { !["um", "uh", "so", "like"].contains($0.lowercased()) }
        let text = words.joined(separator: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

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
