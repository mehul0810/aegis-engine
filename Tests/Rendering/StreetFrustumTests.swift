@testable import AegisMetal
import AegisCore
import Metal
import simd
import XCTest

final class StreetFrustumTests: XCTestCase {
    func testMetalClipPlanesKeepPartialAndBoundaryBoxes() throws {
        let f = try XCTUnwrap(StreetFrustum(worldToClip: matrix_identity_float4x4))
        func bounds(_ center: SIMD3<Float>, _ half: SIMD3<Float> = SIMD3(repeating: 0.1)) -> StreetVisibilityBounds {
            StreetVisibilityBounds(center: center, halfExtent: half)
        }
        XCTAssertTrue(f.mayIntersect(bounds([0, 0, 0.5])))
        for center: SIMD3<Float> in [[1.05, 0, 0.5], [-1.05, 0, 0.5], [0, 1.05, 0.5],
                                    [0, -1.05, 0.5], [0, 0, -0.05], [0, 0, 1.05]] {
            XCTAssertTrue(f.mayIntersect(bounds(center)), "partial box \(center)")
        }
        for center: SIMD3<Float> in [[1.2, 0, 0.5], [-1.2, 0, 0.5], [0, 1.2, 0.5],
                                    [0, -1.2, 0.5], [0, 0, -0.2], [0, 0, 1.2]] {
            XCTAssertFalse(f.mayIntersect(bounds(center)), "outside box \(center)")
        }
        XCTAssertTrue(f.mayIntersect(bounds([1.100001, 0, 0.5]))) // conservative roundoff margin
        XCTAssertTrue(f.mayIntersect(bounds([0, 0, 0.5], [10, 10, 10]))) // camera inside box
    }

