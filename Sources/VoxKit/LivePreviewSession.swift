import Foundation

/// Cancels one preview decode. `cancel()` is safe from any thread, before or
/// during the decode; the engine glue forwards it to whisper.cpp's abort
/// callback (`WhisperEngine.CancelToken`), which stops at the next
/// encode/decode step.
public final class LivePreviewCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [@Sendable () -> Void] = []

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let run = handlers
        handlers = []
        lock.unlock()
        run.forEach { $0() }
    }

    /// Runs `handler` on cancel, or at once if already cancelled.
    public func onCancel(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return
        }
        handlers.append(handler)
        lock.unlock()
    }
}

/// Runs a `LivePreviewScheduler` against a decoder while a recording is in
/// progress. Thread-safe: the capture tap calls `audioDidGrow`, decodes run
/// detached, and `stop()` comes from the pipeline.
///
/// The rule that matters (DESIGN.md §2): **nothing ever waits for the
/// preview.** `stop()` is synchronous — cancel the decode in flight, bump the
/// generation, return the frozen snapshot — so the final pass starts at once
/// even if a decode is stuck. Decode errors are swallowed: a broken preview
/// is no preview, never a failed dictation.
public final class LivePreviewSession: @unchecked Sendable {
    /// Decodes `request`'s audio and returns its text. Must give up promptly
    /// once `cancel` is cancelled (or simply be ignored afterwards).
    public typealias Decode = @Sendable (LivePreviewRequest, LivePreviewCancel) async throws -> String

    private let lock = NSLock()
    private var scheduler: LivePreviewScheduler
    private var current: LivePreviewCancel?
    private let decode: Decode
    private let now: @Sendable () -> Date
    private let onSnapshot: @Sendable (LivePreviewSnapshot) -> Void

    public init(
        scheduler: LivePreviewScheduler,
        now: @escaping @Sendable () -> Date = { Date() },
        decode: @escaping Decode,
        onSnapshot: @escaping @Sendable (LivePreviewSnapshot) -> Void
    ) {
        self.scheduler = scheduler
        self.now = now
        self.decode = decode
        self.onSnapshot = onSnapshot
    }

    public var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scheduler.isRecording
    }

    public var snapshot: LivePreviewSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return scheduler.snapshot
    }

    public func start() {
        lock.lock()
        current?.cancel()
        current = nil
        scheduler.start()
        lock.unlock()
    }

    /// Synchronous and cheap; see the type's comment. Returns the frozen
    /// snapshot, which is also reported through `onSnapshot`.
    @discardableResult
    public func stop() -> LivePreviewSnapshot {
        lock.lock()
        let wasRecording = scheduler.isRecording
        let cancel = current
        current = nil
        let frozen = scheduler.stop()
        lock.unlock()
        cancel?.cancel()
        if wasRecording { onSnapshot(frozen) }
        return frozen
    }

    /// From the capture tap: returns at once, starting at most one decode.
    public func audioDidGrow(totalSamples: Int, levelDB: Double) {
        lock.lock()
        scheduler.audioDidGrow(totalSamples: totalSamples, levelDB: levelDB)
        let tick = scheduler.tick(now: now())
        var cancel: LivePreviewCancel?
        if tick.request != nil {
            cancel = LivePreviewCancel()
            current = cancel
        }
        lock.unlock()
        if let snapshot = tick.snapshot { onSnapshot(snapshot) }
        guard let request = tick.request, let cancel else { return }

        let decode = self.decode
        let started = now()
        Task.detached(priority: .utility) { [weak self] in
            do {
                let text = try await decode(request, cancel)
                self?.apply(request, text: text, started: started)
            } catch {
                self?.failed(request)
            }
        }
    }

    private func apply(_ request: LivePreviewRequest, text: String, started: Date) {
        lock.lock()
        let snapshot = scheduler.complete(request, text: text, elapsed: now().timeIntervalSince(started))
        lock.unlock()
        if let snapshot { onSnapshot(snapshot) }
    }

    private func failed(_ request: LivePreviewRequest) {
        lock.lock()
        scheduler.fail(request)
        lock.unlock()
    }
}
