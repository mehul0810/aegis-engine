import AegisCore
import XCTest

final class FacialPerformanceTests: XCTestCase {
    func testSpeechAndBlinkPreserveHeldExpressionAcrossSeeks() throws {
        let take = try XCTUnwrap(FacialPerformance(expressions: [
            .init(tick: 2, gaze: [-1,0], smile: 0.75, brow: -1),
            .init(tick: 10, gaze: [1,0], blink: 1, smile: 0.75, brow: 1)
        ], visemes: [.init(tick: 0), .init(tick: 6, jaw: 1, round: 0.5), .init(tick: 12)], maximumKeys: 5))
        XCTAssertEqual(take.keyCount, 5)
        let peak = try XCTUnwrap(take.sample(at: 6))
        XCTAssertEqual(peak.smile, 0.75)
        XCTAssertEqual(peak.jaw, 1)
        XCTAssertEqual(peak.round, 0.5)
        XCTAssertEqual(peak.gaze, .zero)
        XCTAssertEqual(peak.brow, 0)
        XCTAssertEqual(peak.blink, 0.5)
        XCTAssertEqual(take.sample(at: 3)?.jaw, 0.5)
        XCTAssertEqual(take.sample(at: .greatestFiniteMagnitude)?.blink, 1)
        XCTAssertEqual(take.sample(at: 0)?.gaze.x, -1)
        for bad in [Double.nan, .infinity, -1] { XCTAssertNil(take.sample(at: bad)) }
        XCTAssertEqual(take.sample(at: 6), peak)
    }

    func testAudioFrameSeeksAndDistanceFadePreserveExpression() throws {
        let take = try XCTUnwrap(FacialPerformance(expressions: [.init(tick: 0, smile: 0.75)],
            visemes: [.init(tick: 0), .init(tick: 60, jaw: 1, round: 0.5)], maximumKeys: 3))
        for rate in [44_100, 48_000, 96_000] {
            for frame in [rate, 0, rate / 2, rate / 2, rate] {
                let exact = take.sample(at: Double(frame * 60) / Double(rate))
                XCTAssertEqual(take.sample(audioFrame: UInt64(frame), sampleRate: rate, ticksPerSecond: 60), exact)
            }
        }
        for weight: Float in [0, 0.25, 0.5, 1] {
            let pose = try XCTUnwrap(take.sample(audioFrame: 48000, sampleRate: 48000,
                                                ticksPerSecond: 60, articulation: weight))
            XCTAssertEqual(pose.smile, 0.75)
            XCTAssertEqual(pose.jaw, weight)
            XCTAssertEqual(pose.round, weight * 0.5)
        }
        XCTAssertNil(take.sample(audioFrame: .max, sampleRate: 48000, ticksPerSecond: 60))
        XCTAssertNil(take.sample(audioFrame: 0, sampleRate: 0, ticksPerSecond: 60))
        XCTAssertNil(take.sample(audioFrame: 0, sampleRate: 48000, ticksPerSecond: 60, articulation: .nan))
        XCTAssertEqual(take.sample(audioFrame: 48000, sampleRate: 48000, ticksPerSecond: 60), take.sample(at: 60))
    }

    func testAdmissionAndSingleTrackFallback() throws {
        typealias Cue = FacialPerformance.Viseme
        for key in [FacialPerformance.Expression(tick: 1, gaze: [.nan,0]), .init(tick: 1, blink: 2),
                    .init(tick: 1, smile: -1), .init(tick: 1, brow: .infinity)] {
            XCTAssertNil(FacialPerformance(expressions: [key], visemes: [], maximumKeys: 1))
        }
        for keys in [[Cue(tick: 1), Cue(tick: 1)], [Cue(tick: 2), Cue(tick: 0)],
                     [Cue(tick: 1, jaw: .nan)], [Cue(tick: 0, round: -1)], []] {
            XCTAssertNil(FacialPerformance(expressions: [], visemes: keys, maximumKeys: 2))
        }
        XCTAssertNil(FacialPerformance(expressions: [.init(tick: 1)], visemes: [.init(tick: 0)], maximumKeys: 1))
        XCTAssertNil(FacialPerformance(expressions: [.init(tick: 1)], visemes: [], maximumKeys: 4097))
        let speech = try XCTUnwrap(FacialPerformance(expressions: [], visemes: [.init(tick: 1, jaw: 0.8)], maximumKeys: 1))
        XCTAssertEqual(speech.sample(at: 0.5)?.jaw, 0.8)
        XCTAssertEqual(speech.sample(at: 1)?.smile, 0)
        let silent = try XCTUnwrap(FacialPerformance(expressions: [.init(tick: 1, blink: 1)], visemes: [], maximumKeys: 1))
        XCTAssertEqual(silent.sample(at: 2)?.jaw, 0)
    }
}
