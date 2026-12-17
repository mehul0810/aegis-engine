import AegisCore
import XCTest

final class AudioCueMixerTests: XCTestCase {
    private typealias Mixer = AudioCueMixer
    private func clip(_ samples: [Float]) throws -> Mixer.Clip {
        try Mixer.Clip(monoSamples: samples, sampleRate: 48_000)
    }

    func testMalformedInputsPreservePlayingVoiceAndCursor() throws {
        for count in [Int.min, 0, 17, Int.max] {
            XCTAssertThrowsError(try Mixer(maximumVoices: count))
        }
        XCTAssertThrowsError(try Mixer.Clip(monoSamples: [1], sampleRate: 44_100))
        XCTAssertThrowsError(try clip([]))
        XCTAssertThrowsError(try clip(Array(repeating: 0, count: 48_001)))
        let cue = try clip([0.5, -1, 1])
        var mixer = try Mixer(maximumVoices: 1)
        XCTAssertEqual(try mixer.play(cue, gain: [1, 0.5], priority: 1), .started)
        XCTAssertEqual(try mixer.render(frames: 1), [[0.5, 0.25]])
        for value: Float in [.nan, .infinity, -.infinity, -1.1, 1.1] {
            XCTAssertThrowsError(try clip([0, value]))
            XCTAssertThrowsError(try mixer.play(cue, gain: [value, 1], priority: 2))
            XCTAssertThrowsError(try mixer.play(cue, gain: [1, value], priority: 2))
        }
        XCTAssertThrowsError(try mixer.play(cue, gain: [0, -0.01], priority: 2))
        for count in [Int.min, 0, 1025, Int.max] {
            XCTAssertThrowsError(try mixer.render(frames: count))
        }
        XCTAssertEqual(try mixer.render(frames: 3), [[-1, -0.5], [1, 0.5], .zero])
        XCTAssertEqual(mixer.activeVoices, 0)
        XCTAssertEqual(try mixer.play(cue, gain: [0, 1], priority: 2), .started)
        XCTAssertEqual(try mixer.render(frames: 1), [[0, 0.5]])
    }

    func testAdmissionOrderPriorityAndFinalSaturation() throws {
        var mixer = try Mixer(maximumVoices: 3)
        let cue = try clip([1, -1])
        XCTAssertEqual(try mixer.play(cue, gain: [0, 1], priority: 1), .started)
        XCTAssertEqual(try mixer.play(cue, gain: [1, 0], priority: 2), .started)
        XCTAssertEqual(try mixer.play(cue, gain: [1, 0.5], priority: 1), .started)
        XCTAssertEqual(try mixer.play(cue, gain: [0, 1], priority: 1), .refused)
        XCTAssertEqual(try mixer.play(clip([-1, 1]), gain: [1, 1], priority: 2), .replaced)
        // Must sum both +1 contributions before subtracting 1 on the left.
        XCTAssertEqual(try mixer.render(frames: 2), [[1, -0.5], [-1, 0.5]])
        XCTAssertEqual(mixer.logicalSampleBytes, 0)
    }

    func testMaximumWorkAndTeardown() throws {
        var mixer = try Mixer(maximumVoices: 16)
        let cue = try clip((0..<48_000).map { $0.isMultiple(of: 2) ? 1 : -1 })
        for _ in 0..<2 {
            for _ in 0..<16 {
                XCTAssertEqual(try mixer.play(cue, gain: [1, 1], priority: 1), .started)
            }
            XCTAssertEqual(mixer.activeVoices, 16)
            XCTAssertEqual(mixer.logicalSampleBytes, 3_072_000)
            let block = try mixer.render(frames: 1024)
            XCTAssertEqual(block.count, 1024)
            XCTAssertEqual(block.first, [1, 1])
            XCTAssertEqual(block.last, [-1, -1])
            mixer.stopAll()
            XCTAssertEqual(mixer.activeVoices, 0)
            XCTAssertEqual(mixer.logicalSampleBytes, 0)
            XCTAssertEqual(try mixer.render(frames: 1), [.zero])
        }
    }
}
