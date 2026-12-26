import AegisCore
import Foundation
import XCTest

final class CinematicPlaybackSessionTests: XCTestCase {
    private typealias Session = CinematicPlaybackSession
    private enum Refusal: Error { case unavailable }

    private let shots: [CinematicTimeline.Shot] = [
        .init(frames: 10, camera: 1, animation: 7, dialogue: 3),
        .init(frames: 10, camera: 2, animation: 7),
        .init(frames: 10, camera: 2)
    ]
    private let catalog: Set<Session.Resource> = [.camera(1), .camera(2), .animation(7), .dialogue(3)]

    private func session() throws -> Session {
        let timeline = try XCTUnwrap(CinematicTimeline(sampleRate: 8000, shots: shots,
            markers: [.init(frame: 8, id: 1), .init(frame: 10, id: 2), .init(frame: 30, id: 3)]))
        return try Session(timeline: timeline, catalog: catalog)
    }

    func testInitialAdmissionCutAndRefusalRetry() throws {
        var playback = try session()
        XCTAssertNil(playback.state.sample)
        XCTAssertTrue(playback.state.interrupted)
        let initial = playback.state
        XCTAssertThrowsError(try playback.apply(.interrupt(false)) { _ in throw Refusal.unavailable })
        XCTAssertEqual(playback.state, initial)
        let started = try playback.apply(.interrupt(false)) { change in
            XCTAssertEqual(change.acquire, [.camera(1), .animation(7), .dialogue(3)])
            XCTAssertTrue(change.release.isEmpty)
        }
        XCTAssertEqual(started.after.sample?.localFrame, 0)

        let before = playback.state
        var refused: Session.Transition?
        XCTAssertThrowsError(try playback.apply(.advance(to: 10)) { change in
            refused = change
            XCTAssertEqual(change.acquire, [.camera(2)])
            XCTAssertEqual(change.release, [.camera(1), .dialogue(3)])
            XCTAssertEqual(change.markers.map(\.id), [1, 2])
            throw Refusal.unavailable
        })
        XCTAssertEqual(playback.state, before)
        let retry = try playback.apply(.advance(to: 10)) { _ in }
        XCTAssertEqual(retry, try XCTUnwrap(refused))
        XCTAssertEqual(playback.state.sample?.index, 1)
        XCTAssertEqual(playback.state.sample?.localFrame, 0)
        XCTAssertTrue(try playback.apply(.advance(to: 10)) { _ in }.markers.isEmpty)
        let next = try playback.apply(.advance(to: 21)) { _ in }
        XCTAssertEqual(next.release, [.animation(7)])
        XCTAssertTrue(next.acquire.isEmpty)
        XCTAssertEqual(next.after.sample?.localFrame, 1)
        let end = try playback.apply(.advance(to: 30)) { _ in }
        XCTAssertEqual(end.release, [.camera(2)])
        XCTAssertEqual(end.markers.map(\.id), [3])
        XCTAssertNil(end.after.sample)
    }

    func testPauseInterruptionSeekAndRestartPreserveTimelineRules() throws {
        var playback = try session()
        try playback.apply(.interrupt(false)) { _ in }
        try playback.apply(.advance(to: 8)) { _ in }
        let still = playback.state.sample
        try playback.apply(.pause(true)) { change in
            XCTAssertTrue(change.acquire.isEmpty)
            XCTAssertTrue(change.release.isEmpty)
        }
        XCTAssertEqual(playback.state.sample, still)
        XCTAssertThrowsError(try playback.apply(.advance(to: 10)) { _ in XCTFail("rejected update committed") })
        let interrupted = try playback.apply(.interrupt(true)) { _ in }
        XCTAssertEqual(interrupted.release, [.camera(1), .animation(7), .dialogue(3)])
        XCTAssertNil(playback.state.sample)
        XCTAssertThrowsError(try playback.apply(.seek(to: 0)) { _ in XCTFail("interrupted seek committed") })
        let resumed = try playback.apply(.interrupt(false)) { _ in }
        XCTAssertEqual(resumed.acquire, interrupted.release)
        XCTAssertTrue(playback.state.paused)
        let scrubbed = try playback.apply(.seek(to: 10)) { _ in }
        XCTAssertTrue(scrubbed.markers.isEmpty)
        try playback.apply(.seek(to: 0)) { _ in }
        try playback.apply(.pause(false)) { _ in }
        XCTAssertTrue(try playback.apply(.advance(to: 10)) { _ in }.markers.isEmpty)
        let skipped = try playback.apply(.skip) { _ in }
        XCTAssertTrue(skipped.markers.isEmpty)
        XCTAssertNil(skipped.after.sample)
        let restarted = try playback.apply(.restart) { _ in }
        XCTAssertEqual(restarted.acquire, [.camera(1), .animation(7), .dialogue(3)])
        XCTAssertEqual(try playback.apply(.advance(to: 10)) { _ in }.markers.map(\.id), [1, 2])
    }

    func testCatalogAdmissionChecksEveryShotAndTypedResource() throws {
        let timeline = try XCTUnwrap(CinematicTimeline(sampleRate: 8000, shots: shots))
        XCTAssertThrowsError(try Session(timeline: timeline, catalog: [.camera(1), .animation(7), .dialogue(3)])) {
            XCTAssertEqual($0 as? Session.Failure, .missingResource(.camera(2)))
        }
        XCTAssertThrowsError(try Session(timeline: timeline, catalog: [.camera(1), .camera(2), .animation(7), .animation(3)])) {
            XCTAssertEqual($0 as? Session.Failure, .missingResource(.dialogue(3)))
        }
        XCTAssertThrowsError(try Session(timeline: timeline, catalog: catalog.union([.camera(0)])))
        XCTAssertThrowsError(try Session(timeline: timeline,
                                          catalog: Set((1...1025).map { .camera(UInt32($0)) })))
        var editable = timeline
        _ = editable.advance(to: 10)
        let fresh = try Session(timeline: editable, catalog: catalog)
        XCTAssertEqual(fresh.state.frame, 0)
        XCTAssertNil(fresh.state.sample)
    }

    func testRestoreAfterBackwardSeekDoesNotReplayMarkers() throws {
        var source = try session()
        try source.apply(.interrupt(false)) { _ in }
        try source.apply(.advance(to: 10)) { _ in }
        try source.apply(.seek(to: 0)) { _ in }
        let checkpoint = try source.checkpoint(definitionRevision: 42)
        var restored = try session()
        XCTAssertThrowsError(try restored.restoreCheckpoint(checkpoint, definitionRevision: 43))
        var corrupt = checkpoint
        corrupt[25] = 255
        XCTAssertThrowsError(try restored.restoreCheckpoint(corrupt, definitionRevision: 42))
        try restored.restoreCheckpoint(checkpoint, definitionRevision: 42)
        XCTAssertNil(restored.state.sample)
        XCTAssertEqual(restored.state.frame, 0)
        XCTAssertThrowsError(try restored.restoreCheckpoint(checkpoint, definitionRevision: 42))
        let resumed = try restored.apply(.interrupt(false)) { _ in }
        XCTAssertEqual(resumed.acquire, [.camera(1), .animation(7), .dialogue(3)])
        XCTAssertTrue(try restored.apply(.advance(to: 10)) { _ in }.markers.isEmpty)
        XCTAssertEqual(try restored.apply(.advance(to: 30)) { _ in }.markers.map(\.id), [3])
    }
}
