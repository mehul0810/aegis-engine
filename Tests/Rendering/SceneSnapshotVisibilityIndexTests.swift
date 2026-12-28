@testable import AegisMetal
import simd
import XCTest

final class SceneSnapshotVisibilityIndexTests: XCTestCase {
    func testAllActiveIndexMatchesSphereScanAsTotalSceneGrowsAndReportsCPUWork() throws {
        let frustum = SceneSnapshotCameraFrustum(viewProjection: matrix_identity_float4x4)
        let visibleCount = 128
        for sceneCount in [512, 4_096, 16_384] {
            let items = (0..<sceneCount).map { index -> SceneSnapshotVisibilityItem in
                let center: SIMD3<Float>
                if index < visibleCount {
                    let column = Float(index % 16)
                    let row = Float(index / 16)
                    center = [-0.9 + column * 0.12, -0.45 + row * 0.12, 0.5]
                } else {
                    // A growing off-screen tail exercises an all-active total-scene
                    // sweep. The real streamed-world active-window comparison remains
                    // an integration gate because the generic planner has no index hook.
                    center = [3 + Float(index - visibleCount) * 0.01,
                              Float(index % 11) * 0.03, 0.5]
                }
                return SceneSnapshotVisibilityItem(sourceIndex: index, center: center, radiusMeters: 0.025)
            }

            let buildStart = DispatchTime.now().uptimeNanoseconds
            let index = try XCTUnwrap(SceneSnapshotVisibilityIndex(items: items))
            let buildNanoseconds = DispatchTime.now().uptimeNanoseconds - buildStart
            func scan() -> [Int] {
                var result: [Int] = []
                for item in items where frustum.intersectsSphere(center: item.center,
                                                                  radiusMeters: item.radiusMeters) {
                    result.append(item.sourceIndex)
                }
                return result
            }

            let reference = scan()
            let indexed = index.query(frustum)
            XCTAssertEqual(indexed.sourceIndices, reference, "scene count \(sceneCount)")
            XCTAssertEqual(reference.count, visibleCount)
            XCTAssertLessThan(indexed.sphereTests, items.count,
                              "the hierarchy should prune leaf scans for scene count \(sceneCount)")

            var scanTimes: [UInt64] = []
            var indexTimes: [UInt64] = []
            scanTimes.reserveCapacity(51)
            indexTimes.reserveCapacity(51)
            for _ in 0..<51 {
                let scanStart = DispatchTime.now().uptimeNanoseconds
                let scanned = scan()
                scanTimes.append(DispatchTime.now().uptimeNanoseconds - scanStart)
                XCTAssertEqual(scanned.count, reference.count)

                let indexStart = DispatchTime.now().uptimeNanoseconds
                let queried = index.query(frustum)
                indexTimes.append(DispatchTime.now().uptimeNanoseconds - indexStart)
                XCTAssertEqual(queried.sourceIndices, reference)
            }
            func p95(_ values: [UInt64]) -> UInt64 {
                values.sorted()[Int(Double(values.count - 1) * 0.95)]
            }
            print("VISIBILITY_CPU scene=\(sceneCount) visible=\(visibleCount) "
                  + "build_us=\(Double(buildNanoseconds) / 1_000) "
                  + "scan_p95_us=\(Double(p95(scanTimes)) / 1_000) "
                  + "index_p95_us=\(Double(p95(indexTimes)) / 1_000) "
                  + "sphere_tests=\(indexed.sphereTests) node_tests=\(indexed.nodeTests) "
                  + "estimated_index_bytes=\(index.estimatedStorageBytes)")
        }
    }

    func testFarPlaneCancellationKeepsVisibleSphereAndHierarchyNode() throws {
        let s: Float = 0.70710677
        let q: Float = 1000 / (0.01 - 1000)
        let matrix = simd_float4x4(columns: (
            [16*s, 0, q*s, -s], [0, 16, 0, 0], [-16*s, 0, q*s, -s], [0, 0, q*0.01, 0]))
        let cpu = SceneSnapshotCameraFrustum(viewProjection: matrix)
        let gpu = GPUCullPlan.FrustumPlanes(viewProjection: matrix)
        let center: SIMD3<Float> = [-726.25, 0, -685.25]
        let clip = matrix * SIMD4(center, 1)
        XCTAssertLessThan(abs(clip.x), clip.w)
        XCTAssertLessThan(clip.z, clip.w)
        XCTAssertGreaterThan(clip.z, 0)
        for (point, visible) in [(center, true), (center * 4, false), (center * 0.9, true)] {
            XCTAssertEqual(gpu.intersectsSphere(center: point, radius: 0.7), visible)
            XCTAssertEqual(cpu.intersectsSphere(center: point, radiusMeters: 0.7), visible)
            XCTAssertEqual(cpu.intersectsAABB(center: SIMD3<Double>(point), halfExtent: .init(repeating: 0.7)), visible)
            let item = SceneSnapshotVisibilityItem(sourceIndex: 0, center: point, radiusMeters: 0.7)
            let index = try XCTUnwrap(SceneSnapshotVisibilityIndex(items: [item]))
            XCTAssertEqual(index.query(cpu).sourceIndices, visible ? [0] : [])
        }
    }

