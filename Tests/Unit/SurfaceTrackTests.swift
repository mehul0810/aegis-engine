import AegisCore
import XCTest

final class SurfaceTrackTests: XCTestCase {
    private let origin = WorldPosition(meters: [1e12, 7, -1e12])!
    private let weather = EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                             rainPermille: 0, wetnessPermille: 800)!

    @discardableResult
    private func strike(_ track: inout SurfaceTrack, _ id: UInt64, sector: UInt64 = 1,
                        exposure: Float = 0, grounded: Bool = true, material: SurfaceStep.Material = .timber,
                        voice: Bool = true) -> SurfaceStep.Cue? {
        track.contact(id: id, grounded: grounded, at: origin.offset(by: [Double(id), 0.25, -2])!,
                      sector: sector, origin: origin, maximumAxisOffsetMeters: 32,
                      heading: 0.25, material: material, weather: weather, exposure: exposure,
                      force: 1, footwear: .hard, action: .walk, optionalVoice: voice)
    }

    func testReceiverRainAndShelterPersistIndependentlyOfTheCamera() throws {
        let rates = try XCTUnwrap(SceneAtmosphereExposure.Configuration(
            exposureTimeConstantSeconds: 1, wettingRatePerSecond: 2, dryingRatePerSecond: 0.5))
        let storm = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0,
            windZCentimetersPerSecond: 0, rainPermille: 1000, wetnessPermille: 0))
        var outside = try XCTUnwrap(SurfaceMoisture(configuration: rates, initialWetness: 0))
        var split = outside
        XCTAssertTrue(outside.advance(weather: storm, exposure: 1, seconds: 1))
        for _ in 0..<4 { XCTAssertTrue(split.advance(weather: storm, exposure: 1, seconds: 0.25)) }
        XCTAssertEqual(outside.wetness, 0.8 * (1 - exp(-2.5)), accuracy: 1e-12)
        XCTAssertEqual(outside.wetness, split.wetness, accuracy: 1e-12)
        let previous = outside.wetness
        XCTAssertFalse(outside.advance(weather: storm, exposure: .nan, seconds: 1))
        XCTAssertFalse(outside.advance(weather: storm, exposure: 1, seconds: 61))
        XCTAssertEqual(outside.wetness, previous)
        XCTAssertTrue(outside.advance(weather: storm, exposure: 0, seconds: 2))
        XCTAssertEqual(outside.wetness, previous * exp(-1), accuracy: 1e-12)
        var track = SurfaceTrack(seed: 1)
        let cue = track.contact(id: 1, grounded: true, at: origin, sector: 1, origin: origin,
            maximumAxisOffsetMeters: 8, heading: 0, material: .stone, localWetness: Float(outside.wetness),
            force: 1, footwear: .soft, action: .walk)
        XCTAssertEqual(cue?.wetness, Float(outside.wetness))
    }

    func testWetRouteAlignmentReplayAndDryControl() throws {
        func replay(voice: Bool) throws -> [SurfaceTrack.Mark] {
            var track = SurfaceTrack(seed: 12)
            XCTAssertEqual(strike(&track, 1)?.wetness, 0)
            let water = try XCTUnwrap(strike(&track, 2, material: .shallowWater))
            XCTAssertEqual(water.wetness, 1)
            XCTAssertEqual(water.center, [2, -2])
            XCTAssertNil(strike(&track, 3, grounded: false))
            XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 8), [])
            let step = try XCTUnwrap(strike(&track, 3, sector: 2, voice: voice))
            let next = try XCTUnwrap(strike(&track, 4, sector: 2, voice: voice))
            let marks = try XCTUnwrap(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 8))
            XCTAssertEqual(marks.map(\.contactID), [step.id, next.id])
            XCTAssertEqual(marks.map(\.strength), [1, 0.75])
            XCTAssertEqual(marks.map(\.sector), [2, 2])
            XCTAssertEqual(marks.first?.localPosition, [step.center.x, 0.25, step.center.y])
            XCTAssertEqual(marks.first?.heading, 0.25)
            let shifted = try XCTUnwrap(origin.offset(by: [3, 0, -2]))
            let rebased = try XCTUnwrap(track.marks(relativeTo: shifted, maximumAxisOffsetMeters: 2))
            XCTAssertEqual(rebased.map(\.localPosition), [[0, 0.25, 0], [1, 0.25, 0]])
            XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 1), [])
            XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 8), marks)
            XCTAssertTrue(track.advance(seconds: 8))
            XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 8)?.map(\.strength), [0.5, 0.375])
            XCTAssertTrue(track.advance(seconds: 80))
            XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 8), [])
            return marks
        }
        XCTAssertEqual(try replay(voice: true), try replay(voice: false))
        var dry = SurfaceTrack(seed: 12)
        for id in 1...4 { strike(&dry, UInt64(id)) }
        XCTAssertEqual(dry.marks(relativeTo: origin, maximumAxisOffsetMeters: 8), [])
    }

    func testRejectedInputDoesNotConsumeMoistureOrCueSequence() throws {
        var track = SurfaceTrack(seed: 1)
        XCTAssertEqual(strike(&track, 1, exposure: 0.5)?.wetness, 0.4)
        var control = track
        XCTAssertNil(strike(&track, 2, exposure: .nan))
        XCTAssertNil(strike(&track, 1))
        XCTAssertNil(strike(&track, 33))
        XCTAssertFalse(track.advance(seconds: -.infinity))
        XCTAssertNil(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 0))
        XCTAssertEqual(strike(&track, 2), strike(&control, 2))
        XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 8)?.first?.strength, 0.4)
    }

    func testUnloadingNewerMarksFreesCapacityForRemainingSector() {
        var track = SurfaceTrack(seed: 1)
        strike(&track, 1, material: .shallowWater)
        strike(&track, 2)
        for id in UInt64(3)...9 { strike(&track, id, sector: 2) }
        track.unload(sector: 2)
        strike(&track, 10)
        XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 32)?.map(\.contactID), [2, 10])
    }

    func testEvictionUnloadAndRestartLeaveNoStaleAnchors() throws {
        var track = SurfaceTrack(seed: 1)
        strike(&track, 1, material: .shallowWater)
        for id in UInt64(2)...11 { strike(&track, id, sector: id % 2) }
        let marks = try XCTUnwrap(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 32))
        XCTAssertEqual(marks.count, SurfaceTransfer.capacity)
        XCTAssertEqual(marks.map(\.contactID), Array(UInt64(4)...11))
        track.unload(sector: 0)
        XCTAssertNil(strike(&track, 11))
        strike(&track, 12, sector: 0)
        XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 32)?.map(\.contactID),
                       [5, 7, 9, 11, 12])
        track = SurfaceTrack(seed: 1)
        XCTAssertEqual(strike(&track, 1)?.wetness, 0)
        XCTAssertEqual(track.marks(relativeTo: origin, maximumAxisOffsetMeters: 32), [])
    }
}
