import XCTest

@testable import VoxKit

final class MeetingChunksTests: XCTestCase {
    func testAShortRecordingIsOneChunk() {
        XCTAssertEqual(MeetingChunks.starts(samples: Array(repeating: 0.1, count: 1000), sampleRate: 100, chunkSeconds: 8), [0])
    }

    func testCutsLandOnTheQuietestMomentNearEachTarget() {
        // 100 Hz, 30 s of "speech" with a silent 0.2 s at 9.4 s and 19.0 s.
        var samples = Array(repeating: Float(0.5), count: 3000)
        for i in 940..<960 { samples[i] = 0 }
        for i in 1900..<1920 { samples[i] = 0 }
        let starts = MeetingChunks.starts(samples: samples, sampleRate: 100, chunkSeconds: 10, searchSeconds: 1)
        XCTAssertEqual(starts, [0, 940, 1900])
    }

    func testJoinShiftsTimesAndWordIndicesOntoTheRecording() {
        let a = TimedTranscript(
            text: "Hello there.", segments: [TimedSegment(text: "Hello there.", startMs: 0, endMs: 900)],
            words: [TimedWord(wordIndex: 0, t0Ms: 0, t1Ms: 400, p: 1), TimedWord(wordIndex: 1, t0Ms: 400, t1Ms: 900, p: 1)],
            language: "en"
        )
        let silent = TimedTranscript(text: "", segments: [], words: [], language: "en")
        let b = TimedTranscript(
            text: "Hi.", segments: [TimedSegment(text: "Hi.", startMs: 100, endMs: 500)],
            words: [TimedWord(wordIndex: 0, t0Ms: 100, t1Ms: 500, p: 1)], language: "en"
        )
        let joined = MeetingChunks.join([(0, a), (600_000, silent), (1_200_000, b)])
        XCTAssertEqual(joined.text, "Hello there. Hi.")
        XCTAssertEqual(joined.segments.map(\.startMs), [0, 1_200_100])
        XCTAssertEqual(joined.words?.map(\.wordIndex), [0, 1, 2])
        XCTAssertEqual(joined.words?.last?.t0Ms, 1_200_100)
        XCTAssertEqual(joined.language, "en")
        // The merge accepts the joined transcript's word times.
        let merged = DiarizationMerge.merge(joined, turns: [SpeakerTurn(speaker: "a", startMs: 0, endMs: 1_300_000)])
        XCTAssertEqual(merged.segments.map(\.text), ["Hello there.", "Hi."])
    }
}
