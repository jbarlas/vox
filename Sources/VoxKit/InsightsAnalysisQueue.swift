import Foundation

// The background queue the Insights analysis pass drains from.
//
// The queue itself is persisted already: it is every stats row that has no
// analysis record yet (`InsightsAggregator.pendingIDs`), so it survives a
// restart with nothing extra on disk. What lives here is *when* it may drain.
//
// Modelled on `NSBackgroundActivityScheduler` (and driven by it in the app):
// a repeating activity with a generous tolerance asks "is now a good time?",
// and the answer is either drain a batch or defer. On top of the system's
// own deferral (`shouldDefer`), a drain waits while any `AnalysisWaitReason`
// holds. Everything the decision reads is injected, so tests drive it with
// fakes and never touch Ollama, the clock or the system.

public enum MemoryPressureLevel: Int, Sendable, Comparable {
    case normal = 0
    case warning = 1
    case critical = 2

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum ThermalLevel: Int, Sendable, Comparable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A snapshot of the Mac's state, read just before each drain.
public struct SystemConditions: Equatable, Sendable {
    public var memoryPressure: MemoryPressureLevel
    /// Free plus reclaimable memory. `nil` when it can't be read.
    public var availableMemoryBytes: UInt64?
    public var thermal: ThermalLevel
    public var lowPowerMode: Bool
    /// Seconds since the last keyboard, mouse or trackpad event. `nil` when
    /// it can't be read.
    public var userIdleSeconds: TimeInterval?

    public init(
        memoryPressure: MemoryPressureLevel = .normal,
        availableMemoryBytes: UInt64? = nil,
        thermal: ThermalLevel = .nominal,
        lowPowerMode: Bool = false,
        userIdleSeconds: TimeInterval? = nil
    ) {
        self.memoryPressure = memoryPressure
        self.availableMemoryBytes = availableMemoryBytes
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
        self.userIdleSeconds = userIdleSeconds
    }
}

public protocol SystemConditionsSource: Sendable {
    func current() -> SystemConditions
}

/// Why the queue isn't draining right now. Shown in Insights under
/// "Waiting for a quiet moment".
public enum AnalysisWaitReason: Equatable, Sendable {
    case dictating
    case recentDictation(secondsLeft: Int)
    case memoryPressure
    case lowMemory
    case thermal
    case lowPowerMode
    case userActive
    /// Ollama has other models loaded, and loading this one could push one
    /// of them out (it doesn't say whether it would fit).
    case modelWouldEvict(analysisModel: String, residentModels: [String])
    /// Ollama didn't say which models are loaded, so Vox doesn't guess.
    case ollamaUnreadable
    /// The system asked background work to wait (`shouldDefer`).
    case systemBusy

    public var summary: String {
        switch self {
        case .dictating: return "dictating"
        case .recentDictation(let seconds): return "you dictated recently (\(seconds) s left)"
        case .memoryPressure: return "memory is under pressure"
        case .lowMemory: return "not enough free memory"
        case .thermal: return "the Mac is running hot"
        case .lowPowerMode: return "Low Power Mode is on"
        case .userActive: return "you're using the Mac"
        case .modelWouldEvict(let analysis, let resident):
            return "loading \(analysis) could unload \(resident.joined(separator: ", "))"
        case .ollamaUnreadable: return "Ollama didn't say which models are loaded"
        case .systemBusy: return "macOS asked background work to wait"
        }
    }
}

public struct InsightsAnalysisQueuePolicy: Sendable, Equatable {
    /// No background drain within this long after a dictation ends.
    public var quietPeriod: TimeInterval
    /// Below this much free plus reclaimable memory, wait.
    public var minimumAvailableMemory: UInt64
    /// With `requireUserIdle`, wait until the user has been away this long.
    public var userIdleThreshold: TimeInterval
    public var requireUserIdle: Bool

    public init(
        quietPeriod: TimeInterval = InsightsAnalysisTiming.quietPeriod,
        minimumAvailableMemory: UInt64 = 2 << 30,
        userIdleThreshold: TimeInterval = 60,
        requireUserIdle: Bool = false
    ) {
        self.quietPeriod = quietPeriod
        self.minimumAvailableMemory = minimumAvailableMemory
        self.userIdleThreshold = userIdleThreshold
        self.requireUserIdle = requireUserIdle
    }

