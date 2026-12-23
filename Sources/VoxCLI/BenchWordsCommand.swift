import ArgumentParser
import Foundation
import VoxCore
import VoxKit

/// Measures what token-level timestamps (the words sidecar) cost per
/// transcription, and how close their word start times are to a known
/// truth. Hidden: a developer tool, run by scripts/measure-token-timestamps.sh
/// on synthetic `say` audio. Loads each engine once, so model loading and
/// the cold Metal shader cache stay out of the numbers.
struct BenchWords: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bench-words",
        abstract: "Measure the cost and accuracy of per-word timestamps (developer tool).",
        discussion: """
            For each audio file, transcribes it --runs times with token timestamps \
            off and on, alternating, after one warm-up run each, and prints JSON. \
            A file `NAME.truth.json` next to `NAME.wav` (an array of \
            {"word", "t0_ms"}) adds word-start accuracy.
            """,
        shouldDisplay: false
    )

    @OptionGroup var configOptions: ConfigOptions

    @Argument(help: "Audio files to transcribe.")
    var files: [String]

    @Option(help: "Installed model to use.")
    var model: String = ModelCatalog.defaultModelID

    @Option(help: "Timed runs per setting.")
    var runs: Int = 5

    struct TruthWord: Decodable {
        var word: String
        var t0Ms: Int
    }

    struct Accuracy: Encodable {
        var words: Int
        var matched: Int
        var meanAbsErrorMs: Double
        var medianAbsErrorMs: Double
        var p90AbsErrorMs: Double
        var within100Ms: Double
        var within200Ms: Double
        /// `[truth t0, measured t0]` per matched word, in ms.
        var pairs: [[Int]] = []
    }

    struct Report: Encodable {
        var file: String
        var model: String
        var audioMs: Int
        var runs: Int
        var offMs: [Int]
        var onMs: [Int]
        var medianOffMs: Double
        var medianOnMs: Double
        var extraMs: Double
        var extraPercent: Double
        var sameText: Bool
        var words: Int
        var timedWords: Int
        var groupingMs: Double
        var accuracy: Accuracy?
    }

    func run() async throws {
        let paths = configOptions.paths
        let (_, modelPath) = try Retranscriber.installedModel(model, paths: paths)
        let off = WhisperEngine(tokenTimestamps: false)
        let on = WhisperEngine(tokenTimestamps: true)
        var reports: [Report] = []
        for file in files {
            let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
            let audio = try AudioNormalizer.pcm(fromFileAt: url)
            let request = TranscriptionRequest(audio: audio, modelPath: modelPath, language: "en", initialPrompt: nil)
            func timed(_ engine: WhisperEngine) async throws -> (Int, TranscriptionResult) {
                let start = Date()
                let result = try await engine.transcribe(request)
                return (Int((Date().timeIntervalSince(start) * 1000).rounded()), result)
            }
            var (_, offResult) = try await timed(off)
            var (_, onResult) = try await timed(on)
            var offMs: [Int] = []
            var onMs: [Int] = []
            for _ in 0..<max(1, runs) {
                let a = try await timed(off)
                offMs.append(a.0)
                offResult = a.1
                let b = try await timed(on)
                onMs.append(b.0)
                onResult = b.1
            }
            let words = onResult.words ?? []
            let medianOff = Self.median(offMs.map(Double.init))
            let medianOn = Self.median(onMs.map(Double.init))
            reports.append(Report(
                file: url.lastPathComponent, model: model, audioMs: audio.durationMilliseconds, runs: offMs.count,
                offMs: offMs, onMs: onMs, medianOffMs: medianOff, medianOnMs: medianOn,
                extraMs: medianOn - medianOff,
                extraPercent: medianOff > 0 ? (medianOn - medianOff) / medianOff * 100 : 0,
                sameText: offResult.text == onResult.text,
                words: WordDiff.words(onResult.text).count, timedWords: words.count,
                groupingMs: Self.groupingCost(onResult),
                accuracy: try Self.accuracy(for: url, text: onResult.text, words: words)
            ))
        }
        Stdout.write(try VoxJSON.string(reports, pretty: true))
    }

    /// Re-grouping cost of synthetic tokens shaped like this transcript (the
    /// real tokens aren't kept): longer words split into two BPE-like
    /// pieces, plus a timestamp token per word.
    static func groupingCost(_ result: TranscriptionResult) -> Double {
        let words = WordDiff.words(result.text)
        var tokens: [WhisperToken] = []
        for (index, word) in words.enumerated() {
            let t = index * 300
            let head = word.display.count >= 4 ? String(word.display.prefix(word.display.count / 2)) : word.display
            tokens.append(WhisperToken(text: " " + head, id: 1, p: 0.9, t0Ms: t, t1Ms: t + 100))
            if head != word.display {
                tokens.append(WhisperToken(text: String(word.display.dropFirst(head.count)), id: 2, p: 0.8, t0Ms: t + 100, t1Ms: t + 200))
            }
            tokens.append(WhisperToken(text: "[_TT_\(index)]", id: 50300, p: 1, t0Ms: t + 200, t1Ms: t + 200))
        }
        var samples: [Double] = []
        for _ in 0..<20 {
            let start = Date()
            _ = TranscriptWords.group(tokens: tokens, raw: result.text, eot: 50256)
            samples.append(Date().timeIntervalSince(start) * 1000)
        }
        return samples.sorted()[18]
    }

    static func accuracy(for audio: URL, text: String, words: [TimedWord]) throws -> Accuracy? {
        let truthURL = audio.deletingPathExtension().appendingPathExtension("truth.json")
        guard FileManager.default.fileExists(atPath: truthURL.path) else { return nil }
        let truth = try VoxJSON.decoder().decode([TruthWord].self, from: Data(contentsOf: truthURL))
        let reference = WordDiff.words(truth.map(\.word).joined(separator: " "))
        let byIndex = Dictionary(words.map { ($0.wordIndex, $0) }, uniquingKeysWith: { a, _ in a })
        var errors: [Double] = []
        var pairs: [[Int]] = []
        for op in WordDiff.alignIndexed(reference: reference, hypothesis: WordDiff.words(text)) {
            guard case .same(let r, let h) = op, let word = byIndex[h], r < truth.count else { continue }
            errors.append(Double(abs(word.t0Ms - truth[r].t0Ms)))
            pairs.append([truth[r].t0Ms, word.t0Ms])
        }
        guard !errors.isEmpty else { return Accuracy(words: truth.count, matched: 0, meanAbsErrorMs: 0, medianAbsErrorMs: 0, p90AbsErrorMs: 0, within100Ms: 0, within200Ms: 0) }
        let sorted = errors.sorted()
        return Accuracy(
            words: truth.count, matched: errors.count,
            meanAbsErrorMs: errors.reduce(0, +) / Double(errors.count),
            medianAbsErrorMs: median(errors),
            p90AbsErrorMs: sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))],
            within100Ms: Double(errors.filter { $0 <= 100 }.count) / Double(errors.count),
            within200Ms: Double(errors.filter { $0 <= 200 }.count) / Double(errors.count),
            pairs: pairs
        )
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }
}
