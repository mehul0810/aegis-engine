import AegisCore
import XCTest
import simd

final class WaterSurfaceTests: XCTestCase {
    private func clock() throws -> EnvironmentTransition {
        let calm = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0,
            windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 0))
        return try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 0,
            durationMilliseconds: 1, from: calm, to: calm))
    }

    private func patch(at center: WorldPosition) throws -> WaterSurface {
        let wave = try XCTUnwrap(WaterSurface.Wave(direction: [3, 4], wavelength: 8,
            amplitude: 0.25, periodMilliseconds: 4_000))
        return try XCTUnwrap(WaterSurface(center: center, halfExtent: [10, 20],
            depth: 5, tideAmplitude: 1, flow: [0.5, -0.25], waves: [wave]))
    }

    func testNormalAndMaterialVelocityFollowSampledSurface() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let water = try patch(at: origin)
        let environment = try clock()
        func sample(_ x: Double, _ z: Double, _ t: UInt64) throws -> WaterSurface.Sample {
            let point = try XCTUnwrap(origin.offset(by: [x, 0, z]))
            return try XCTUnwrap(water.sample(at: point, clock: environment, elapsedMilliseconds: t))
        }
        let surface = try sample(0, 0, 500)
        let dx = try sample(0.001, 0, 500).depth - sample(-0.001, 0, 500).depth
        let dz = try sample(0, 0.001, 500).depth - sample(0, -0.001, 500).depth
        let dt = try sample(0.0005, -0.00025, 501).depth - sample(-0.0005, 0.00025, 499).depth
        XCTAssertEqual(simd_length(surface.normal), 1, accuracy: 1e-12)
        XCTAssertEqual(-surface.normal.x / surface.normal.y, dx / 0.002, accuracy: 1e-7)
        XCTAssertEqual(-surface.normal.z / surface.normal.y, dz / 0.002, accuracy: 1e-7)
        XCTAssertEqual(surface.velocity.y, dt / 0.002, accuracy: 1e-6)
        XCTAssertEqual(try sample(0, 0, 0).depth, 4, accuracy: 1e-12)
        XCTAssertEqual(try sample(0, 0, 21_600_000).depth, 6, accuracy: 1e-12)
        XCTAssertEqual(try sample(0, 0, 0), try sample(0, 0, 86_400_000))
    }

    func testRebasePatchEdgesAndReplay() throws {
        let environment = try clock()
        var reference: WaterSurface.Sample?
        for x in [0.0, 1e12] {
            let center = try XCTUnwrap(WorldPosition(meters: [x, 30, -x]))
            let water = try patch(at: center)
            let point = try XCTUnwrap(center.offset(by: [10, 0, -20]))
            let sample = try XCTUnwrap(water.sample(at: point, clock: environment, elapsedMilliseconds: .max))
            let shifted = try XCTUnwrap(center.offset(by: [8, 0, -16]))
            let local = try XCTUnwrap(sample.position.relative(to: shifted, maximumAxisOffsetMeters: 5))
            XCTAssertEqual(local.x, 2)
            XCTAssertEqual(local.z, -4)
            XCTAssertEqual(Double(local.y), sample.heightAbovePoint, accuracy: 1e-6)
            if let reference {
                XCTAssertEqual(reference.normal, sample.normal)
                XCTAssertEqual(reference.velocity, sample.velocity)
                XCTAssertEqual(reference.depth, sample.depth)
            }
            reference = sample
            let outside = try XCTUnwrap(point.offset(by: [0.5, 0, 0]))
            XCTAssertNil(water.sample(at: outside, clock: environment, elapsedMilliseconds: .max))
            XCTAssertEqual(water.sample(at: point, clock: environment, elapsedMilliseconds: .max), sample)
        }
    }

    func testFloatSettlesAndDryAndBedContactsAreDistinct() throws {
        let center = try XCTUnwrap(WorldPosition(meters: .zero))
        let environment = try clock()
        let water = try XCTUnwrap(WaterSurface(center: center, halfExtent: [10, 10],
            depth: 3, tideAmplitude: 0, flow: [1, 0], waves: []))
        func force(_ y: Double, _ speed: Double) throws -> SIMD3<Double>? {
            let point = try XCTUnwrap(center.offset(by: [0, y, 0]))
            let state = try XCTUnwrap(water.sample(at: point, clock: environment, elapsedMilliseconds: 0))
            return state.forceNewtons(boxSize: [1, 1, 1], bodyVelocity: [0, speed, 0])
        }
        XCTAssertEqual(try force(1, 0), SIMD3<Double>.zero)
        XCTAssertNil(try force(-3, 0))
        XCTAssertNil(try force(0, .nan))
        let equilibrium = try XCTUnwrap(force(0, 0))
        XCTAssertEqual(equilibrium.x, 1_000, accuracy: 1e-9)
        XCTAssertEqual(equilibrium.y, 4_905, accuracy: 1e-9)
        var height = 0.2
        var speed = 0.0
        for _ in 0..<600 {
            let lift = try XCTUnwrap(force(height, speed))
            speed += (lift.y / 500 - 9.81) / 60
            height += speed / 60
        }
        XCTAssertEqual(height, 0, accuracy: 0.001)
        XCTAssertEqual(speed, 0, accuracy: 0.001)
    }

    func testRejectsMalformedWavesAndUnsafePatches() throws {
        let center = try XCTUnwrap(WorldPosition(meters: .zero))
        let high = try XCTUnwrap(WorldPosition(meters: [0, 1e24, 0]))
        XCTAssertNil(try patch(at: high).sample(at: high, clock: clock(), elapsedMilliseconds: 0))
        XCTAssertNil(WaterSurface.Wave(direction: .zero, wavelength: 8, amplitude: 1, periodMilliseconds: 1_000))
        XCTAssertNil(WaterSurface.Wave(direction: [1, 0], wavelength: .nan, amplitude: 1, periodMilliseconds: 1_000))
        XCTAssertNil(WaterSurface.Wave(direction: [1, 0], wavelength: 8, amplitude: 1, periodMilliseconds: 0))
        let wave = try XCTUnwrap(WaterSurface.Wave(direction: [1, 0], wavelength: 16,
            amplitude: 0.2, periodMilliseconds: 4_000))
        XCTAssertNil(WaterSurface(center: center, halfExtent: [10, 10], depth: 3, tideAmplitude: 0,
                                  flow: .zero, waves: Array(repeating: wave, count: 9)))
        XCTAssertNil(WaterSurface(center: center, halfExtent: [10, 10], depth: 0.2, tideAmplitude: 0,
                                  flow: .zero, waves: [wave]))
        XCTAssertNil(WaterSurface(center: center, halfExtent: [10, 10], depth: 3, tideAmplitude: 0,
                                  flow: [.infinity, 0], waves: []))
    }
}