    /// Every reason to wait, in order of importance; empty means go.
    ///
    /// A manual run ("Analyze now") skips the soft conditions (quiet period,
    /// user idle, thermal, Low Power Mode) because someone asked for it, but
    /// never runs during a dictation or under memory pressure. The model
    /// check (`InsightsAnalysisModelGate`) applies to both and is added by
    /// the queue, since it has to ask Ollama.
    public func waitReasons(
        dictating: Bool,
        lastDictationEnded: Date?,
        now: Date,
        conditions: SystemConditions,
        manual: Bool
    ) -> [AnalysisWaitReason] {
        var reasons: [AnalysisWaitReason] = []
        if dictating { reasons.append(.dictating) }
        if conditions.memoryPressure >= .warning { reasons.append(.memoryPressure) }
        if let available = conditions.availableMemoryBytes, available < minimumAvailableMemory {
            reasons.append(.lowMemory)
        }
        guard !manual else { return reasons }
        if !dictating,
            let wait = InsightsAnalysisTiming.delay(
                isDictating: false, lastDictationEnded: lastDictationEnded, now: now,
                scheduleDelay: 0, quietPeriod: quietPeriod
            ), wait > 0
        {
            reasons.append(.recentDictation(secondsLeft: Int(wait.rounded(.up))))
        }
        if conditions.thermal >= .serious { reasons.append(.thermal) }
        if conditions.lowPowerMode { reasons.append(.lowPowerMode) }
        if requireUserIdle, let idle = conditions.userIdleSeconds, idle < userIdleThreshold {
            reasons.append(.userActive)
        }
        return reasons
    }
}

/// `NSBackgroundActivityScheduler`, as the queue sees it.
@MainActor
public protocol BackgroundActivityScheduling: AnyObject {
    /// Starts the repeating activity. `block` runs whenever the system
    /// picks a moment; it must call its argument once, with `true` if the
    /// work was deferred.
    func schedule(_ block: @escaping @MainActor (@escaping @MainActor (_ deferred: Bool) -> Void) -> Void)
    func invalidate()
    /// The system would rather background work stopped now.
    var shouldDefer: Bool { get }
}

/// A cancellable one-shot timer: the queue's own wake-ups (the end of a
/// quiet period, a poke). Requested synchronously, so tests see each
/// request the moment the queue makes it and fire it by hand.
@MainActor
public protocol WakeScheduling: AnyObject {
    /// Calls `fire` after `seconds` unless the returned handle is cancelled first.
    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> WakeHandle
}

@MainActor
public protocol WakeHandle: AnyObject {
    func cancel()
}

/// The real timer: a task that sleeps.
@MainActor
public final class TaskWakeScheduler: WakeScheduling {
    public init() {}

    private final class Handle: WakeHandle {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }

    public func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> WakeHandle {
        let handle = Handle()
        handle.task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            fire()
        }
        return handle
    }
}

/// What the queue drains. `InsightsModel` in the app; a fake in tests.
@MainActor
public protocol InsightsAnalysisWork: AnyObject {
    var hasPendingAnalysis: Bool { get }
    /// The endpoints the pass may use, most preferred first
    /// (`VoxConfig.insightsAnalysisCandidates`), read fresh for each drain.
    func analysisCandidates() -> [LLMConfig]
    /// Analyses one batch with `llm` (the gate's pick). Must stop promptly
    /// when its task is cancelled.
    func runAnalysisBatch(using llm: LLMConfig) async -> AnalysisBatchOutcome
}

public enum AnalysisBatchOutcome: Equatable, Sendable {
    case finished
    case cancelled
    /// Every request failed (endpoint down): stop until the next heartbeat.
    case failed
}

@MainActor
public final class InsightsAnalysisQueue {
    public enum State: Equatable, Sendable {
        /// Nothing pending, or background analysis is off.
        case idle
        case waiting([AnalysisWaitReason])
        case running
    }

