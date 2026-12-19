import AegisCore
import XCTest

final class SpatialAudioCueTests: XCTestCase {
    private let right = SIMD3<Float>(1, 0, 0)

    func testStrikeFollowsContactAndTransfersPitchIntoMixer() throws {
        var actor = SurfaceStep(seed: 4)
        let hit = try XCTUnwrap(actor.contact(id: 1, grounded: true, at: [3, 5], heading: 0,
            material: .stone, wetness: 1, force: 1, footwear: .soft, action: .walk))
        let listener: SIMD3<Float> = [1, 2, 5]
        let clear = try XCTUnwrap(hit.spatial(height: 2, listener: listener, listenerRight: right))
        let blocked = try XCTUnwrap(hit.spatial(height: 2, listener: listener, listenerRight: right,
                                               obstruction: 1))
        XCTAssertEqual(clear.gain, [0, hit.gain / 2])
        XCTAssertEqual(clear.playbackRate, hit.pitch)
        XCTAssertEqual(blocked.gain.y, clear.gain.y * 0.2, accuracy: 1e-6)
        XCTAssertNil(hit.spatial(height: .nan, listener: listener, listenerRight: right))
        var mixer = try AudioCueMixer(maximumVoices: 1)
        let clip = try AudioCueMixer.Clip(monoSamples: [0, 1, 0], sampleRate: 48_000)
        XCTAssertEqual(mixer.play(clip, spatial: clear, priority: 1), .started)
        let samples = try mixer.render(frames: 4)
        XCTAssertEqual(samples[1].y, clear.gain.y * hit.pitch, accuracy: 1e-6)
        XCTAssertTrue(samples.allSatisfy { $0.x == 0 })
        XCTAssertEqual(mixer.activeVoices, 0)
    }

    func testPanFollowsListenerAndPreservesStereoPower() throws {
        func gain(_ position: SIMD3<Float>, _ axis: SIMD3<Float>) throws -> SIMD2<Float> {
            try XCTUnwrap(SpatialAudioCue(offset: position, listenerRight: axis)).gain
        }
        XCTAssertEqual(try gain(right, right), [0, 1])
        XCTAssertEqual(try gain(right, -right), [1, 0])
        XCTAssertEqual(try gain([0, 0, 1], [0, 0, 1]), [0, 1])
        for x: Float in [-1, -0.5, 0, 0.5, 1] {
            let output = try gain([x, 0, (1 - x*x).squareRoot()], right)
            XCTAssertEqual(output.x * output.x + output.y * output.y, 1, accuracy: 1e-6)
        }
        let center = try gain(.zero, right)
        XCTAssertEqual(center.x, center.y)
        XCTAssertEqual(center.x, Float(0.5).squareRoot(), accuracy: 1e-6)
        XCTAssertEqual(try gain([0, 0.5, 0], right), center)
        XCTAssertEqual(try gain(8 * right, right), [0, 0.125])
        let blocked = try XCTUnwrap(SpatialAudioCue(offset: 2 * right, listenerRight: right,
                                                    obstruction: 1, level: 0.5))
        XCTAssertEqual(blocked.gain.y, 0.05, accuracy: 1e-6)
    }

    func testDopplerUsesRadialVelocityAndLimitsCombinedRate() throws {
        func rate(_ listener: SIMD3<Float>, _ source: SIMD3<Float>, pitch: Float = 1) throws -> Float {
            try XCTUnwrap(SpatialAudioCue(offset: right, listenerRight: right,
                                         listenerVelocity: listener, sourceVelocity: source, pitch: pitch)).playbackRate
        }
        XCTAssertEqual(try rate(10 * right, -20 * right), 353 / 323, accuracy: 1e-6)
        XCTAssertEqual(try rate(-10 * right, 20 * right), 333 / 363, accuracy: 1e-6)
        XCTAssertEqual(try rate(35 * right, 35 * right), 1)
        XCTAssertEqual(try rate([0, 60, 0], [0, 0, 30]), 1)
        XCTAssertEqual(try rate(85 * right, -85 * right, pitch: 2), 2)
        XCTAssertEqual(try rate(-85 * right, 85 * right, pitch: 0.5), 0.5)
        let center = try XCTUnwrap(SpatialAudioCue(offset: .zero, listenerRight: right, sourceVelocity: right))
        XCTAssertEqual(center.playbackRate, 1)
    }

    func testRejectsInvalidFrameWithoutDisturbingPlayback() throws {
        let cue = try XCTUnwrap(SpatialAudioCue(offset: right, listenerRight: right, pitch: 0.5))
        let clip = try AudioCueMixer.Clip(monoSamples: [1, -1], sampleRate: 48_000)
        var mixer = try AudioCueMixer(maximumVoices: 1)
        XCTAssertEqual(mixer.play(clip, spatial: cue, priority: 1), .started)
        XCTAssertEqual(try mixer.render(frames: 1), [[0, 1]])
        for f: Float in [.nan, -.infinity, .infinity, .greatestFiniteMagnitude] {
            XCTAssertNil(SpatialAudioCue(offset: [0, f, 0], listenerRight: right))
            XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: [1, 0, f]))
        }
        for f: Float in [.nan, -.infinity, .infinity, -86, 86] {
            XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: right, listenerVelocity: [f, 0, 0]))
            XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: right, sourceVelocity: [0, f, 0]))
        }
        for f: Float in [.nan, .infinity, -0.001, 1.001] {
            XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: right, level: f))
            XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: right, obstruction: f))
        }
        XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: .zero))
        XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: 2 * right))
        for f: Float in [.nan, .infinity, 0.499, 2.001] {
            XCTAssertNil(SpatialAudioCue(offset: right, listenerRight: right, pitch: f))
        }
        XCTAssertThrowsError(try mixer.render(frames: 0))
        XCTAssertThrowsError(try AudioCueMixer.Clip(monoSamples: [.nan], sampleRate: 48_000))
        XCTAssertEqual(try mixer.render(frames: 4), [.zero, [0, -1], [0, -0.5], .zero])
        XCTAssertEqual(mixer.activeVoices, 0)
        XCTAssertEqual(mixer.play(clip, spatial: cue, priority: 1), .started)
        mixer.stopAll()
        XCTAssertEqual(mixer.logicalSampleBytes, 0)
    }

    func testFractionalCursorAndRetirementIndependentOfBlockSize() throws {
        var mixer = try AudioCueMixer(maximumVoices: 1)
        let clip = try AudioCueMixer.Clip(monoSamples: [1, 0, -1, 0, 1], sampleRate: 48_000)
        let fast = try XCTUnwrap(SpatialAudioCue(offset: -right, listenerRight: right, pitch: 2))
        XCTAssertEqual(mixer.play(clip, spatial: fast, priority: 1), .started)
        XCTAssertEqual(try mixer.render(frames: 4), [[1, 0], [-1, 0], [1, 0], .zero])
        XCTAssertEqual(mixer.activeVoices, 0)
        let moving = try XCTUnwrap(SpatialAudioCue(offset: right, listenerRight: right,
                                                  sourceVelocity: 34 * right))
        XCTAssertEqual(mixer.play(clip, spatial: moving, priority: 1), .started)
        var split = mixer
        let reference = try mixer.render(frames: 8)
        XCTAssertEqual(reference[1].y, 1 - 343 / 377, accuracy: 1e-6)
        XCTAssertEqual(try split.render(frames: 1) + split.render(frames: 2) + split.render(frames: 5), reference)
        XCTAssertEqual(split.logicalSampleBytes, 0)
    }
}
