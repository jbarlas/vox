import Foundation

/// The quality order of whisper.cpp models for diagnosis and re-checks
/// (FR-6.5): Vox always uses the best installed model, never downloads one.
public enum ModelQuality {
    /// Best first. Every id is in `ModelCatalog`.
    public static let order = [
        "large-v3", "large-v3-turbo", "large-v3-turbo-q5_0", "medium.en", "small.en", "base.en", "tiny.en",
    ]

    /// Lower is better; unknown ids sort last.
    public static func rank(_ id: String) -> Int { order.firstIndex(of: id) ?? order.count }

    /// Installed models, best first, excluding `excluding`.
    public static func ranked(installed: Set<String>, excluding: String? = nil) -> [String] {
        installed.filter { $0 != excluding }.sorted { (rank($0), $0) < (rank($1), $1) }
    }

    public enum Variant: String, Sendable, Equatable, CaseIterable {
        case v1, v2, v3, v4
    }

    public struct Assignment: Sendable, Equatable {
        public var variant: Variant
        /// nil when no model can run it.
        public var model: String?
        /// Models passed over because they failed the memory guard.
        public var skippedForMemory: [String]
    }

    /// FR-6.5's variants for a dictation made with `dictationModel` (D): V1
    /// is D; V2 and V3 are B1, the best installed model other than D; V4 is
    /// B2, the next below B1. A model that fails `fits` (the memory guard)
    /// is replaced by the next one down, and recorded as skipped. V1 never
    /// moves: it exists to reproduce R.
    public static func assign(
        dictationModel: String, installed: Set<String>, fits: (String) -> Bool = { _ in true }
    ) -> [Assignment] {
        let others = ranked(installed: installed, excluding: dictationModel)
        func firstFitting(from start: Int) -> (model: String?, index: Int, skipped: [String]) {
            var skipped: [String] = []
            var index = start
            while index < others.count {
                if fits(others[index]) { return (others[index], index, skipped) }
                skipped.append(others[index])
                index += 1
            }
            return (nil, index, skipped)
        }
        let v1Fits = installed.contains(dictationModel) && fits(dictationModel)
        let b1 = firstFitting(from: 0)
        let b2 = firstFitting(from: b1.index + 1)
        return [
            Assignment(
                variant: .v1, model: v1Fits ? dictationModel : nil,
                skippedForMemory: installed.contains(dictationModel) && !v1Fits ? [dictationModel] : []),
            Assignment(variant: .v2, model: b1.model, skippedForMemory: b1.skipped),
            Assignment(variant: .v3, model: b1.model, skippedForMemory: b1.skipped),
            Assignment(variant: .v4, model: b2.model, skippedForMemory: b2.skipped),
        ]
    }
}