    public enum DrainResult: Equatable, Sendable {
        case nothingToDo
        case deferred([AnalysisWaitReason])
        case drained
        case cancelled
        case failed
        case busy
    }

    public private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    public var onStateChange: ((State) -> Void)?
    public var policy: InsightsAnalysisQueuePolicy
    public private(set) var isScheduled = false

    private weak var work: InsightsAnalysisWork?
    private let conditions: SystemConditionsSource
    private let probe: OllamaLoadedModelsProbe
    private let scheduler: BackgroundActivityScheduling
    private let now: () -> Date
    private let wakes: WakeScheduling

    private var dictating = false
    private var lastDictationEnded: Date?
    private var memoryPressure: MemoryPressureLevel = .normal
    private var draining = false
    private var batchTask: Task<AnalysisBatchOutcome, Never>?
    private var pendingWake: WakeHandle?

    public init(
        work: InsightsAnalysisWork,
        policy: InsightsAnalysisQueuePolicy = InsightsAnalysisQueuePolicy(),
        conditions: SystemConditionsSource,
        probe: OllamaLoadedModelsProbe,
        scheduler: BackgroundActivityScheduling,
        now: @escaping () -> Date = Date.init,
        wakes: WakeScheduling? = nil
    ) {
        self.work = work
        self.policy = policy
        self.conditions = conditions
        self.probe = probe
        self.scheduler = scheduler
        self.now = now
        self.wakes = wakes ?? TaskWakeScheduler()
    }

    // MARK: Lifecycle

    /// Background draining on (an idle or after-each schedule).
    public func start() {
        guard !isScheduled else { return }
        isScheduled = true
        scheduler.schedule { [weak self] completion in
            guard let self else { return completion(false) }
            Task { @MainActor in
                let result = await self.drain()
                completion(Self.isDeferral(result))
            }
        }
    }

    /// Background draining off ("Only on demand", or analysis off). Stops a
    /// batch in flight.
    public func stop() {
        guard isScheduled else { return }
        isScheduled = false
        scheduler.invalidate()
        pendingWake?.cancel()
        pendingWake = nil
        batchTask?.cancel()
        state = .idle
    }

    // MARK: Events

    /// A dictation is starting: stop now and give it the GPU and memory.
    public func dictationWillStart() {
        dictating = true
        pendingWake?.cancel()
        pendingWake = nil
        batchTask?.cancel()
        if work?.hasPendingAnalysis == true { state = .waiting([.dictating]) }
    }

    /// A dictation ended (delivered, failed or cancelled): resume once the
    /// quiet period is over.
    public func dictationDidFinish() {
        dictating = false
        lastDictationEnded = now()
        // A second of slack so the wake-up lands after the quiet period, not on it.
        wake(after: policy.quietPeriod + 1)
    }

    /// From the memory-pressure source: warning or critical stops a batch
    /// at once; back to normal tries again.
    public func memoryPressureChanged(_ level: MemoryPressureLevel) {
        memoryPressure = level
        if level >= .warning {
            batchTask?.cancel()
            if work?.hasPendingAnalysis == true { state = .waiting([.memoryPressure]) }
        } else {
            wake(after: 0)
        }
    }

    /// Pending work or settings changed: re-evaluate after `seconds`.
    public func poke(after seconds: TimeInterval = 0) { wake(after: seconds) }

    /// Stops a batch in flight (Stop button, deletes) without changing
    /// whether the queue is scheduled.
    public func cancelCurrentBatch() { batchTask?.cancel() }

    // MARK: Draining

