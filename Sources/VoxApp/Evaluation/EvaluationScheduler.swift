import CoreGraphics
import Foundation
import IOKit.ps
import VoxCore
import VoxKit

/// Runs the evaluation engine in deep idle (`EvalGate`): the screen locked
/// or 20 minutes away, on power, and #68's Insights conditions. A dictation
/// starting cancels a batch at once; the engine then unloads any model it
/// loaded and loads the dictation model back. Owned by `InsightsModel`,
/// which already hears about every dictation.
@MainActor
final class EvaluationScheduler: ObservableObject {
    enum State: Equatable {
        case idle
        case waiting([EvalWaitReason])
        case running(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastReport: EvalBatchReport?
    @Published private(set) var lastRun: Date?

    private let paths: VoxPaths
    private let loadConfig: () -> VoxConfig
    private let isDictating: () -> Bool
    /// The Insights analysis pass is running: the two never share Ollama.
    var isAnalysisRunning: () -> Bool = { false }
    private var activity: NSBackgroundActivityScheduler?
    private var task: Task<EvalBatchReport, Never>?
    private var dictating = false
    private var lastDictationEnded: Date?
    /// Called on the main actor after a batch files results.
    var onResults: (() -> Void)?

    static let identifier = "com.vox.evaluation"
    static let interval: TimeInterval = 15 * 60
    static let tolerance: TimeInterval = 5 * 60

    init(paths: VoxPaths, loadConfig: @escaping () -> VoxConfig, isDictating: @escaping () -> Bool) {
        self.paths = paths
        self.loadConfig = loadConfig
        self.isDictating = isDictating
    }

    /// A batch is running: Insights analysis waits for it.
    var isRunning: Bool { task != nil }

    private var scheduleIsOn: Bool { loadConfig().evaluation?.effectiveSchedule ?? .whileAway == .whileAway }

    /// Starts the repeating check, or stops it when the schedule isn't
    /// `while_away`.
    func update() {
        guard scheduleIsOn else {
            stop()
            state = .waiting([.scheduleOff])
            return
        }
        guard activity == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: Self.identifier)
        scheduler.repeats = true
        scheduler.interval = Self.interval
        scheduler.tolerance = Self.tolerance
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                guard let self else { return completion(.finished) }
                let deferred = await self.tick(systemDefers: scheduler.shouldDefer)
                completion(deferred ? .deferred : .finished)
            }
        }
        activity = scheduler
    }

    func stop() {
        activity?.invalidate()
        activity = nil
        task?.cancel()
    }

    func dictationWillStart() {
        dictating = true
        // For `vox eval run` in a terminal, which can't hear this call.
        DictationActivity(paths: paths).markStarted()
        task?.cancel()
    }

    func dictationDidFinish() {
        dictating = false
        lastDictationEnded = Date()
        DictationActivity(paths: paths).markFinished()
    }

    static func conditions() -> EvalConditions {
        EvalConditions(system: MacSystemConditions().current(), screenLocked: screenIsLocked(), onACPower: onACPower())
    }

    /// One scheduled check: run a batch if every gate says go. Returns
    /// whether the system should try again sooner (deferred).
    @discardableResult
    func tick(systemDefers: Bool = false) async -> Bool {
        guard task == nil else { return false }
        // The schedule may have changed since this heartbeat was set up
        // (`vox config set evaluation.schedule off`).
        guard scheduleIsOn else {
            stop()
            state = .waiting([.scheduleOff])
            return false
        }
        var reasons = EvalGate.waitReasons(
            manual: false, dictating: dictating || isDictating(), lastDictationEnded: lastDictationEnded,
            now: Date(), conditions: Self.conditions()
        )
        if systemDefers { reasons.append(.analysis(.systemBusy)) }
        if isAnalysisRunning() { reasons.append(.analysis(.systemBusy)) }
        guard reasons.isEmpty else {
            state = .waiting(reasons)
            return false
        }
        let config = loadConfig()
        let paths = paths
        guard !GoldStore(paths: paths).cases().isEmpty else {
            state = .waiting([.noIdeals])
            return false
        }
        state = .running("Starting…")
        let engine = EvalEngine(paths: paths, config: config)
        let batch = Task.detached(priority: .utility) { [weak self] () -> EvalBatchReport in
            await engine.runBatch(
                trigger: .scheduled, allowSwaps: true,
                shouldContinue: { [weak self] in
                    guard !Task.isCancelled, let self else { return false }
                    return await self.mayContinue()
                },
                progress: { [weak self] line in Task { @MainActor in self?.state = .running(line) } }
            )
        }
        task = batch
        let report = await batch.value
        task = nil
        lastReport = report
        lastRun = Date()
        state = .idle
        if report.ran + report.failed + report.retrying > 0 { onResults?() }
        return false
    }

    private func mayContinue(manual: Bool = false) -> Bool {
        EvalGate.mayContinue(
            manual: manual, dictating: dictating || isDictating(), analysisRunning: isAnalysisRunning(),
            conditions: Self.conditions()
        )
    }

    /// Run Now: skips the soft conditions but never runs during a
    /// dictation or under memory pressure, and never loads a model over a
    /// resident one (`allowSwaps: false`), so the dictation model stays.
    func runNow() async {
        guard task == nil else { return }
        let reasons = EvalGate.waitReasons(
            manual: true, dictating: dictating || isDictating(), lastDictationEnded: lastDictationEnded,
            now: Date(), conditions: Self.conditions()
        )
        guard reasons.isEmpty, !isAnalysisRunning() else {
            state = .waiting(reasons.isEmpty ? [.analysis(.systemBusy)] : reasons)
            return
        }
        let engine = EvalEngine(paths: paths, config: loadConfig())
        state = .running("Starting…")
        let batch = Task.detached(priority: .userInitiated) { [weak self] () -> EvalBatchReport in
            await engine.runBatch(
                trigger: .manual, allowSwaps: false,
                shouldContinue: { [weak self] in
                    guard !Task.isCancelled, let self else { return false }
                    return await self.mayContinue(manual: true)
                },
                progress: { [weak self] line in Task { @MainActor in self?.state = .running(line) } }
            )
        }
        task = batch
        let report = await batch.value
        task = nil
        lastReport = report
        lastRun = Date()
        state = .idle
        if report.ran + report.failed + report.retrying > 0 { onResults?() }
    }

    /// One line for the pane.
    var statusLine: String {
        switch state {
        case .running(let line): return line
        case .waiting(let reasons): return "Waiting: " + reasons.map(\.summary).joined(separator: "; ") + "."
        case .idle:
            guard let lastRun else {
                return "Runs when your screen is locked or you've been away 20 minutes, on power."
            }
            let report = lastReport
            let when = lastRun.formatted(date: .omitted, time: .shortened)
            let scored = report.map {
                "\($0.ran) scored" + ($0.failed > 0 ? ", \($0.failed) failed" : "")
                    + ($0.retrying > 0 ? ", \($0.retrying) to retry" : "")
            } ?? ""
            let interrupted = report?.interrupted == true ? " (stopped when you came back)" : ""
            return "Last run \(when): \(scored)\(interrupted)."
        }
    }

    // MARK: The Mac's state

    /// `CGSSessionScreenIsLocked` in the console session's dictionary.
    static func screenIsLocked() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// The power source macOS is drawing from right now.
    static func onACPower() -> Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue()
        else { return nil }
        return (type as String) == kIOPMACPowerKey
    }
}
