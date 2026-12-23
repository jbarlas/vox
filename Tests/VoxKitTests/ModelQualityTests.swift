import XCTest

@testable import VoxKit

final class ModelQualityTests: XCTestCase {
    func testOrderCoversTheCatalog() {
        XCTAssertEqual(Set(ModelQuality.order), Set(ModelCatalog.all.map(\.id)))
        XCTAssertEqual(ModelQuality.order.first, "large-v3")
        XCTAssertEqual(ModelQuality.order.last, "tiny.en")
    }

    func testRank() {
        XCTAssertLessThan(ModelQuality.rank("large-v3-turbo"), ModelQuality.rank("small.en"))
        XCTAssertEqual(ModelQuality.rank("unknown-model"), ModelQuality.order.count)
        XCTAssertEqual(
            ModelQuality.ranked(installed: ["tiny.en", "large-v3-turbo", "small.en", "custom"], excluding: "small.en"),
            ["large-v3-turbo", "tiny.en", "custom"])
    }

    private func models(_ assignments: [ModelQuality.Assignment]) -> [String?] { assignments.map(\.model) }

    func testWalkthroughSetup() {
        // §5.9: small.en in use, large-v3-turbo installed.
        let result = ModelQuality.assign(dictationModel: "small.en", installed: ["small.en", "large-v3-turbo", "base.en"])
        XCTAssertEqual(result.map(\.variant), [.v1, .v2, .v3, .v4])
        XCTAssertEqual(models(result), ["small.en", "large-v3-turbo", "large-v3-turbo", "base.en"])
        XCTAssertTrue(result.allSatisfy { $0.skippedForMemory.isEmpty })
    }

    func testBestInstalledIsNeverTheDictationModel() {
        let result = ModelQuality.assign(dictationModel: "large-v3", installed: ["large-v3", "medium.en"])
        XCTAssertEqual(models(result), ["large-v3", "medium.en", "medium.en", nil])
    }

    func testMemoryGuardFallsThrough() {
        let installed: Set<String> = ["small.en", "large-v3", "large-v3-turbo", "base.en"]
        let result = ModelQuality.assign(dictationModel: "small.en", installed: installed) { $0 != "large-v3" }
        XCTAssertEqual(models(result), ["small.en", "large-v3-turbo", "large-v3-turbo", "base.en"])
        XCTAssertEqual(result[1].skippedForMemory, ["large-v3"])
        XCTAssertEqual(result[3].skippedForMemory, [])

        let tight = ModelQuality.assign(dictationModel: "small.en", installed: installed) { $0 == "base.en" || $0 == "small.en" }
        XCTAssertEqual(models(tight), ["small.en", "base.en", "base.en", nil])
        XCTAssertEqual(tight[1].skippedForMemory, ["large-v3", "large-v3-turbo"])

        let none = ModelQuality.assign(dictationModel: "small.en", installed: installed) { _ in false }
        XCTAssertEqual(models(none), [nil, nil, nil, nil])
        XCTAssertEqual(none[0].skippedForMemory, ["small.en"])
    }

    func testMissingModels() {
        XCTAssertEqual(models(ModelQuality.assign(dictationModel: "small.en", installed: ["small.en"])), ["small.en", nil, nil, nil])
        // The dictation's model was deleted since.
        XCTAssertEqual(
            models(ModelQuality.assign(dictationModel: "medium.en", installed: ["tiny.en"])), [nil, "tiny.en", "tiny.en", nil])
    }
}
