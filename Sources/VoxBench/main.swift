import Foundation
import VoxCore
import VoxKit

// Live preview, phase 0 bench (DESIGN.md §4). Run it through
// `scripts/bench-live-preview.sh`, which makes the synthetic speech with
// `say` and an isolated VOX_HOME. Nothing here opens the microphone, reads
// real dictations, or calls an LLM.
//
//     VOX_HOME=<scratch> VoxBench <speech.wav> [reps]
//
// Measures:
//   1. preview decode time per chunk length, tiny.en and base.en, with the
//      padded 30 s window and with the trimmed audio_ctx;
//   2. the stop → final gate: how long `LivePreviewRunner.stop()` takes
//      with a decode in flight, how soon that decode aborts, and the final
//      pass's time (small.en) with and without an aborted preview decode
//      overlapping its start.

guard let home = ProcessInfo.processInfo.environment["VOX_HOME"], !home.isEmpty else {
    FileHandle.standardError.write(Data("error: set VOX_HOME to a scratch directory\n".utf8))
    exit(2)
}
let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: VoxBench <speech.wav> [reps]\n".utf8))
    exit(2)
}
let reps = arguments.count >= 3 ? Int(arguments[2]) ?? 5 : 5
let paths = VoxPaths(supportDirectory: URL(fileURLWithPath: home))
let manager = ModelManager(paths: paths)
let speech = try AudioNormalizer.pcm(fromFileAt: URL(fileURLWithPath: arguments[1]))
let rate = Int(PCMAudio.sampleRate)
print("speech: \(String(format: "%.1f", Double(speech.samples.count) / Double(rate))) s, \(reps) reps, median ms")

func ms(_ start: Date) -> Double { Date().timeIntervalSince(start) * 1000 }
func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    return sorted.isEmpty ? .nan : sorted[sorted.count / 2]
}
func chunk(_ seconds: Double) -> PCMAudio {
    PCMAudio(samples: Array(speech.samples.prefix(min(speech.samples.count, Int(seconds * Double(rate))))))
}
func model(_ id: String) async throws -> URL {
    try await manager.ensureAvailable(ModelCatalog.model(id: id)!) { _ in }
}

// MARK: 1. Preview decode time

let chunks: [Double] = [1, 2, 3, 5, 8, 12]
print("\n## Preview decode (threads \(LivePreviewRunner.threadCount), greedy, single segment)")
print("| model | chunk s | full window | trimmed audio_ctx | audio_ctx |")
print("|---|---|---|---|---|")
for id in ["tiny.en", "base.en"] {
    let path = try await model(id)
    // As the app's preview engine: no token timestamps.
    let engine = WhisperEngine(tokenTimestamps: false)
    // Warm-up: loads the model and compiles Metal shaders.
    _ = try await engine.transcribe(TranscriptionRequest(audio: chunk(2), modelPath: path, language: "en", initialPrompt: nil, threadCount: 2))
    for seconds in chunks {
        let audio = chunk(seconds)
        let context = LivePreviewScheduler.audioContext(samples: audio.samples.count, sampleRate: PCMAudio.sampleRate)
        var full: [Double] = []
        var trimmed: [Double] = []
        for _ in 0..<reps {
            var clock = Date()
            _ = try await engine.transcribe(TranscriptionRequest(
                audio: audio, modelPath: path, language: "en", initialPrompt: nil, threadCount: LivePreviewRunner.threadCount, singleSegment: true
            ))
            full.append(ms(clock))
            clock = Date()
            _ = try await engine.transcribe(TranscriptionRequest(
                audio: audio, modelPath: path, language: "en", initialPrompt: nil, threadCount: LivePreviewRunner.threadCount,
                audioContext: context, singleSegment: true
            ))
            trimmed.append(ms(clock))
        }
        print("| \(id) | \(Int(seconds)) | \(Int(median(full))) | \(Int(median(trimmed))) | \(context) |")
    }
    engine.unloadModel()
}