    func testSeamsOccludersAndSeparateViewsKeepTheScanVisibleSet() throws {
        var rotated = simd_float4x4()
        let cosine = cos(Float.pi / 4)
        let sine = sin(Float.pi / 4)
        rotated.columns = ([cosine, sine, 0, 0], [-sine, cosine, 0, 0],
                           [0, 0, 1, 0], [0, 0, 0, 1])
        var translated = matrix_identity_float4x4
        translated.columns.3.x = -4
        let views = [matrix_identity_float4x4, translated, rotated]

        for (viewIndex, viewProjection) in views.enumerated() {
            let inverse = simd_inverse(viewProjection)
            func item(_ sourceIndex: Int, clipCenter: SIMD3<Float>, radius: Double = 0) -> SceneSnapshotVisibilityItem {
                let world = inverse * SIMD4<Float>(clipCenter, 1)
                let center = SIMD3<Float>(world.x, world.y, world.z) / world.w
                return SceneSnapshotVisibilityItem(sourceIndex: sourceIndex, center: center,
                                                   radiusMeters: radius)
            }

            // Each of the six clip planes has a tolerance-only point just outside
            // the exact boundary. The following six spheres straddle those planes.
            let clipPoints: [SIMD3<Float>] = [
                [-1.0000005, 0, 0.5], [1.0000005, 0, 0.5],
                [0, -1.0000005, 0.5], [0, 1.0000005, 0.5],
                [0, 0, -0.0000005], [0, 0, 1.0000005],
                [-1.05, 0, 0.5], [1.05, 0, 0.5],
                [0, -1.05, 0.5], [0, 1.05, 0.5],
                [0, 0, -0.05], [0, 0, 1.05],
                // A nearer synthetic occluder and a visible background instance
                // at the same screen position. This CPU query does not infer occlusion.
                [0, 0, 0.3], [0, 0, 0.7]
            ]
            let radii: [Double] = [0, 0, 0, 0, 0, 0, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1,
                                   0.05, 0.05]
            var items = clipPoints.indices.map { index in
                item(index, clipCenter: clipPoints[index], radius: radii[index])
            }
            items.append(SceneSnapshotVisibilityItem(sourceIndex: 14, center: [10, 0, 0.5], radiusMeters: 0.2))
            for index in 15..<31 {
                let offscreen = SIMD3<Float>(3 + Float(index - 15) * 0.2,
                                             Float(index % 5) * 0.25, 0.5)
                items.append(item(index, clipCenter: offscreen, radius: 0.01))
            }

            let index = try XCTUnwrap(SceneSnapshotVisibilityIndex(items: items))
            let frustum = SceneSnapshotCameraFrustum(viewProjection: viewProjection)
            let scan = items.filter {
                frustum.intersectsSphere(center: $0.center, radiusMeters: $0.radiusMeters)
            }.map(\.sourceIndex)
            let query = index.query(frustum)
            XCTAssertEqual(query.sourceIndices, scan)
            XCTAssertTrue((0..<6).allSatisfy(scan.contains), "tolerance-only clip-plane cases must stay visible")
            XCTAssertTrue((6..<14).allSatisfy(scan.contains), "seam and occluder cases must stay visible")
            XCTAssertLessThan(query.sphereTests, items.count, "the >8 item fixture must exercise hierarchy pruning")

            if viewIndex == 0 {
                XCTAssertFalse(query.sourceIndices.contains(14), "the caster is outside the camera view")
                var shadowView = matrix_identity_float4x4
                shadowView.columns.3.x = -10
                let shadowFrustum = SceneSnapshotCameraFrustum(viewProjection: shadowView)
                let shadowScan = items.filter {
                    shadowFrustum.intersectsSphere(center: $0.center, radiusMeters: $0.radiusMeters)
                }.map(\.sourceIndex)
                let shadowQuery = index.query(shadowFrustum)
                XCTAssertEqual(shadowQuery.sourceIndices, shadowScan)
                XCTAssertTrue(shadowQuery.sourceIndices.contains(14), "the same item remains a shadow-view caster")
            }
        }
    }

    func testInvalidBoundsFailOpenAndIndexRejectsInvalidIdentityOrCapacity() throws {
        let invalidItems = [
            SceneSnapshotVisibilityItem(sourceIndex: 3, center: [.nan, 0, 0], radiusMeters: 0.1),
            SceneSnapshotVisibilityItem(sourceIndex: 8, center: [100, 0, 0], radiusMeters: .infinity)
        ]
        let index = try XCTUnwrap(SceneSnapshotVisibilityIndex(items: invalidItems))
        XCTAssertEqual(index.query(SceneSnapshotCameraFrustum(viewProjection: matrix_identity_float4x4))
            .sourceIndices, [3, 8])
        XCTAssertEqual(index.alwaysVisibleItemCount, 2)
        XCTAssertEqual(index.indexedItemCount, 0)

        XCTAssertNil(SceneSnapshotVisibilityIndex(items: [
            SceneSnapshotVisibilityItem(sourceIndex: 1, center: .zero, radiusMeters: 1),
            SceneSnapshotVisibilityItem(sourceIndex: 1, center: .zero, radiusMeters: 1)
        ]))
        XCTAssertNil(SceneSnapshotVisibilityIndex(items: [
            SceneSnapshotVisibilityItem(sourceIndex: -1, center: .zero, radiusMeters: 1)
        ]))
        let tooMany = (0...SceneSnapshotVisibilityIndex.maximumItemCount).map {
            SceneSnapshotVisibilityItem(sourceIndex: $0, center: .zero, radiusMeters: 1)
        }
        XCTAssertNil(SceneSnapshotVisibilityIndex(items: tooMany))
    }