    /// Drains batches while it's safe. The scheduler's activity, the
    /// post-dictation wake-up and `poke` all end up here.
    @discardableResult
    public func drain() async -> DrainResult {
        guard isScheduled else { return .nothingToDo }
        guard !draining else { return .busy }
        draining = true
        defer { draining = false }
        while true {
            guard let work, work.hasPendingAnalysis else {
                state = .idle
                return .nothingToDo
            }
            let check = await evaluate(manual: false)
            guard let llm = check.llm, check.reasons.isEmpty else {
                state = .waiting(check.reasons)
                // The quiet period ends on its own: come back then rather
                // than at the next heartbeat.
                for case .recentDictation(let seconds) in check.reasons { wake(after: TimeInterval(seconds) + 1) }
                return .deferred(check.reasons)
            }
            state = .running
            let outcome = await runBatch { await work.runAnalysisBatch(using: llm) }
            switch outcome {
            case .finished:
                if scheduler.shouldDefer {
                    state = work.hasPendingAnalysis ? .waiting([.systemBusy]) : .idle
                    return .deferred([.systemBusy])
                }
                continue
            case .cancelled:
                let reasons = await evaluate(manual: false).reasons
                state = work.hasPendingAnalysis && !reasons.isEmpty ? .waiting(reasons) : .idle
                return .cancelled
            case .failed:
                state = .idle
                return .failed
            }
        }
    }

    /// "Analyze now" and friends: one run of `body`, if the hard conditions
    /// allow it. Returns the reasons it didn't run.
    @discardableResult
    public func runManual(_ body: @escaping @MainActor (LLMConfig) async -> AnalysisBatchOutcome) async -> DrainResult {
        guard !draining else { return .busy }
        draining = true
        defer { draining = false }
        let check = await evaluate(manual: true)
        guard let llm = check.llm, check.reasons.isEmpty else { return .deferred(check.reasons) }
        let previous = state
        state = .running
        let outcome = await runBatch { await body(llm) }
        state = previous == .running ? .idle : previous
        // Stop means stop: a cancelled run doesn't hand over to the queue.
        if isScheduled, outcome == .finished { wake(after: 0) }
        switch outcome {
        case .finished: return .drained
        case .cancelled: return .cancelled
        case .failed: return .failed
        }
    }

    /// Every reason to wait right now, including the Ollama check, and the
    /// endpoint to use when there is none.
    public func evaluate(manual: Bool) async -> (reasons: [AnalysisWaitReason], llm: LLMConfig?) {
        var snapshot = conditions.current()
        snapshot.memoryPressure = max(snapshot.memoryPressure, memoryPressure)
        var reasons = policy.waitReasons(
            dictating: dictating, lastDictationEnded: lastDictationEnded, now: now(),
            conditions: snapshot, manual: manual
        )
        // Only ask Ollama when nothing else is in the way.
        guard reasons.isEmpty, let work else { return (reasons, nil) }
        var chosen: LLMConfig?
        switch await InsightsAnalysisModelGate.choose(candidates: work.analysisCandidates(), probe: probe) {
        case .run(let llm): chosen = llm
        case .deferred(let reason): reasons.append(reason)
        }
        // A dictation or a memory warning may have arrived while Ollama
        // answered: check everything again before anything runs.
        var after = conditions.current()
        after.memoryPressure = max(after.memoryPressure, memoryPressure)
        reasons += policy.waitReasons(
            dictating: dictating, lastDictationEnded: lastDictationEnded, now: now(),
            conditions: after, manual: manual
        )
        return (reasons, reasons.isEmpty ? chosen : nil)
    }

    /// True while a drain is checking conditions or asking Ollama, before
    /// any batch runs.
    public var isChecking: Bool { draining && state != .running }

    private func runBatch(_ body: @escaping @MainActor () async -> AnalysisBatchOutcome) async -> AnalysisBatchOutcome {
        let task = Task { @MainActor in await body() }
        batchTask = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if batchTask == task { batchTask = nil }
        return outcome
    }

    private func wake(after seconds: TimeInterval) {
        guard isScheduled else { return }
        pendingWake?.cancel()
        var handle: WakeHandle?
        handle = wakes.schedule(after: seconds) { [weak self] in
            guard let self, let handle, self.pendingWake === handle else { return }
            self.pendingWake = nil
            Task { @MainActor in await self.drain() }
        }
        pendingWake = handle
    }

    private static func isDeferral(_ result: DrainResult) -> Bool {
        switch result {
        case .deferred, .cancelled, .busy: return true
        case .nothingToDo, .drained, .failed: return false
        }
    }
}