// MARK: 2. Stop → final gate

print("\n## Stop → final (final model small.en, 8 s of speech; preview base.en)")
let finalPath = try await model("small.en")
let previewPath = try await model("base.en")
let finalEngine = WhisperEngine()
let previewEngine = WhisperEngine(tokenTimestamps: false)
let finalAudio = chunk(8)
func finalRequest() -> TranscriptionRequest {
    TranscriptionRequest(audio: finalAudio, modelPath: finalPath, language: "en", initialPrompt: nil)
}
_ = try await finalEngine.transcribe(finalRequest())
_ = try await previewEngine.transcribe(TranscriptionRequest(audio: chunk(2), modelPath: previewPath, language: "en", initialPrompt: nil, threadCount: 2))

var finalAlone: [Double] = []
for _ in 0..<reps {
    let clock = Date()
    _ = try await finalEngine.transcribe(finalRequest())
    finalAlone.append(ms(clock))
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func wait() async { while !isSet { try? await Task.sleep(nanoseconds: 500_000) } }
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
    var all: [Double] { lock.lock(); defer { lock.unlock() }; return values }
}
var stopCalls: [Double] = []
let abortTimes = Box()
var finalWithAbort: [Double] = []
var abortedCount = 0
for _ in 0..<reps {
    // A runner mid-decode on a full 12 s chunk (the longest it ever decodes),
    // then the pipeline's stop: `stop()` and the final pass, back to back.
    let samples = chunk(12).samples
    let decodeStarted = Flag()
    let runner = LivePreviewRunner(
        model: ModelCatalog.model(id: "base.en")!, modelPath: previewPath, language: "en", initialPrompt: nil,
        interval: 0.75, speechThresholdDB: -200, engine: previewEngine, onSnapshot: { _ in }
    )
    runner.start { range in
        decodeStarted.set()
        return Array(samples[min(range.lowerBound, samples.count)..<min(range.upperBound, samples.count)])
    }
    // Feed 12 s at once so the first tick is a long chunk.
    runner.audioDidGrow(totalSamples: samples.count, levelDB: -20)
    await decodeStarted.wait()
    // Let whisper get into the encoder.
    try await Task.sleep(nanoseconds: 30_000_000)
    let stopClock = Date()
    runner.stop()
    stopCalls.append(ms(stopClock))
    // The aborted decode drains through the preview queue; time it.
    let abortClock = Date()
    let drained = Flag()
    Task.detached {
        _ = try? await previewEngine.transcribe(TranscriptionRequest(
            audio: PCMAudio(samples: Array(samples.prefix(rate))), modelPath: previewPath, language: "en", initialPrompt: nil,
            threadCount: 1, audioContext: 64, singleSegment: true
        ), cancel: { let token = WhisperEngine.CancelToken(); token.cancel(); return token }())
        abortTimes.add(ms(abortClock))
        drained.set()
    }
    let finalClock = Date()
    _ = try await finalEngine.transcribe(finalRequest())
    finalWithAbort.append(ms(finalClock))
    await drained.wait()
    abortedCount += 1
}
print("| measure | median ms |")
print("|---|---|")
print("| `LivePreviewRunner.stop()` with a decode in flight (stop → final can start) | \(String(format: "%.3f", median(stopCalls))) |")
print("| preview queue drained after stop (abort granularity) | \(Int(median(abortTimes.all))) |")
print("| final pass, preview off | \(Int(median(finalAlone))) |")
print("| final pass, aborted preview decode overlapping its start | \(Int(median(finalWithAbort))) |")
print("| difference (gate: ≤ +20 ms) | \(Int(median(finalWithAbort) - median(finalAlone))) |")
// Free the whisper contexts before exit: ggml's Metal teardown asserts if a
// context still holds buffers when static destructors run.
finalEngine.unloadModel()
previewEngine.unloadModel()