    func testDynamicRefitMatchesScanAndDoesNotMutatePriorFrame() throws {
        let original = (0..<128).map { index in
            SceneSnapshotVisibilityItem(sourceIndex: index,
                center: [Float(index) * 0.2 - 1, 0, 0.5], radiusMeters: 0.1)
        }
        let frustum = SceneSnapshotCameraFrustum(viewProjection: matrix_identity_float4x4)
        let index = try XCTUnwrap(SceneSnapshotVisibilityIndex(items: original))
        let prior = index.query(frustum)
        let moved = original.map { item in
            SceneSnapshotVisibilityItem(sourceIndex: item.sourceIndex,
                center: item.center - SIMD3<Float>(5, 0, 0), radiusMeters: item.radiusMeters * 2)
        }
        let refit = try XCTUnwrap(index.refitted(items: moved))
        let scanned = moved.filter { frustum.intersectsSphere(center: $0.center, radiusMeters: $0.radiusMeters) }
            .map(\.sourceIndex)
        XCTAssertEqual(refit.query(frustum).sourceIndices, scanned)
        XCTAssertNotEqual(prior.sourceIndices, scanned)
        XCTAssertEqual(index.query(frustum), prior)
        XCTAssertEqual(refit.nodeCount, index.nodeCount)
        XCTAssertEqual(refit.estimatedStorageBytes, index.estimatedStorageBytes)
        XCTAssertNil(index.refitted(items: Array(moved.dropLast())))
        XCTAssertNil(index.refitted(items: Array(moved.reversed())))
        var invalid = moved
        invalid[0] = .init(sourceIndex: 0, center: [.nan, 0, 0], radiusMeters: 1)
        XCTAssertNil(index.refitted(items: invalid))
        let empty = try XCTUnwrap(SceneSnapshotVisibilityIndex(items: []))
        XCTAssertEqual(empty.refitted(items: [])?.query(frustum).sourceIndices, [])
    }

    func testVersionedLODHysteresisHoldsAndReleasesTransitions() throws {
        let policy = try XCTUnwrap(SceneSnapshotLODSelectionPolicy(maximumProjectedErrorPixels: 10,
                                                                   hysteresisFraction: 0.1))
        let levels = [0.0, 7.0, 10.0, 20.0]
        XCTAssertEqual(policy.version, SceneSnapshotLODSelectionPolicy.currentVersion)
        let initial = try XCTUnwrap(policy.select(projectedErrorsPixels: levels))
        XCTAssertEqual(initial.levelIndex, 2)

        let insideExitBand = try XCTUnwrap(policy.select(projectedErrorsPixels: [0, 7, 10, 22],
                                                         previous: initial))
        XCTAssertEqual(insideExitBand.levelIndex, 2)
        let outsideExitBand = try XCTUnwrap(policy.select(projectedErrorsPixels: [0, 7, 10.05, 22],
                                                          previous: initial))
        XCTAssertEqual(outsideExitBand.levelIndex, 1)

        let fine = SceneSnapshotLODSelectionState(version: policy.version, levelIndex: 1)
        let insideEnterBand = try XCTUnwrap(policy.select(projectedErrorsPixels: [0, 7, 9.5, 20],
                                                          previous: fine))
        XCTAssertEqual(insideEnterBand.levelIndex, 1)
        let outsideEnterBand = try XCTUnwrap(policy.select(projectedErrorsPixels: [0, 7, 8.95, 20],
                                                           previous: fine))
        XCTAssertEqual(outsideEnterBand.levelIndex, 2)

        let staleVersion = SceneSnapshotLODSelectionState(version: 0, levelIndex: 2)
        let reset = try XCTUnwrap(policy.select(projectedErrorsPixels: [0, 7, 10.05, 22],
                                                previous: staleVersion))
        XCTAssertEqual(reset.levelIndex, 1)
        XCTAssertNil(SceneSnapshotLODSelectionPolicy(version: 2, maximumProjectedErrorPixels: 10))
        XCTAssertNil(SceneSnapshotLODSelectionPolicy(maximumProjectedErrorPixels: .infinity))
        XCTAssertNil(SceneSnapshotLODSelectionPolicy(maximumProjectedErrorPixels: 10,
                                                     hysteresisFraction: 0.5))
        XCTAssertNil(policy.select(projectedErrorsPixels: [0, 10, 9]))
    }
}
