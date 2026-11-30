@testable import AegisMetal
import simd
import AegisCore
import XCTest

final class StreetDirectionalShadowTests: XCTestCase {
    func testOptionsRejectNonfiniteAndOutOfBounds() {
        for value: Float in [.nan, .infinity, -.infinity, -1025, 1025] {
            XCTAssertNil(StreetDirectionalShadow(center: [value, 0, 0], radius: 10))
        }
        for radius: Float in [.nan, .infinity, 0, 3.9, 32.1] {
            XCTAssertNil(StreetDirectionalShadow(center: .zero, radius: radius))
        }
        for bias: Float in [.nan, .infinity, -0.01, 0.51] {
            XCTAssertNil(StreetDirectionalShadow(center: .zero, radius: 10, biasMeters: bias))
        }
        XCTAssertEqual(StreetDirectionalShadow.logicalTextureBytes, 1_048_576)
        XCTAssertEqual(StreetDirectionalShadow(center: .zero, radius: 8)?.biasMeters ?? 0, 0.1, accuracy: 0.00001)
        XCTAssertEqual(StreetDirectionalShadow(center: .zero, radius: 8)?.filtering, .hard)
        XCTAssertEqual(StreetDirectionalShadow(center: .zero, radius: 8, filtering: .filtered)?.filtering, .filtered)
    }

    func testProjectionAndBiasUseWorldSpace() throws {
        let options = try XCTUnwrap(StreetDirectionalShadow(center: [12, 3, -8], radius: 10, biasMeters: 0.2))
        func project(_ point: SIMD3<Float>) -> SIMD4<Float> { options.lightViewProjection * SIMD4(point, 1) }
        let center = project(options.center)
        XCTAssertEqual(center.x, 0, accuracy: 0.00001)
        XCTAssertEqual(center.y, 0, accuracy: 0.00001)
        XCTAssertEqual(center.z, 0.5, accuracy: 0.00001)
        let towardSun = project(options.center + StreetDirectionalShadow.sun * 0.2)
        XCTAssertEqual(center.z - towardSun.z, options.depthBias, accuracy: 0.00001)
        XCTAssertEqual(options.depthBias, 0.005, accuracy: 0.000001)
        XCTAssertEqual(towardSun.x, center.x, accuracy: 0.00001)
        XCTAssertEqual(towardSun.y, center.y, accuracy: 0.00001)
    }

    func testFilteringIsOptInAndDoesNotChangeProjectionOrBias() throws {
        let hard = try XCTUnwrap(StreetDirectionalShadow(center: [2, 1, -3], radius: 24, biasMeters: 0.2))
        let filtered = try XCTUnwrap(StreetDirectionalShadow(center: [2, 1, -3], radius: 24,
                                                               biasMeters: 0.2, filtering: .filtered))
        XCTAssertEqual(hard.filtering, .hard)
        XCTAssertEqual(filtered.filtering, .filtered)
        XCTAssertEqual(hard.biasMeters, filtered.biasMeters)
        XCTAssertEqual(hard.depthBias, filtered.depthBias)
        for i in 0..<4 { XCTAssertEqual(hard.lightViewProjection[i], filtered.lightViewProjection[i]) }
    }

    func testViewTargetSnapsInTheLightPlaneWithFixedDepth() throws {
        let moving = try XCTUnwrap(StreetDirectionalShadow(center: [2, 1, -3], radius: 8, anchor: .viewTarget))
        let fixed = try XCTUnwrap(StreetDirectionalShadow(center: moving.center, radius: moving.radius))
        let oneTexel = StreetDirectionalShadow.lightRight * (2 * moving.radius / Float(StreetDirectionalShadow.resolution))
        let origin = moving.lightViewProjection(following: .zero)
        let smallStep = moving.lightViewProjection(following: oneTexel * 0.25)
        let positive = moving.lightViewProjection(following: oneTexel * 0.75)
        let negative = moving.lightViewProjection(following: oneTexel * -0.75)
        let invalid = moving.lightViewProjection(following: [.nan, 0, 0])
        let outside = moving.lightViewProjection(following: [0, 2049, 0])
        for column in 0..<4 {
            XCTAssertEqual(origin[column], smallStep[column])
            XCTAssertEqual(invalid[column], fixed.lightViewProjection[column])
            XCTAssertEqual(outside[column], fixed.lightViewProjection[column])
            XCTAssertEqual(fixed.lightViewProjection(following: oneTexel)[column], fixed.lightViewProjection[column])
        }
        XCTAssertEqual(positive.columns.3.x, -2 / Float(StreetDirectionalShadow.resolution), accuracy: 0.000001)
        XCTAssertEqual(negative.columns.3.x, 2 / Float(StreetDirectionalShadow.resolution), accuracy: 0.000001)
        XCTAssertEqual(positive.columns.3.y, origin.columns.3.y)
        XCTAssertEqual(positive.columns.3.z, fixed.lightViewProjection.columns.3.z)
    }

    func testStreetBudgetRejectsUnboundedInputs() {
        let building = Bounds([-12, -10], [-9, -5])
        func layout(_ footprint: Bounds, _ count: Int) -> StreetLayout {
            StreetLayout(footprint: footprint, buildings: Array(repeating: building, count: count),
                         playerStart: [0, 2], carStart: [0, -2], goal: [0, -6])
        }
        XCTAssertTrue(StreetDirectionalShadow.supports(layout(Bounds([-25, -44], [25, 16]), 64)))
        XCTAssertFalse(StreetDirectionalShadow.supports(layout(Bounds([-25, -44], [25, 16]), 65)))
        XCTAssertFalse(StreetDirectionalShadow.supports(layout(Bounds([-25, -300], [25, 16]), 0)))
        XCTAssertFalse(StreetDirectionalShadow.supports(layout(Bounds([-2000, -44], [25, 16]), 0)))
    }
}