    func testReverseDepthAndMovingTransform() throws {
        let reverse = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, -1, 0], [0, 0, 1, 1]))
        let normal = try XCTUnwrap(StreetFrustum(worldToClip: matrix_identity_float4x4))
        let reversed = try XCTUnwrap(StreetFrustum(worldToClip: reverse))
        for z: Float in [-0.3, -0.05, 0, 0.5, 1, 1.05, 1.3] {
            let box = StreetVisibilityBounds(center: [0, 0, z], halfExtent: SIMD3(repeating: 0.1))
            XCTAssertEqual(normal.mayIntersect(box), reversed.mayIntersect(box))
        }
        var moved = matrix_identity_float4x4
        moved.columns.3.x = -4
        let shifted = try XCTUnwrap(StreetFrustum(worldToClip: moved))
        let box = StreetVisibilityBounds(center: [4, 0, 0.5], halfExtent: SIMD3(repeating: 0.1))
        XCTAssertFalse(normal.mayIntersect(box))
        XCTAssertTrue(shifted.mayIntersect(box))
    }

    func testPerspectiveReverseDepthMatchesForwardMetalClip() throws {
        let n: Float = 0.08, f: Float = 140, r = f / (n - f)
        let projection = simd_float4x4(columns: ([1.7, 0, 0, 0], [0, 1.7, 0, 0],
                                                  [0, 0, r, -1], [0, 0, n * r, 0]))
        var reverse = projection
        for column in 0..<4 { reverse[column].z = projection[column].w - projection[column].z }
        let a = try XCTUnwrap(StreetFrustum(worldToClip: projection))
        let b = try XCTUnwrap(StreetFrustum(worldToClip: reverse))
        for z: Float in [1, -0.02, -0.08, -0.2, -3, -139.9, -141] {
            for x: Float in [-10, -1, 0, 1, 10] {
                let box = StreetVisibilityBounds(center: [x, 0, z], halfExtent: [0.03, 0.03, 0.03])
                XCTAssertEqual(a.mayIntersect(box), b.mayIntersect(box), "x=\(x), z=\(z)")
            }
        }
        XCTAssertTrue(a.mayIntersect(StreetVisibilityBounds(center: [0, 0, -3], halfExtent: [0.1, 0.1, 0.1])))
        XCTAssertFalse(a.mayIntersect(StreetVisibilityBounds(center: [0, 0, 1], halfExtent: [0.1, 0.1, 0.1])))
        XCTAssertFalse(a.mayIntersect(StreetVisibilityBounds(center: [0, 0, -141], halfExtent: [0.1, 0.1, 0.1])))
    }

    func testInvalidMatrixAndBoundsFailOpen() throws {
        var invalid = matrix_identity_float4x4
        invalid.columns.0.x = .nan
        XCTAssertNil(StreetFrustum(worldToClip: invalid))
        XCTAssertNil(StreetFrustum(worldToClip: simd_float4x4()))
        let f = try XCTUnwrap(StreetFrustum(worldToClip: matrix_identity_float4x4))
        for bound in [StreetVisibilityBounds(center: [.nan, 0, 0], halfExtent: .zero),
                      StreetVisibilityBounds(center: [100, 0, 0], halfExtent: [.infinity, 1, 1]),
                      StreetVisibilityBounds(center: [100, 0, 0], halfExtent: [-1, 1, 1])] {
            XCTAssertTrue(f.mayIntersect(bound))
        }
        var largeTranslation = matrix_identity_float4x4
        largeTranslation.columns.3.x = -1000
        let translated = try XCTUnwrap(StreetFrustum(worldToClip: largeTranslation))
        XCTAssertTrue(translated.mayIntersect(StreetVisibilityBounds(center: [1001.101, 0, 0.5],
                                                                     halfExtent: [0.1, 0.1, 0.1])))
    }

    func testShadowRunsPreserveBoundaryAndCoalesceWhenFragmented() throws {
        let frustum = try XCTUnwrap(StreetFrustum(worldToClip: matrix_identity_float4x4))
        let outside = StreetVisibilityBounds(center: [4, 0, 0.5], halfExtent: SIMD3(repeating: 0.2))
        let partial = StreetVisibilityBounds(center: [1.1, 0, 0.5], halfExtent: SIMD3(repeating: 0.2))
        let invalid = StreetVisibilityBounds(center: [.nan, 0, 0], halfExtent: .zero)
        let test = [outside, partial, invalid, outside, partial, outside]
        var runs = [Range<Int>]()
        XCTAssertTrue(collectStreetShadowRuns(test, frustum: frustum, limit: 2, runs: &runs))
        XCTAssertEqual(runs, [1..<3, 4..<5])
        XCTAssertTrue(collectStreetShadowRuns(test, frustum: frustum, limit: 1, runs: &runs))
        XCTAssertEqual(runs, [1..<5])
        let unequal = [partial, outside, partial, outside, outside, outside, partial]
        XCTAssertTrue(collectStreetShadowRuns(unequal, frustum: frustum, limit: 2, runs: &runs))
        XCTAssertEqual(runs, [0..<3, 6..<7])
        XCTAssertFalse(collectStreetShadowRuns(test, frustum: nil, limit: 2, runs: &runs))
        XCTAssertTrue(runs.isEmpty)
        XCTAssertTrue(collectStreetShadowRuns([outside], frustum: frustum, limit: 2, runs: &runs))
        XCTAssertTrue(runs.isEmpty)
    }

    func testProjectedBoxCornersAreNeverRejected() throws {
        let near: Float = 0.08, far: Float = 140, r = far / (near - far)
        let projection = simd_float4x4(columns: ([1.3, 0, 0, 0], [0, 1.7, 0, 0],
                                                  [0, 0, r, -1], [0, 0, near * r, 0]))
        let frustum = try XCTUnwrap(StreetFrustum(worldToClip: projection))
        // Deterministic coverage over the near, far, side and eye planes.
        var state: UInt64 = 42
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float((state >> 40) & 0xFFFFFF) / Float(0xFFFFFF)
        }
        var checked = 0
        for _ in 0..<2000 {
            let center = SIMD3<Float>((next() - 0.5) * 160, (next() - 0.5) * 100, (next() - 0.8) * 180)
            let extent = SIMD3<Float>(next() * 8, next() * 8, next() * 8)
            var cornerVisible = false
            for x: Float in [-1, 1] { for y: Float in [-1, 1] { for z: Float in [-1, 1] {
                let p = center + extent * SIMD3(x, y, z)
                let clip = projection * SIMD4(p, 1)
                if clip.x >= -clip.w && clip.x <= clip.w && clip.y >= -clip.w && clip.y <= clip.w
                    && clip.z >= 0 && clip.z <= clip.w { cornerVisible = true }
            }}}
            if cornerVisible {
                checked += 1
                XCTAssertTrue(frustum.mayIntersect(StreetVisibilityBounds(center: center, halfExtent: extent)))
            }
        }
        XCTAssertGreaterThan(checked, 20)
    }

    func testOptInRejectsUnboundedStreetBeforeDeviceAllocation() {
        let footprint = Bounds([-25, -44], [25, 16])
        let box = Bounds([9, -10], [12, -5])
        let layout = StreetLayout(footprint: footprint, buildings: Array(repeating: box, count: 65),
                                  playerStart: [0, 2], carStart: [0, 0], goal: [0, -20])
        XCTAssertFalse(StreetGeometryBudget.supports(layout))
        XCTAssertThrowsError(try StreetRenderer(device: nil, color: .bgra8Unorm_srgb, layout: layout,
                                                 staticFrustumCulling: true)) { error in
            guard case RenderError.badCommand = error else { return XCTFail("Expected layout rejection before device allocation") }
        }
    }

    func testVisibleRunsPreserveOrderAndFailOpen() throws {
        let f = try XCTUnwrap(StreetFrustum(worldToClip: matrix_identity_float4x4))
        func box(_ x: Float) -> StreetVisibilityBounds {
            StreetVisibilityBounds(center: [x, 0, 0.5], halfExtent: [0.1, 0.1, 0.1])
        }
        let bounds = [box(0), box(0.5), box(3), box(-0.5), box(-3), box(.nan)]
        var runs: [Range<Int>] = []
        let counts = forEachStreetVisibleRun(bounds, frustum: f) { runs.append($0) }
        XCTAssertEqual(runs, [0..<2, 3..<4, 5..<6])
        XCTAssertEqual(counts.submitted, 4)
        XCTAssertEqual(counts.drawCalls, 3)
        runs.removeAll()
        let fallback = forEachStreetVisibleRun(bounds, frustum: nil) { runs.append($0) }
        XCTAssertEqual(runs, [0..<bounds.count])
        XCTAssertEqual(fallback.submitted, bounds.count)
        XCTAssertEqual(fallback.drawCalls, 1)
        runs.removeAll()
        let empty = forEachStreetVisibleRun([], frustum: f) { runs.append($0) }
        XCTAssertTrue(runs.isEmpty)
        XCTAssertEqual(empty.submitted, 0)
        XCTAssertEqual(empty.drawCalls, 0)
    }
}
