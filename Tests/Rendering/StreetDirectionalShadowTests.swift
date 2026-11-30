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

    func testNestedCoverageUsesIndependentTexelSnappingAndAStableDepthRange() throws {
        XCTAssertNil(StreetDirectionalShadow(center: .zero, radius: 8, farRadius: 32))
        for far: Float in [15.99, 64.01, .nan, .infinity] {
            XCTAssertNil(StreetDirectionalShadow(center: .zero, radius: 8, anchor: .viewTarget, farRadius: far))
        }
        let options = try XCTUnwrap(StreetDirectionalShadow(center: .zero, radius: 8,
                                                             anchor: .viewTarget, farRadius: 32))
        XCTAssertEqual(options.allocatedLogicalTextureBytes, 2_097_152)
        let texel = 2 * options.radius / Float(StreetDirectionalShadow.resolution)
        let delta = StreetDirectionalShadow.lightRight * texel
        let nearOrigin = options.lightViewProjection(following: .zero)
        let farOrigin = try XCTUnwrap(options.farLightViewProjection(following: .zero))
        let nearMoved = options.lightViewProjection(following: delta)
        let farHeld = try XCTUnwrap(options.farLightViewProjection(following: delta))
        let farMoved = try XCTUnwrap(options.farLightViewProjection(following: 3 * delta))
        XCTAssertEqual(nearOrigin.columns.3.x - nearMoved.columns.3.x, 2 / 512, accuracy: 0.000001)
        XCTAssertEqual(farHeld.columns.3, farOrigin.columns.3)
        XCTAssertEqual(farOrigin.columns.3.x - farMoved.columns.3.x, 2 / 512, accuracy: 0.000001)
        XCTAssertEqual(farMoved.columns.3.z, farOrigin.columns.3.z)
        let shift = StreetDirectionalShadow.sun * options.biasMeters
        let biased = farOrigin * SIMD4(shift, 1)
        XCTAssertEqual(farOrigin.columns.3.z - biased.z, options.biasMeters / 128, accuracy: 0.000001)
    }

    func testCameraDepthSlicesConservativelyEncloseRotatingFrustaAndCasterPadding() throws {
        typealias Slices = StreetDirectionalShadow.DepthSlices
        for (split, far): (Float, Float) in [(1, 10), (8, 11.9), (8, 121), (.nan, 32), (8, .infinity)] {
            XCTAssertNil(Slices(splitMeters: split, farMeters: far))
        }
        let slices = try XCTUnwrap(Slices(splitMeters: 8, farMeters: 28))
        let shadow = try XCTUnwrap(StreetDirectionalShadow(center: .zero, radius: 8, anchor: .cameraDepth(slices)))
        XCTAssertEqual(shadow.allocatedLogicalTextureBytes, 2_097_152)
        let eye: SIMD3<Float> = [81, 4, -68]
        let scale: SIMD2<Float> = [1.1, 1.7]
        var prior: SIMD2<Float>?
        for direction: SIMD3<Float> in [[0, 0, -1], [0.8, -0.6, 0.4], [-0.3, 0.8, -0.7]] {
            let forward = simd_normalize(direction)
            let right = simd_normalize(simd_cross(forward, [0, 1, 0]))
            let up = simd_cross(right, forward)
            let view = simd_float4x4(columns: ([right.x, up.x, -forward.x, 0],
                                               [right.y, up.y, -forward.y, 0],
                                               [right.z, up.z, -forward.z, 0], [0, 0, 0, 1]))
            let near = StreetRenderer.cameraNearPlane
            let frame = try XCTUnwrap(shadow.depthFrame(eye: eye, view: view, nearPlane: near, projectionScale: scale))
            if let prior { XCTAssertEqual(prior, frame.inverseDepthRanges) }
            prior = frame.inverseDepthRanges
            XCTAssertEqual(simd_dot(frame.depthPlane, SIMD4(eye + forward * 8, 1)), 8, accuracy: 0.00002)
            let layers = [(frame.near, near, frame.selection.y), (frame.far, frame.selection.x, frame.selection.w)]
            for (matrix, start, end) in layers {
                for depth in [start, end] {
                    for x: Float in [-1, 1] {
                        for y: Float in [-1, 1] {
                            let corner = eye + forward * depth + right * (x * depth / scale.x) + up * (y * depth / scale.y)
                            for padding: Float in [0, 23] {
                                let point = matrix * SIMD4(corner + StreetDirectionalShadow.sun * padding, 1)
                                XCTAssertLessThan(abs(point.x), 1)
                                XCTAssertLessThan(abs(point.y), 1)
                                XCTAssertTrue((0...1).contains(point.z))
                            }
                        }
                    }
                }
            }
        }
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
