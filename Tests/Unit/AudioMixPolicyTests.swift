import AegisCore
import XCTest

final class AudioMixPolicyTests: XCTestCase {
    private func profile(headroom: Double = 1, dialogue: Double = 0.25,
                         important: Double = 0.1) throws -> AudioMixProfile {
        try XCTUnwrap(AudioMixProfile(dialogueBackgroundGain: dialogue,
            importantBackgroundGain: important, attackSeconds: 0.001,
            releaseSeconds: 0.002, sampleHeadroom: headroom))
    }

    private func clip(_ length: Int, _ sample: Float) throws -> AudioCueMixer.Clip {
        try AudioCueMixer.Clip(monoSamples: Array(repeating: sample, count: length), sampleRate: 48_000)
    }

    func testHeadroomReservesDialogueAndImportantBeforeOtherBuses() throws {
        var mixer = try AudioCueMixer(maximumVoices: 5)
        mixer.configureMix(profile: try profile(headroom: 0.75, dialogue: 1, important: 1))
        let value = try clip(2, 1)
        XCTAssertEqual(try mixer.play(value, gain: [0.5, 0], priority: 4, bus: .dialogue), .started)
        XCTAssertEqual(try mixer.play(value, gain: [0, 0.25], priority: 3, bus: .effects, important: true), .started)
        XCTAssertEqual(try mixer.play(value, gain: [1, 1], priority: 0, bus: .music), .started)
        // The protected peak upper bound is 0.5. Background has only 0.25
        // left on both channels, preserving the stereo balance of each source.
        XCTAssertEqual(try mixer.render(frames: 1), [[0.75, 0.5]])
        XCTAssertEqual(mixer.activeVoices, 3)
        XCTAssertEqual(try mixer.render(frames: 1), [[0.75, 0.5]])
        XCTAssertEqual(mixer.activeVoices, 0)
    }

    func testExcessProtectedVoicesRemainBoundedAndNoCancellationAssumption() throws {
        var mixer = try AudioCueMixer(maximumVoices: 3)
        mixer.configureMix(profile: try profile(headroom: 0.5, dialogue: 1, important: 1))
        let positive = try clip(1, 1)
        let negative = try clip(1, -1)
        _ = try mixer.play(positive, gain: [1, 1], priority: 4, bus: .dialogue)
        _ = try mixer.play(negative, gain: [1, 0], priority: 3, bus: .effects, important: true)
        _ = try mixer.play(positive, gain: [1, 1], priority: 1, bus: .ambience)
        // No credit for cancellation on the left; conservative scale is 0.25.
        XCTAssertEqual(try mixer.render(frames: 1), [[0, 0.25]])
    }

    func testCueEnvelopeRecoversAndIsIndependentOfRenderBlockGrouping() throws {
        var whole = try AudioCueMixer(maximumVoices: 4)
        whole.configureMix(profile: try profile())
        _ = try whole.play(clip(512, 1), gain: [0.2, 0.2], priority: 0, bus: .ambience)
        _ = try whole.play(clip(48, 1), gain: [0.1, 0.1], priority: 3, bus: .dialogue)
        _ = try whole.play(clip(96, 1), gain: [0.1, 0.1], priority: 2, bus: .effects, important: true)
        var subdivided = whole
        let mixed = try whole.render(frames: 512)
        var parts = [SIMD2<Float>]()
        for count in [17, 31, 100, 364] {
            parts += try subdivided.render(frames: count)
        }
        XCTAssertEqual(mixed, parts)
        XCTAssertEqual(whole.mixBackgroundGain, subdivided.mixBackgroundGain)

        var state = try AudioCueMixer(maximumVoices: 2)
        state.configureMix(profile: try profile())
        _ = try state.play(clip(512, 1), gain: [0.1, 0.1], priority: 0, bus: .music)
        _ = try state.play(clip(48, 1), gain: [0.1, 0.1], priority: 1, bus: .dialogue)
        _ = try state.render(frames: 48)
        let duck = try XCTUnwrap(state.mixBackgroundGain)
        XCTAssertLessThan(duck, 1)
        XCTAssertGreaterThan(duck, 0.25)
        XCTAssertThrowsError(try state.render(frames: 0))
        XCTAssertEqual(state.mixBackgroundGain, duck)
        _ = try state.render(frames: 300)
        XCTAssertGreaterThan(try XCTUnwrap(state.mixBackgroundGain), duck)
        state.stopAll()
        XCTAssertEqual(state.mixBackgroundGain, 1)
    }

