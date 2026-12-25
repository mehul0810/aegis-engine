import AegisCore
import XCTest

final class VehicleAudioTests: XCTestCase {
    private func configuration() throws -> VehicleAudio.Configuration {
        try XCTUnwrap(VehicleAudio.Configuration(referenceEngineRPM: 3_000,
            referenceRoadSpeed: 20, referenceSlipSpeed: 4, referenceTotalLoad: 8_000,
            engineGain: 0.6, rollingGain: 0.8, slipGain: 0.6, closedCabinTransmission: 0.25,
            closedCabinCutoffHz: 1_200, transitionTimeConstantSeconds: 0.5))
    }

    private func controller() throws -> VehicleAudio {
        let catalog = try XCTUnwrap(VehicleAudio.Catalog(loadedEngine: 1, coastingEngine: 2,
            surfaces: [.init(id: 20, dryRolling: 7, wetRolling: 8, drySlip: 9, wetSlip: 10),
                       .init(id: 10, dryRolling: 3, wetRolling: 4, drySlip: 5, wetSlip: 6)],
            fallbackSurface: 10))
        return VehicleAudio(configuration: try configuration(), catalog: catalog)
    }

    private func contact(_ index: Int, surface: UInt64? = 10,
                         load: Double = 2_000, slipX: Double = 0, slipY: Double = 0,
                         wetness: Double = 0) throws -> VehicleAudio.Contact {
        try XCTUnwrap(VehicleAudio.Contact(wheelIndex: index, surfaceID: surface, normalLoad: load,
            longitudinalSlip: slipX, lateralSlip: slipY, wetness: wetness))
    }

    private func telemetry(load: Double = 0.75, rpm: Double = 3_000, speed: Double = 10,
                           running: Bool = true, contacts: [VehicleAudio.Contact]) throws -> VehicleAudio.Telemetry {
        try XCTUnwrap(VehicleAudio.Telemetry(running: running, engineRPM: rpm, driveLoad: load,
            groundSpeed: speed, contacts: contacts))
    }

    private func layer(_ id: UInt64, _ plan: VehicleAudio.Plan) throws -> VehicleAudio.LayerControl {
        try XCTUnwrap(plan.layers.first(where: { $0.sourceID == id }))
    }

    func testEqualSpeedAccelerationCoastingAndShiftChangeEngineNotRoad() throws {
        var car = try controller()
        let wheels = try (0..<4).map { try contact($0) }
        let driving = try XCTUnwrap(car.advance(telemetry: telemetry(contacts: wheels),
            cabinFraction: 0, openingFraction: 0, elapsedSeconds: 0))
        XCTAssertEqual(try layer(1, driving).gain, 0.45, accuracy: 1e-12)
        XCTAssertEqual(try layer(2, driving).gain, 0.15, accuracy: 1e-12)
        XCTAssertEqual(try layer(3, driving).gain, 0.4, accuracy: 1e-12)

        let coasting = try XCTUnwrap(car.advance(telemetry: telemetry(load: 0, contacts: wheels),
            cabinFraction: 0, openingFraction: 0, elapsedSeconds: 0, cut: true))
        XCTAssertEqual(try layer(1, coasting).gain, 0)
        XCTAssertEqual(try layer(2, coasting).gain, 0.6)
        XCTAssertEqual(try layer(3, coasting), try layer(3, driving))

        let shifted = try XCTUnwrap(car.advance(telemetry: telemetry(rpm: 2_000, contacts: wheels),
            cabinFraction: 0, openingFraction: 0, elapsedSeconds: 0.1))
        XCTAssertLessThan(try layer(1, shifted).pitch, 1)
        XCTAssertGreaterThan(try layer(1, shifted).pitch, 2.0 / 3)
        XCTAssertEqual(try layer(3, shifted).pitch, try layer(3, driving).pitch)

        let idle = try XCTUnwrap(car.advance(telemetry: telemetry(load: 0, rpm: 800, speed: 0, contacts: wheels),
            cabinFraction: 0, openingFraction: 0, elapsedSeconds: 0, cut: true))
        XCTAssertEqual(try layer(2, idle).gain, 0.6)
        XCTAssertEqual(try layer(3, idle).gain, 0)
        let stopped = try XCTUnwrap(car.advance(telemetry: telemetry(rpm: 0, speed: 0, running: false, contacts: []),
            cabinFraction: 0, openingFraction: 0, elapsedSeconds: 0, cut: true))
        XCTAssertTrue(stopped.layers.allSatisfy { $0.gain == 0 })
        XCTAssertEqual(idle.layers.map(\.sourceID), stopped.layers.map(\.sourceID))
    }

