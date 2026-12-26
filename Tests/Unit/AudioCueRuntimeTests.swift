import AegisCore
import XCTest

final class AudioCueRuntimeTests: XCTestCase {
    private func catalog() throws -> AudioCueRuntime.Catalog {
        let clip = try AudioCueMixer.Clip(monoSamples: [0, 0, 0, 0], sampleRate: 48_000)
        return try XCTUnwrap(AudioCueRuntime.Catalog(clips: [1: clip], maximumLogicalBytes: 16))
    }

    private func event(_ id: UInt64, generation: UInt64 = 1, clip: UInt64 = 1,
                       priority: UInt8 = 1, placement: AudioCueRuntime.Placement = .stereo([1, 1]))
        -> AudioCueRuntime.Event {
        .init(generation: generation, sequence: id, clipID: clip, placement: placement, priority: priority)
    }

    func testPendingPressureAndExistingVoicePressureWithMonotonicEvents() throws {
        var runtime = try AudioCueRuntime(generation: 1, catalog: catalog(), maximumVoices: 1, maximumPending: 2)
        XCTAssertEqual(try runtime.enqueue(event(1)), .queued)
        XCTAssertEqual(try runtime.enqueue(event(2)), .queued)
        XCTAssertEqual(try runtime.enqueue(event(3)), .refused)
        XCTAssertThrowsError(try runtime.enqueue(event(3, priority: 10)))
        XCTAssertEqual(try runtime.enqueue(event(4, priority: 10)), .replaced(sequence: 1))
        XCTAssertEqual(runtime.pendingCount, 2)
        XCTAssertThrowsError(try runtime.enqueue(event(5, clip: 2)))
        XCTAssertThrowsError(try runtime.enqueue(event(5, placement: .stereo([.nan, 1]))))
        XCTAssertThrowsError(try runtime.drain(maximumEvents: 0))
        let receipts = try runtime.drain(maximumEvents: 2)
        XCTAssertEqual(receipts.map(\.sequence), [2, 4])
        XCTAssertEqual(receipts.map(\.voiceAdmission), [.started, .replaced])
        XCTAssertEqual(runtime.activeVoices, 1)
        XCTAssertEqual(runtime.activeVoiceLogicalBytes, 16)
        XCTAssertEqual(runtime.residentLogicalBytes, 16)
        XCTAssertEqual(try runtime.enqueue(event(5)), .queued)
        XCTAssertEqual(try runtime.drain(maximumEvents: 1).first?.voiceAdmission, .refused)
    }

    func testPauseDisconnectGenerationRejectionAndResourceRelease() throws {
        var runtime = try AudioCueRuntime(generation: 1, catalog: catalog(), maximumVoices: 2, maximumPending: 4)
        let cue = try XCTUnwrap(SpatialAudioCue(offset: [1, 0, 0], listenerRight: [1, 0, 0]))
        let profile = try XCTUnwrap(AudioMixProfile(dialogueBackgroundGain: 0.5,
            importantBackgroundGain: 0.25, attackSeconds: 0.05, releaseSeconds: 0.1, sampleHeadroom: 1))
        let levels = try XCTUnwrap(AudioBusLevels(dialogue: 1, effects: 1, ambience: 1, music: 0))
        runtime.configureMix(profile: profile, levels: levels)
        _ = try runtime.enqueue(event(1, placement: .spatial(cue)))
        _ = try runtime.drain(maximumEvents: 1)
        _ = try runtime.enqueue(event(2))
        XCTAssertTrue(runtime.pause())
        XCTAssertEqual(runtime.pendingCount, 0)
        XCTAssertEqual(runtime.activeVoices, 1)
        XCTAssertNil(try runtime.render(frames: 2))
        XCTAssertThrowsError(try runtime.enqueue(event(3)))
        XCTAssertTrue(runtime.resume())
        XCTAssertThrowsError(try runtime.enqueue(event(2)))
        XCTAssertEqual(try runtime.enqueue(event(3)), .queued)
        runtime.disconnect()
        XCTAssertEqual(runtime.phase, .disconnected)
        XCTAssertEqual(runtime.pendingCount, 0)
        XCTAssertEqual(runtime.activeVoices, 0)
        XCTAssertEqual(runtime.residentLogicalBytes, 0)
        XCTAssertNil(try runtime.render(frames: 2))
        XCTAssertThrowsError(try runtime.reconnect(generation: 1, catalog: catalog()))
        try runtime.reconnect(generation: 2, catalog: catalog())
        XCTAssertEqual(runtime.mixLevels, levels)
        XCTAssertThrowsError(try runtime.enqueue(event(100)))
        XCTAssertEqual(try runtime.enqueue(event(1, generation: 2)), .queued)
        XCTAssertEqual(try runtime.drain(maximumEvents: 1).first?.voiceAdmission, .started)
        XCTAssertNotNil(try runtime.render(frames: 4))
        XCTAssertEqual(runtime.activeVoices, 0)
        runtime.close()
        runtime.close()
        XCTAssertEqual(runtime.phase, .closed)
        XCTAssertEqual(runtime.residentLogicalBytes, 0)
        XCTAssertThrowsError(try runtime.reconnect(generation: 3, catalog: catalog()))
    }

