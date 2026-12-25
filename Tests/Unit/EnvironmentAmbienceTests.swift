import AegisCore
import XCTest

final class EnvironmentAmbienceTests: XCTestCase {
    private typealias Ambience = EnvironmentAmbience

    private func state(rain: Int = 1000, hour: Int = 12) throws -> EnvironmentState {
        let weather = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0,
            windZCentimetersPerSecond: 0, rainPermille: rain, wetnessPermille: 0))
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: hour * 3_600_000,
            durationMilliseconds: 1, from: weather, to: weather))
        return transition.sample(elapsedMilliseconds: 0)
    }

    private func configuration() throws -> Ambience.Configuration {
        try XCTUnwrap(Ambience.Configuration(transitionTimeConstantSeconds: 0.5,
            canopyExteriorTransmission: 0.8, roomExteriorTransmission: 0.2,
            interiorRainTransmission: 0.25, exteriorGain: 0.5, roomGain: 0.4,
            rainGain: 0.8, crowdGain: 0.6))
    }

    private func controller(seed: UInt64 = 42) throws -> Ambience {
        let variants = Dictionary(uniqueKeysWithValues: Ambience.Layer.allCases.map { layer in
            (layer, (1...3).map { UInt64(layer.rawValue * 10 + $0) })
        })
        let catalog = try XCTUnwrap(Ambience.Catalog(variants: variants))
        return Ambience(configuration: try configuration(), catalog: catalog, seed: seed)
    }

    private func gain(_ layer: Ambience.Layer, in plan: Ambience.Plan) throws -> Double {
        try XCTUnwrap(plan.layers.first(where: { $0.layer == layer })).gain
    }

    func testStreetCanopyRoomAndIndependentDayRainDensityControls() throws {
        var controller = try controller()
        let storm = try state()
        let open = try XCTUnwrap(controller.advance(state: storm, openExposure: 1, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0.25, elapsedSeconds: 0))
        XCTAssertEqual(open.layers.count, Ambience.Layer.allCases.count)
        XCTAssertEqual(try gain(.daytimeExterior, in: open), 0.5, accuracy: 1e-12)
        XCTAssertEqual(try gain(.nighttimeExterior, in: open), 0, accuracy: 1e-12)
        XCTAssertEqual(try gain(.openRain, in: open), 0.8, accuracy: 1e-12)
        XCTAssertEqual(try gain(.distantCrowd, in: open), 0.45, accuracy: 1e-12)
        XCTAssertEqual(open.nearbyCrowdGain, 0.15, accuracy: 1e-12)

        let canopy = try XCTUnwrap(controller.advance(state: storm, openExposure: 0, canopyExposure: 1,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0, cut: true))
        XCTAssertEqual(try gain(.openRain, in: canopy), 0, accuracy: 1e-12)
        XCTAssertEqual(try gain(.canopyRain, in: canopy), 0.8, accuracy: 1e-12)
        XCTAssertEqual(try gain(.daytimeExterior, in: canopy), 0.4, accuracy: 1e-12)
        XCTAssertEqual(try gain(.distantCrowd, in: canopy), 0.48, accuracy: 1e-12)

        let room = try XCTUnwrap(controller.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 1, elapsedSeconds: 0, cut: true))
        XCTAssertEqual(try gain(.roomTone, in: room), 0.4, accuracy: 1e-12)
        XCTAssertEqual(try gain(.daytimeExterior, in: room), 0.1, accuracy: 1e-12)
        XCTAssertEqual(try gain(.interiorRain, in: room), 0.2, accuracy: 1e-12)
        XCTAssertEqual(try gain(.distantCrowd, in: room), 0, accuracy: 1e-12)
        XCTAssertEqual(room.nearbyCrowdGain, 0.12, accuracy: 1e-12)
        XCTAssertEqual(open.layers.map(\.sourceID), room.layers.map(\.sourceID))

        let quietNight = try XCTUnwrap(controller.advance(state: state(rain: 0, hour: 0),
            openExposure: 1, canopyExposure: 0, crowdDensity: 0, nearbyCrowdShare: 0,
            elapsedSeconds: 0, cut: true))
        XCTAssertEqual(try gain(.nighttimeExterior, in: quietNight), 0.5, accuracy: 1e-12)
        for layer in [Ambience.Layer.daytimeExterior, .roomTone, .openRain, .canopyRain,
                      .interiorRain, .distantCrowd] {
            XCTAssertEqual(try gain(layer, in: quietNight), 0, accuracy: 1e-12)
        }
    }

    func testDoorwayReversalPartitionInvarianceAndCrowdOwnership() throws {
        let storm = try state()
        var once = try controller()
        var split = once
        let initial = try XCTUnwrap(once.advance(state: storm, openExposure: 1, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0))
        _ = split.advance(state: storm, openExposure: 1, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0)
        let halfway = try XCTUnwrap(once.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0.5, elapsedSeconds: 0.5))
        _ = split.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0.25)
        let subdivided = try XCTUnwrap(split.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0.5, elapsedSeconds: 0.25))
        for layer in Ambience.Layer.allCases {
            XCTAssertEqual(try gain(layer, in: halfway), try gain(layer, in: subdivided), accuracy: 1e-12)
        }
        XCTAssertEqual(halfway.nearbyCrowdGain, subdivided.nearbyCrowdGain, accuracy: 1e-12)
        XCTAssertGreaterThan(try gain(.openRain, in: halfway), 0)
        XCTAssertLessThan(try gain(.openRain, in: halfway), try gain(.openRain, in: initial))

        // When the caller has faded an individual out, transfer exactly its
        // reserved amplitude back to the background without advancing the blend.
        let transferred = try XCTUnwrap(once.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0))
        XCTAssertEqual(try gain(.distantCrowd, in: halfway) + halfway.nearbyCrowdGain,
                       try gain(.distantCrowd, in: transferred), accuracy: 1e-12)
        let reversed = try XCTUnwrap(once.advance(state: storm, openExposure: 1, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0.125))
        XCTAssertGreaterThan(try gain(.openRain, in: reversed), try gain(.openRain, in: halfway))
        XCTAssertLessThan(try gain(.openRain, in: reversed), try gain(.openRain, in: initial))
        XCTAssertEqual(initial.layers.map(\.sourceID), reversed.layers.map(\.sourceID))
    }

    func testInvalidInputsDoNotModifyHistoryAndMissingRolesStaySilent() throws {
        let storm = try state()
        var controller = try controller()
        let initial = try XCTUnwrap(controller.advance(state: storm, openExposure: 1, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0.25, elapsedSeconds: 0))
        XCTAssertNil(controller.advance(state: storm, openExposure: 0.9, canopyExposure: 0.2,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 1))
        XCTAssertNil(controller.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: .nan, nearbyCrowdShare: 0, elapsedSeconds: 1))
        XCTAssertNil(controller.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 0, nearbyCrowdShare: -.infinity, elapsedSeconds: 1))
        XCTAssertNil(controller.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 0, nearbyCrowdShare: 0, elapsedSeconds: 61))
        XCTAssertEqual(controller.advance(state: storm, openExposure: 0, canopyExposure: 0,
            crowdDensity: 0, nearbyCrowdShare: 0.25, elapsedSeconds: 0), initial)

        XCTAssertNil(Ambience.Catalog(variants: [.openRain: (1...9).map { UInt64($0) }]))
        XCTAssertNil(Ambience.Catalog(variants: [.openRain: [1], .canopyRain: [1]]))
        XCTAssertNil(Ambience.Catalog(variants: [.openRain: [0]]))
        let bounded = try XCTUnwrap(Ambience.Catalog(variants: [.openRain: (1...8).map { UInt64($0) }]))
        var limited = Ambience(configuration: try configuration(), catalog: bounded, seed: 0)
        let limitedPlan = try XCTUnwrap(limited.advance(state: storm, openExposure: 1, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0))
        XCTAssertEqual(limitedPlan.layers.map(\.layer), [.openRain])
        XCTAssertEqual(try gain(.openRain, in: limitedPlan), 0.8, accuracy: 1e-12)
        XCTAssertNil(Ambience.Configuration(transitionTimeConstantSeconds: .infinity,
            canopyExteriorTransmission: 0.8, roomExteriorTransmission: 0.2,
            interiorRainTransmission: 0.25, exteriorGain: 0.5, roomGain: 0.4,
            rainGain: 0.8, crowdGain: 0.6))
        let empty = try XCTUnwrap(Ambience.Catalog(variants: [:]))
        var silent = Ambience(configuration: try configuration(), catalog: empty, seed: 0)
        let plan = try XCTUnwrap(silent.advance(state: storm, openExposure: 1, canopyExposure: 0,
            crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 0))
        XCTAssertTrue(plan.layers.isEmpty)
        XCTAssertEqual(plan.nearbyCrowdGain, 0)
    }

    func testStableSeededVariationAndIndependentControllers() throws {
        let storm = try state()
        func selected(seed: UInt64) throws -> [UInt64] {
            var mixer = try controller(seed: seed)
            let plan = try XCTUnwrap(mixer.advance(state: storm, openExposure: 1, canopyExposure: 0,
                crowdDensity: 1, nearbyCrowdShare: 0, elapsedSeconds: 1))
            return plan.layers.map(\.sourceID)
        }
        XCTAssertEqual(try selected(seed: 42), try selected(seed: 42))
        XCTAssertEqual(try selected(seed: .max), try selected(seed: .max))
        let distinct = try Set((0..<16).map { try selected(seed: UInt64($0)) })
        XCTAssertGreaterThan(distinct.count, 1)
    }
}