    func testLoadWeightedSurfaceWetnessAndSlipAndBudget() throws {
        var car = try controller()
        let wheels = try [contact(0, surface: 999), contact(1, surface: nil),
            contact(2, surface: 20, slipX: -4, wetness: 1), contact(3, surface: 20, slipY: 4, wetness: 1)]
        let sample = try telemetry(contacts: wheels)
        let plan = try XCTUnwrap(car.advance(telemetry: sample, cabinFraction: 0,
            openingFraction: 0, elapsedSeconds: 0))
        XCTAssertEqual(try layer(3, plan).gain, 0.2, accuracy: 1e-12)
        XCTAssertEqual(try layer(8, plan).gain, 0.2, accuracy: 1e-12)
        XCTAssertEqual(try layer(10, plan).gain, 0.3, accuracy: 1e-12)
        XCTAssertEqual(try layer(9, plan).gain, 0)
        let budget = try XCTUnwrap(car.advance(telemetry: sample, cabinFraction: 0, openingFraction: 0,
            elapsedSeconds: 0, maxActiveLayers: 3))
        // The equal 0.2 rolling weights tie; the smaller stable source ID wins.
        XCTAssertEqual(budget.layers.filter { $0.gain > 0 }.map(\.sourceID), [1, 3, 10])
        let dropped = try XCTUnwrap(car.advance(telemetry: sample, cabinFraction: 0, openingFraction: 0,
            elapsedSeconds: 0, maxActiveLayers: 0))
        XCTAssertTrue(dropped.layers.allSatisfy { $0.gain == 0 })
        XCTAssertEqual(dropped.layers.map(\.sourceID), plan.layers.map(\.sourceID))
        XCTAssertEqual(car.advance(telemetry: sample, cabinFraction: 0, openingFraction: 0, elapsedSeconds: 0), plan)

        let airborne = try XCTUnwrap(car.advance(telemetry: telemetry(contacts: []),
            cabinFraction: 0, openingFraction: 0, elapsedSeconds: 60))
        XCTAssertTrue(airborne.layers.filter { $0.surfaceID != nil }.allSatisfy { $0.gain == 0 })
    }

    func testCabinAndWindowTransitionsAndIntrinsicPitchThroughSpatialPath() throws {
        let sample = try telemetry(rpm: 4_500, contacts: [contact(0)])
        var car = try controller()
        let outside = try XCTUnwrap(car.advance(telemetry: sample, cabinFraction: 0,
            openingFraction: 0, elapsedSeconds: 0))
        let cabin = try XCTUnwrap(car.advance(telemetry: sample, cabinFraction: 1,
            openingFraction: 0, elapsedSeconds: 0, cut: true))
        XCTAssertEqual(try layer(1, cabin).gain, try layer(1, outside).gain * 0.25, accuracy: 1e-12)
        XCTAssertEqual(try layer(1, cabin).cabinCutoffHz, 1_200)
        let openWindow = try XCTUnwrap(car.advance(telemetry: sample, cabinFraction: 1,
            openingFraction: 1, elapsedSeconds: 0, cut: true))
        XCTAssertEqual(openWindow, outside)
        let engine = try layer(1, outside)
        let stationary = try XCTUnwrap(engine.spatial(offset: [0, 0, 10], listenerRight: [1, 0, 0]))
        XCTAssertEqual(stationary.playbackRate, Float(engine.pitch), accuracy: 1e-6)
        let passing = try XCTUnwrap(engine.spatial(offset: [0, 0, 10], listenerRight: [1, 0, 0],
            sourceVelocity: [0, 0, -20]))
        XCTAssertGreaterThan(passing.playbackRate, stationary.playbackRate)
    }

