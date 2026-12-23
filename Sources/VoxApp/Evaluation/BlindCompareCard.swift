import SwiftUI
import VoxKit

/// Blind A/B: what you said, then two candidates' outputs in random order
/// with nothing saying which is which. After a pick, each side names its
/// model and prompt. Uses only outputs the engine already scored, so a pick
/// sends nothing anywhere. Keys A, B, T (tie), X (both wrong), S (skip).
struct BlindCompareCard: View {
    @ObservedObject var model: EvaluationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Blind compare").font(VoxTheme.sectionFont).foregroundStyle(VoxTheme.headerText)
                Spacer()
                if !model.snapshot.picks.isEmpty {
                    Text("\(model.snapshot.picks.count) pick\(model.snapshot.picks.count == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(VoxTheme.secondaryText)
                }
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 14) {
                if let pair = model.pair {
                    content(pair)
                } else {
                    empty
                }
                if let error = model.pickError {
                    Text(error).font(.caption).foregroundStyle(VoxTheme.destructiveText)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .voxCard()
            Text("Which output is closer to what you meant? Picks rank candidates by your own judgment. Sides are shuffled, and names appear after you pick.")
                .font(.caption).foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 6) {
            let caughtUp = !model.snapshot.picks.isEmpty
            Text(caughtUp ? "You're caught up" : "Nothing to compare yet").font(.system(size: 13, weight: .semibold))
            Text(caughtUp
                ? "You've judged every pair that differs. New pairs appear after the next run, or when you save more ideals."
                : "Blind compare needs two candidates with different outputs for the same ideal. Add a model or prompt version to compare, and let a run finish.")
                .font(.system(size: 12.5)).foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func content(_ pair: ComparePair) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("YOU SAID · \(pair.goldCase.scenario.uppercased())")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(VoxTheme.secondaryText)
            Text(pair.goldCase.raw)
                .font(.system(size: 13)).foregroundStyle(VoxTheme.secondaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack(alignment: .top, spacing: 12) {
            side("A", pair.left, picked: model.revealed.map { $0.verdict == .left })
            side("B", pair.right, picked: model.revealed.map { $0.verdict == .right })
        }
        .fixedSize(horizontal: false, vertical: true)
        if let revealed = model.revealed {
            HStack(spacing: 10) {
                Text(revealSummary(revealed)).font(.system(size: 12.5)).foregroundStyle(VoxTheme.secondaryText)
                Spacer()
                Button("Next Pair") { model.nextPair() }
                    .voxButton(.primary)
                    .keyboardShortcut(.return, modifiers: [])
            }
        } else {
            HStack(spacing: 8) {
                Button("A Is Better") { model.pick(.left) }.voxButton(.primary).keyboardShortcut("a", modifiers: [])
                Button("B Is Better") { model.pick(.right) }.voxButton(.primary).keyboardShortcut("b", modifiers: [])
                Button("Tie") { model.pick(.tie) }.voxButton().keyboardShortcut("t", modifiers: [])
                Button("Both Wrong") { model.pick(.bothBad) }.voxButton().keyboardShortcut("x", modifiers: [])
                Spacer(minLength: 0)
                Button("Skip") { model.skip() }.voxButton().keyboardShortcut("s", modifiers: [])
            }
        }
    }

    private func side(_ letter: String, _ output: EvalOutput, picked: Bool?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(letter)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(picked == true ? Color.white : VoxTheme.accentText)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(picked == true ? VoxTheme.accent : VoxTheme.accent.opacity(0.14)))
                if picked != nil, let candidate = model.candidate(output.candidateKey) {
                    Text(candidate.title).font(.system(size: 12, weight: .medium)).foregroundStyle(VoxTheme.secondaryText)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if picked == true { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(VoxTheme.accentText) }
            }
            Text(output.output ?? "")
                .font(.system(size: 13.5))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VoxTheme.textWell.opacity(0.6)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(picked == true ? VoxTheme.accent : Color.primary.opacity(0.08), lineWidth: picked == true ? 1.5 : 1)
        )
    }

    private func revealSummary(_ pick: ComparePick) -> String {
        switch pick.verdict {
        case .left, .right:
            let winner = pick.winner.flatMap(model.candidate)?.title ?? "it"
            return "You picked \(winner)."
        case .tie: return "A tie."
        case .bothBad: return "Neither. If the ideal needs work, edit it in History."
        }
    }
}