    func testUserMutesDoNotDuckOrStopClockAndSurviveProfileChanges() throws {
        var mixer = try AudioCueMixer(maximumVoices: 4)
        let levels = try XCTUnwrap(AudioBusLevels(dialogue: 0, effects: 0.5, ambience: 0, music: 1))
        mixer.configureMix(profile: try profile(), levels: levels)
        let value = try clip(3, 1)
        _ = try mixer.play(value, gain: [0.5, 0.5], priority: 2, bus: .dialogue)
        _ = try mixer.play(value, gain: [0.5, 0.5], priority: 2, bus: .ambience, important: true)
        _ = try mixer.play(value, gain: [0.4, 0], priority: 1, bus: .effects)
        _ = try mixer.play(value, gain: [0, 0.4], priority: 1, bus: .music)
        XCTAssertEqual(try mixer.render(frames: 1), [[0.2, 0.4]])
        XCTAssertEqual(mixer.mixBackgroundGain, 1)
        mixer.configureMix(profile: try profile(dialogue: 0.1, important: 0.05))
        XCTAssertEqual(mixer.mixLevels, levels)
        XCTAssertEqual(try mixer.render(frames: 2), [[0.2, 0.4], [0.2, 0.4]])
        XCTAssertEqual(mixer.activeVoices, 0)
        mixer.stopAll()
        XCTAssertEqual(mixer.mixLevels, levels)
    }

    func testEnablingDuringSpatialPlaybackPreservesCursor() throws {
        var mixer = try AudioCueMixer(maximumVoices: 1)
        let cue = try XCTUnwrap(SpatialAudioCue(offset: .zero, listenerRight: [1, 0, 0], pitch: 2))
        let source = try AudioCueMixer.Clip(monoSamples: [0, 1, 0.25, 1, -0.5], sampleRate: 48_000)
        _ = mixer.play(source, spatial: cue, priority: 1, bus: .dialogue)
        XCTAssertEqual(try mixer.render(frames: 1), [.zero])
        mixer.configureMix(profile: try profile(dialogue: 1, important: 1))
        let remainder = try mixer.render(frames: 2)
        XCTAssertEqual(remainder[0].x, cue.gain.x * 0.25, accuracy: 1e-6)
        XCTAssertEqual(remainder[1].x, cue.gain.x * -0.5, accuracy: 1e-6)
        XCTAssertEqual(mixer.activeVoices, 0)
    }

    func testMalformedProfileAndLevelsAreRejected() {
        XCTAssertNil(AudioBusLevels(dialogue: .nan, effects: 1, ambience: 1, music: 1))
        XCTAssertNil(AudioBusLevels(dialogue: 1, effects: -0.1, ambience: 1, music: 1))
        XCTAssertNil(AudioMixProfile(dialogueBackgroundGain: 1, importantBackgroundGain: 1,
            attackSeconds: 0, releaseSeconds: 1, sampleHeadroom: 1))
        XCTAssertNil(AudioMixProfile(dialogueBackgroundGain: 1, importantBackgroundGain: .infinity,
            attackSeconds: 1, releaseSeconds: 1, sampleHeadroom: 1))
        XCTAssertNil(AudioMixProfile(dialogueBackgroundGain: 1, importantBackgroundGain: 1,
            attackSeconds: 1, releaseSeconds: 1, sampleHeadroom: 1.1))
    }
}