    func testContinuousTimeAndInputRejectionPreserveLastGoodControlPlan() throws {
        let sample = try telemetry(contacts: [contact(0)])
        var once = try controller()
        let baseline = try XCTUnwrap(once.advance(telemetry: sample, cabinFraction: 0,
            openingFraction: 0, elapsedSeconds: 0))
        XCTAssertNil(once.advance(telemetry: sample, cabinFraction: .nan, openingFraction: 0, elapsedSeconds: 1))
        XCTAssertNil(once.advance(telemetry: sample, cabinFraction: 0, openingFraction: 0, elapsedSeconds: .infinity))
        XCTAssertNil(once.advance(telemetry: sample, cabinFraction: 0, openingFraction: 0,
            elapsedSeconds: 1, maxActiveLayers: -1))
        XCTAssertEqual(once.advance(telemetry: sample, cabinFraction: 0, openingFraction: 0, elapsedSeconds: 0), baseline)

        var split = once
        let whole = try XCTUnwrap(once.advance(telemetry: sample, cabinFraction: 1,
            openingFraction: 0, elapsedSeconds: 0.5))
        _ = split.advance(telemetry: sample, cabinFraction: 1, openingFraction: 0, elapsedSeconds: 0.25)
        let partitioned = try XCTUnwrap(split.advance(telemetry: sample, cabinFraction: 1,
            openingFraction: 0, elapsedSeconds: 0.25))
        for (a, b) in zip(whole.layers, partitioned.layers) {
            XCTAssertEqual(a.sourceID, b.sourceID)
            XCTAssertEqual(a.gain, b.gain, accuracy: 1e-12)
            XCTAssertEqual(a.pitch, b.pitch, accuracy: 1e-12)
            XCTAssertEqual(a.cabinCutoffHz, b.cabinCutoffHz, accuracy: 1e-9)
        }
        XCTAssertNil(VehicleAudio.Contact(wheelIndex: 4, surfaceID: nil, normalLoad: 1,
            longitudinalSlip: 0, lateralSlip: 0, wetness: 0))
        XCTAssertNil(VehicleAudio.Contact(wheelIndex: 0, surfaceID: nil, normalLoad: .nan,
            longitudinalSlip: 0, lateralSlip: 0, wetness: 0))
        let wheel = try contact(0)
        XCTAssertNil(VehicleAudio.Telemetry(running: true, engineRPM: 0, driveLoad: 0,
            groundSpeed: 0, contacts: [wheel, wheel]))
        XCTAssertNil(VehicleAudio.Catalog(loadedEngine: 1, coastingEngine: 1,
            surfaces: [.init(id: 10, dryRolling: nil, wetRolling: nil, drySlip: nil, wetSlip: nil)], fallbackSurface: 10))
        XCTAssertNil(VehicleAudio.Catalog(loadedEngine: nil, coastingEngine: nil,
            surfaces: [.init(id: 10, dryRolling: nil, wetRolling: nil, drySlip: nil, wetSlip: nil)], fallbackSurface: 20))
        let silentCatalog = try XCTUnwrap(VehicleAudio.Catalog(loadedEngine: nil, coastingEngine: nil,
            surfaces: [.init(id: 10, dryRolling: nil, wetRolling: nil, drySlip: nil, wetSlip: nil)], fallbackSurface: 10))
        var silent = VehicleAudio(configuration: try configuration(), catalog: silentCatalog)
        XCTAssertEqual(silent.advance(telemetry: sample, cabinFraction: 0, openingFraction: 0,
            elapsedSeconds: 1)?.layers, [])
    }
}
