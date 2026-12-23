import AppKit
import SwiftUI
import VoxKit

/// Offscreen renders of the Evaluation views from synthetic ideals, outputs
/// and picks: `VOX_HOME=<scratch> VoxApp --render-evaluation <dir>`. The
/// demo data is written into the scratch home only; no model is called.
@MainActor
enum EvaluationSnapshot {
    static let flag = "--render-evaluation"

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
        let config = EvaluationDemo.seed(paths: paths)
        VoxTheme.offscreenRender = true
        _ = NSApplication.shared

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            for state in ["pair", "revealed", "empty"] {
                let model = EvaluationModel(paths: paths, loadConfig: { config })
                var done = false
                model.reload { done = true }
                InsightsSnapshot.waitUntil(timeout: 5) { done }
                switch state {
                case "revealed": model.previewReveal(.left)
                case "empty": while model.pair != nil { model.skip() }
                default: break
                }
                let card = BlindCompareCard(model: model)
                    .padding(24)
                    .frame(width: 640, alignment: .topLeading)
                    .background(WindowBackdrop().ignoresSafeArea())
                let url = output.appendingPathComponent("blind-compare-\(state)-\(scheme).png")
                InsightsSnapshot.render(card, size: CGSize(width: 640, height: state == "empty" ? 240 : 420), appearance: appearance, to: url)
                print(url.path)
            }
        }
        exit(0)
    }
}

/// Synthetic evaluation data for renders: invented dictations, two
/// candidates' outputs, and a few picks. Never real transcripts.
enum EvaluationDemo {
    static let dictations: [(raw: String, ideal: String, challenger: String, app: String)] = [
        ("um move the design review to tuesday sorry wednesday at two and tell priya", "Move the design review to Wednesday at 2 and tell Priya.",
         "Move the design review to Tuesday, sorry, Wednesday at two and tell Priya.", "Slack"),
        ("can you check whether the nightly build uh the nightly export job finished", "Can you check whether the nightly export job finished?",
         "Can you check whether the nightly export job finished?", "Terminal"),
        ("the invoice is forty five hundred no fifty four hundred and it's due friday", "The invoice is $5,400 and it's due Friday.",
         "The invoice is $4,500, no, $5,400, and it's due Friday.", "Mail"),
        ("so first update the readme then bump the version then tag the release", "First update the README, then bump the version, then tag the release.",
         "Update the README, bump the version and tag the release.", "Notes"),
        ("tell the team the outage was the cache config not the database", "Tell the team the outage was the cache config, not the database.",
         "Tell the team the outage was the cache config.", "Slack"),
        ("let's meet at four thirty in the small room", "Let's meet at 4:30 in the small room.", "Let's meet at four thirty in the small room.", "Messages"),
    ]

    /// Writes the demo into `paths` (a scratch home) and returns its config.
    @discardableResult
    static func seed(paths: VoxPaths) -> VoxConfig {
        var config = VoxConfig()
        config.llm.baseURL = "http://127.0.0.1:9/v1"
        config.llm.model = "gemma3:4b"
        config.defaultMode = "smooth"
        config.evaluation = EvaluationConfig(candidates: [
            EvalCandidate(mode: "smooth", model: "qwen3:4b"),
            EvalCandidate(mode: "smooth", prompt: "smooth-lighter"),
        ])
        try? ConfigStore(paths: paths).save(config)
        try? PromptStore(paths: paths).save(PromptVariant(
            id: "smooth-lighter", mode: "smooth", label: "Lighter edit", prompt: "Edit the transcript lightly; keep the speaker's words.",
            createdAt: Date(timeIntervalSince1970: 1_797_000_000)
        ))
        let gold = GoldStore(paths: paths)
        let start = Date().addingTimeInterval(-6 * 86400)
        var cases: [GoldCase] = []
        for (index, item) in dictations.enumerated() {
            let goldCase = GoldCase(
                id: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", index + 1))!,
                createdAt: start.addingTimeInterval(Double(index) * 3600), raw: item.raw, ideal: item.ideal,
                source: index % 2 == 0 ? .edited : .marked, mode: "smooth",
                app: AppRef(bundleID: "demo.\(item.app.lowercased())", name: item.app), modelAtCapture: "gemma3:4b"
            )
            _ = try? gold.save(goldCase, begunAt: EraseStamp())
            cases.append(goldCase)
        }
        let candidates = EvalCandidates.resolve(config: config, prompts: PromptStore(paths: paths).variants(), modesWithIdeals: ["smooth"]).candidates
        let saved = gold.cases()
        let fingerprint = EvalEngine(paths: paths, config: config).fingerprints()
        var outputs: [EvalOutput] = []
        for (c, candidate) in candidates.enumerated() {
            for (index, goldCase) in saved.enumerated() {
                let item = dictations[index]
                // The live one mostly matches; the others miss in their own ways.
                let text = c == 0 ? (index == 5 ? item.challenger : item.ideal) : c == 1 ? item.challenger : (index % 3 == 0 ? item.challenger : item.ideal)
                let score = EvalScoring.score(raw: goldCase.raw, output: text, ideal: goldCase.ideal, outputGuard: candidate.mode.effectiveOutputGuard)
                outputs.append(EvalOutput(
                    candidateKey: candidate.key, caseID: goldCase.id, caseRevision: goldCase.revision, output: text, error: nil,
                    latencyMs: [820, 1430, 900][c] + index * 37, score: score, ranAt: start.addingTimeInterval(Double(5 * 86400 + index * 60)),
                    cold: index == 0, inputsHash: fingerprint(candidate, goldCase)
                ))
            }
        }
        let results = EvalResultsStore(paths: paths)
        _ = try? results.record(outputs, keepingCases: Set(saved.map(\.id)), begunAt: EraseStamp())
        for (c, candidate) in candidates.enumerated() {
            for day in 0..<4 {
                results.appendRun(EvalRunRecord(
                    at: start.addingTimeInterval(Double(day) * 86400 + 3 * 3600), trigger: .scheduled, candidateKey: candidate.key,
                    mode: "smooth", model: candidate.model, promptLabel: candidate.promptLabel, corpusVersion: GoldStore.version(of: saved),
                    cases: 3 + day, errors: [1, 4, 2][c], meanSimilarity: [0.91, 0.78, 0.86][c] + Double(day) * 0.01,
                    p50LatencyMs: [820, 1430, 900][c]
                ), begunAt: EraseStamp())
            }
        }
        let picks = PickStore(paths: paths)
        if candidates.count >= 2 {
            for (index, goldCase) in saved.prefix(3).enumerated() {
                _ = try? picks.add(ComparePick(
                    at: start.addingTimeInterval(Double(index) * 7200), caseID: goldCase.id, caseRevision: goldCase.revision,
                    leftKey: candidates[0].key, rightKey: candidates[1].key, verdict: index == 1 ? .tie : .left
                ), begunAt: EraseStamp())
            }
        }
        return config
    }
}
