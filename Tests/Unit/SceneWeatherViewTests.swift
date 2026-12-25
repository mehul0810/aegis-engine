import AegisCore
import Foundation
import XCTest

final class SceneWeatherViewTests: XCTestCase {
    private func point(_ x: Double, _ y: Double, _ z: Double) throws -> WorldPosition {
        try XCTUnwrap(WorldPosition(meters: [x, y, z]))
    }

    private func state(rain: Int = 1000, wetness: Int = 900, hour: Int = 12) throws -> EnvironmentState {
        let weather = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 10_000,
            windZCentimetersPerSecond: -10_000, rainPermille: rain, wetnessPermille: wetness))
        let clock = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: hour * 3_600_000,
            durationMilliseconds: 1, from: weather, to: weather))
        return clock.sample(elapsedMilliseconds: 0)
    }

    private func profile() throws -> SceneAtmosphereProfile {
        let clear = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.5, 0.6, 0.7],
            nightHazeColor: [0.1, 0.2, 0.3], extinctionPerMeter: 0.01))
        let storm = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.3, 0.4, 0.5],
            nightHazeColor: [0.05, 0.1, 0.15], extinctionPerMeter: 0.1))
        return SceneAtmosphereProfile(clear: clear, storm: storm)
    }

    private func config() throws -> SceneAtmosphereExposure.Configuration {
        try XCTUnwrap(SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 1,
            wettingRatePerSecond: 1, dryingRatePerSecond: 0.1))
    }

    private func curtain() throws -> SceneWeatherView.Curtain {
        try XCTUnwrap(SceneWeatherView.Curtain(minimum: point(0, 0, 0), maximum: point(4, 4, 2),
            fallSpeedMetersPerSecond: 8, windResponse: 1, maximumStreaks: 256, visibilityMask: 1))
    }

    func testHeightIntegralAndEquivalentViewCoefficient() throws {
        let fog = try XCTUnwrap(SceneHeightFog(referenceHeightMeters: 0, scaleHeightMeters: 10))
        func path(_ a: Double, _ b: Double, _ length: Double) throws -> SceneHeightFog.Path {
            try XCTUnwrap(SceneHeightFog.Path(startHeight: a, endHeight: b, lengthMeters: length))
        }
        let across = try path(-10, 10, 20)
        let expected = 0.5 + 0.5 * (1 - exp(-1.0))
        XCTAssertEqual(try XCTUnwrap(fog.meanDensity(along: across)), expected, accuracy: 1e-12)
        XCTAssertEqual(fog.meanDensity(along: across), fog.meanDensity(along: try path(10, -10, 20)))
        XCTAssertEqual(try XCTUnwrap(fog.meanDensity(along: path(10, 10, 100))), exp(-1), accuracy: 1e-12)
        XCTAssertEqual(fog.meanDensity(along: try path(-5, -10, 5)), 1)
        XCTAssertEqual(fog.transmittance(baseExtinction: 0.1, along: try path(0, 0, 0)), 1)
        let base = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [0.3, 0.4, 0.5], extinctionPerMeter: 0.1,
            wetness: 0.7, reflectsWetSurfaces: true, usesHazeBackground: true, usesWetnessMask: true,
            skylight: SceneAtmosphere.Skylight(zenith: [1, 2, 3], ground: [1, 1, 1])))
        let fallback = try XCTUnwrap(fog.fallback(atmosphere: base, along: across))
        XCTAssertEqual(Double(try XCTUnwrap(fallback.transmittance(distanceMeters: 20))),
            try XCTUnwrap(fog.transmittance(baseExtinction: Double(base.extinctionPerMeter), along: across)),
            accuracy: 1e-7)
        XCTAssertEqual(fallback.wetness, base.wetness)
        XCTAssertEqual(fallback.skylight, base.skylight)
        XCTAssertTrue(fallback.reflectsWetSurfaces && fallback.usesHazeBackground && fallback.usesWetnessMask)
        XCTAssertNil(SceneHeightFog(referenceHeightMeters: 0, scaleHeightMeters: 0))
        XCTAssertNil(SceneHeightFog.Path(startHeight: 0, endHeight: 10, lengthMeters: 5))
    }

    func testOutdoorShelterIndoorCutAndPressureDoNotChangeFixedReceiver() throws {
        let configuration = try config()
        let weather = try state()
        let authored = try profile()
        let rain = try curtain()
        var view = SceneWeatherView(configuration: configuration)
        let receiver = try XCTUnwrap(SurfaceMoisture(configuration: configuration, initialWetness: 0.75))
        let outside = try XCTUnwrap(view.advance(profile: authored, state: weather, outdoorExposure: 1,
            enclosed: false, elapsedSeconds: 0, elapsedMilliseconds: 250, grantedStreaks: 64,
            curtain: rain, surface: receiver))
        let volume = try XCTUnwrap(outside.rain)
        XCTAssertEqual(volume.phase, 0.5)
        XCTAssertEqual(volume.streaks, 64)
        XCTAssertEqual(volume.intensity, 1)
        XCTAssertEqual(volume.driftMeters, [2, -1])
        XCTAssertEqual(volume.visibilityMask, 1)
        XCTAssertEqual(outside.atmosphere.wetness, 0.75)

        let shelter = try XCTUnwrap(view.advance(profile: authored, state: weather, outdoorExposure: 0.25,
            enclosed: false, elapsedSeconds: 1, elapsedMilliseconds: 1250, grantedStreaks: 32,
            curtain: rain, surface: receiver))
        XCTAssertEqual(shelter.rain?.intensity, 0.25)
        XCTAssertEqual(shelter.rain?.phase, volume.phase)
        XCTAssertGreaterThan(shelter.smoothedOutdoorExposure, 0.25)
        XCTAssertLessThan(shelter.smoothedOutdoorExposure, 1)
        let indoor = try XCTUnwrap(view.advance(profile: authored, state: weather, outdoorExposure: 1,
            enclosed: true, elapsedSeconds: 1, elapsedMilliseconds: 2250, grantedStreaks: 256,
            curtain: rain, surface: receiver, cut: true))
        XCTAssertNil(indoor.rain)
        XCTAssertEqual(indoor.rainIntensity, 0)
        XCTAssertEqual(indoor.atmosphere.extinctionPerMeter, 0)
        XCTAssertEqual(indoor.atmosphere.wetness, 0.75)
        XCTAssertEqual(receiver.wetness, 0.75)

        let reduced = try XCTUnwrap(view.advance(profile: authored, state: weather, outdoorExposure: 1,
            enclosed: false, elapsedSeconds: 0, elapsedMilliseconds: .max, grantedStreaks: 0,
            curtain: rain, surface: receiver, cut: true))
        XCTAssertNil(reduced.rain)
        XCTAssertEqual(reduced.rainIntensity, 1)
        XCTAssertEqual(reduced.atmosphere.extinctionPerMeter, outside.atmosphere.extinctionPerMeter)
        XCTAssertEqual(reduced.atmosphere.wetness, outside.atmosphere.wetness)

        let night = try XCTUnwrap(view.advance(profile: authored, state: state(rain: 0, hour: 0),
            outdoorExposure: 1, enclosed: false, elapsedSeconds: 1, elapsedMilliseconds: .max, grantedStreaks: 10,
            curtain: rain, surface: receiver))
        XCTAssertNil(night.rain)
        XCTAssertEqual(night.atmosphere.wetness, 0.75)
        XCTAssertLessThan(night.atmosphere.linearHazeColor.x, outside.atmosphere.linearHazeColor.x)
    }

    func testInvalidLateFallbackPreservesHistoryAndSnapshotReceivesExistingMetadata() throws {
        let configuration = try config()
        let weather = try state()
        let authored = try profile()
        let rain = try curtain()
        var view = SceneWeatherView(configuration: configuration)
        _ = view.advance(profile: authored, state: weather, outdoorExposure: 1,
            enclosed: false, elapsedSeconds: 0, elapsedMilliseconds: 0, grantedStreaks: 128, curtain: rain)
        var control = view
        let extreme = try XCTUnwrap(SceneHeightFog(referenceHeightMeters: -Double.greatestFiniteMagnitude,
            scaleHeightMeters: 1))
        let bad = try XCTUnwrap(SceneHeightFog.Path(startHeight: Double.greatestFiniteMagnitude,
            endHeight: Double.greatestFiniteMagnitude, lengthMeters: 1))
        XCTAssertNil(view.advance(profile: authored, state: weather, outdoorExposure: 0,
            enclosed: true, elapsedSeconds: 1, elapsedMilliseconds: 1000, grantedStreaks: 0,
            curtain: rain, heightFallback: .init(profile: extreme, representativePath: bad)))
        XCTAssertNil(view.advance(profile: authored, state: weather, outdoorExposure: 0,
            enclosed: true, elapsedSeconds: 1, elapsedMilliseconds: 1000, grantedStreaks: 4097, curtain: rain))
        let fog = try XCTUnwrap(SceneHeightFog(referenceHeightMeters: 0, scaleHeightMeters: 10))
        let path = try XCTUnwrap(SceneHeightFog.Path(startHeight: 10, endHeight: 10, lengthMeters: 100))
        let fallback = SceneWeatherView.HeightFallback(profile: fog, representativePath: path)
        let prepared = try XCTUnwrap(view.advance(profile: authored, state: weather, outdoorExposure: 0.5,
            enclosed: false, elapsedSeconds: 1, elapsedMilliseconds: 1000, grantedStreaks: 16,
            curtain: rain, presentation: .init(reflectsWetSurfaces: true), heightFallback: fallback))
        XCTAssertEqual(control.advance(profile: authored, state: weather, outdoorExposure: 0.5,
            enclosed: false, elapsedSeconds: 1, elapsedMilliseconds: 1000, grantedStreaks: 16,
            curtain: rain, presentation: .init(reflectsWetSurfaces: true), heightFallback: fallback), prepared)

        let origin = try point(0, 0, 0)
        let identifier = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        let orientation = try XCTUnwrap(SceneRenderOrientation(xyzw: [0, 0, 0, 1]))
        let camera = SceneCameraPose(position: origin, orientation: orientation)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
            aspectRatio: 16.0 / 9.0, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        let renderView = try XCTUnwrap(SceneRenderView(identifier: identifier, previousCameraPose: camera,
            currentCameraPose: camera, projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 100,
            visibilityMask: 1))
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65_536))
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [renderView], instances: [], budget: budget, localLights: nil,
            atmospheres: [identifier: prepared.atmosphere], rain: prepared.rain))
        XCTAssertEqual(snapshot.atmospheres[identifier], prepared.atmosphere)
        XCTAssertEqual(snapshot.rain, prepared.rain)
        XCTAssertEqual(snapshot.rain?.streaks, 16)
    }
}