    func testConfirmedSurfaceContactQueuesResidentImpactBeforeOptionalRustle() throws {
        let clip = try AudioCueMixer.Clip(monoSamples: [0, 0, 0, 0], sampleRate: 48_000)
        let resident = try XCTUnwrap(AudioCueRuntime.Catalog(clips: [1: clip, 2: clip], maximumLogicalBytes: 32))
        let impact = try XCTUnwrap(SurfaceStepSoundCatalog.Variants(sampleIDs: [9, 1]))
        let rustle = try XCTUnwrap(SurfaceStepSoundCatalog.Variants(sampleIDs: [2]))
        let sounds = try XCTUnwrap(SurfaceStepSoundCatalog(rules: [], rustleRules: [
            .init(action: .walk, footwear: .hard, samples: rustle)
        ], defaultImpact: impact, wetThreshold: 0.5))
        var runtime = try AudioCueRuntime(generation: 1, catalog: resident, maximumVoices: 1, maximumPending: 1)
        var actor = SurfaceStep(seed: 1)
        let cue = try XCTUnwrap(actor.contact(id: 1, grounded: true, at: .zero, heading: 0,
            material: .stone, wetness: 0, force: 1, footwear: .hard, action: .walk))
        var cursor = SurfaceStepSoundCursor()
        XCTAssertThrowsError(try runtime.enqueueSurfaceStep(cue, cursor: &cursor, soundCatalog: sounds,
            firstSequence: 1, generation: 1, height: .nan, listener: .zero, listenerRight: [1, 0, 0],
            impactPriority: 3, rustlePriority: 1))
        XCTAssertNil(cursor.lastContactID)
        let receipt = try XCTUnwrap(runtime.enqueueSurfaceStep(cue, cursor: &cursor, soundCatalog: sounds,
            firstSequence: 1, generation: 1, height: 0, listener: .zero, listenerRight: [1, 0, 0],
            impactPriority: 3, rustlePriority: 1))
        XCTAssertEqual(receipt.selection.impact?.sampleID, 1)
        XCTAssertEqual(receipt.impactAdmission, .queued)
        XCTAssertEqual(receipt.rustleAdmission, .refused)
        XCTAssertEqual(receipt.lastSequence, 2)
        XCTAssertEqual(cursor.lastContactID, 1)
        XCTAssertNil(try runtime.enqueueSurfaceStep(cue, cursor: &cursor, soundCatalog: sounds,
            firstSequence: 3, generation: 1, height: 0, listener: .zero, listenerRight: [1, 0, 0],
            impactPriority: 3))
        XCTAssertEqual(try runtime.drain(maximumEvents: 1).map(\.sequence), [1])
    }

    func testClipCatalogBoundsAndInvalidConfiguration() throws {
        let clip = try AudioCueMixer.Clip(monoSamples: [0], sampleRate: 48_000)
        XCTAssertNil(AudioCueRuntime.Catalog(clips: [0: clip], maximumLogicalBytes: 4))
        XCTAssertNil(AudioCueRuntime.Catalog(clips: [1: clip, 2: clip], maximumLogicalBytes: 7))
        XCTAssertNil(AudioCueRuntime.Catalog(clips: [:], maximumLogicalBytes: 4))
        XCTAssertNil(AudioCueRuntime.Catalog(clips: Dictionary(uniqueKeysWithValues:
            (1...65).map { (UInt64($0), clip) }), maximumLogicalBytes: 260))
        XCTAssertThrowsError(try AudioCueRuntime(generation: 0, catalog: catalog(), maximumVoices: 1, maximumPending: 1))
        XCTAssertThrowsError(try AudioCueRuntime(generation: 1, catalog: catalog(), maximumVoices: 17, maximumPending: 1))
        XCTAssertThrowsError(try AudioCueRuntime(generation: 1, catalog: catalog(), maximumVoices: 1, maximumPending: 65))
    }
}
