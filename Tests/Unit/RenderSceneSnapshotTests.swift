import XCTest
import simd
@testable import AegisCore

final class RenderSceneSnapshotTests: XCTestCase {
    func testSpecularResponseAdmissionAndSnapshotPayload() throws {
        let values = Array(repeating: SIMD3<Float>(0.4, 0.2, 0.1), count: 25)
        func make(_ rgb: [SIMD3<Float>], n: SIMD3<Float> = [0, 0, 1],
                  t: SIMD3<Float> = [1, 0, 0], color: SIMD3<Float> = [0.8, 0.5, 0.2],
                  roughness: Float = 0.35, center: SIMD2<Float> = .zero,
                  span: SIMD2<Float> = [0.3, 0.12]) -> SceneSpecularResponse? {
            SceneSpecularResponse(normal: n, tangent: t, baseColor: color, roughness: roughness,
                                  center: center, halfExtent: span, radiance: rgb)
        }
        XCTAssertNil(make(Array(values.dropLast())))
        XCTAssertNil(make(values + [.zero]))
        for value: Float in [-0.01, .nan, .infinity, -.infinity, 32.1] {
            var invalid = values
            invalid[24].z = value
            XCTAssertNil(make(invalid))
            XCTAssertNil(make(values, color: [1, value, 0]))
            XCTAssertNil(make(values, roughness: value))
            XCTAssertNil(make(values, span: [value, 0.5]))
        }
        XCTAssertNil(make(values, n: .zero))
        XCTAssertNil(make(values, t: [0, 0, 1]))
        XCTAssertNil(make(values, n: [.nan, 0, 1]))
        XCTAssertNil(make(values, t: [1, .infinity, 0]))
        XCTAssertNil(make(values, center: [.nan, 0]))
        XCTAssertNil(make(values, center: [0, -3.9]))
        XCTAssertNil(make(values, span: [0, 1]))
        XCTAssertNil(make(values, roughness: 0.049))
        let response = try XCTUnwrap(make(values))
        XCTAssertEqual(response.vectors.count, 30)
        XCTAssertEqual(SceneSpecularResponse.logicalCoefficientBytes, 480)
        let original = try view(1, origin: world())
        let selected = original.withSpecularResponse(response)
        XCTAssertNil(original.specularResponse)
        XCTAssertEqual(selected.withSpecularResponse(nil), original)
        func scene(_ v: SceneRenderView, limit: Int = 65536) -> RenderSceneSnapshot? {
            guard let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                                                         maximumLogicalBytes: limit) else { return nil }
            return RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
                                       views: [v], instances: [], budget: budget)
        }
        let before = try XCTUnwrap(scene(original))
        // A pre-response one-view snapshot was admitted at exactly 224 bytes.
        XCTAssertEqual(before.logicalElementByteCount, 224)
        XCTAssertNotNil(scene(original, limit: 224))
        let expected = before.logicalElementByteCount + 480
        XCTAssertNil(scene(selected, limit: expected - 1))
        XCTAssertEqual(scene(selected, limit: expected)?.logicalElementByteCount, expected)
    }

    func testSunBlockersAreOptInAndBudgeted() throws {
        let low = try world(), high = try world(2,3,4)
        let box = try XCTUnwrap(SceneSunBlocker(minimum: low, maximum: high))
        XCTAssertNil(SceneSunBlocker(minimum: high, maximum: low))
        XCTAssertNil(SceneSunBlocker(minimum: low, maximum: try world(0,1,1)))
        XCTAssertNil(SceneSunBlocker(minimum: low, maximum: try world(1,1,1025)))
        let camera = try view(1,origin: low)
        let glass = try XCTUnwrap(SceneGlazing(minimum: low,maximum: try world(1,2,0),absorption: 0.1,
                                               upper: .zero,lower: .zero))
        func make(_ count: Int, panes: Int = 0, bytes: Int = 65536) -> RenderSceneSnapshot? {
            RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: [camera], instances: [],
                budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: bytes)!,
                localLights: nil, rain: nil, glazing: nil, bouncePanels: [],
                sunBlockers: Array(repeating: box,count: count), rasterPanes: Array(repeating: glass,count: panes))
        }
        let initial = try XCTUnwrap(make(0)), full = try XCTUnwrap(make(16))
        XCTAssertEqual(full.logicalElementByteCount-initial.logicalElementByteCount,16*MemoryLayout<SceneSunBlocker>.stride)
        XCTAssertNil(make(16,bytes: full.logicalElementByteCount-1))
        XCTAssertNil(make(17))
        let windows = try XCTUnwrap(make(16,panes: 7))
        XCTAssertEqual(windows.logicalElementByteCount-full.logicalElementByteCount,7*MemoryLayout<SceneGlazing>.stride)
        XCTAssertNil(make(16,panes: 8))
        XCTAssertNil(make(16,panes: 7,bytes: windows.logicalElementByteCount-1))
    }

    private func identifier(_ value: UInt64) throws -> SceneRenderIdentifier {
        try XCTUnwrap(SceneRenderIdentifier(rawValue: value))
    }

    private func world(_ x: Double = 0, _ y: Double = 0, _ z: Double = 0) throws -> WorldPosition {
        try XCTUnwrap(WorldPosition(meters: [x, y, z]))
    }

    private func orientation(_ value: SIMD4<Float> = [0, 0, 0, 1]) throws -> SceneRenderOrientation {
        try XCTUnwrap(SceneRenderOrientation(xyzw: value))
    }

    private func pose(_ position: WorldPosition, _ rotation: SceneRenderOrientation? = nil,
                      scale: SIMD3<Float> = SIMD3(repeating: 1)) throws -> SceneRenderPose {
        try XCTUnwrap(SceneRenderPose(position: position, orientation: rotation ?? orientation(), scale: scale))
    }

    private func cameraPose(_ position: WorldPosition,
                            _ rotation: SceneRenderOrientation? = nil) throws -> SceneCameraPose {
        let orientation = try rotation ?? self.orientation()
        return SceneCameraPose(position: position, orientation: orientation)
    }

    private func projection() throws -> ScenePerspectiveProjection {
        try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
                                                  aspectRatio: 16.0 / 9.0,
                                                  nearPlaneMeters: 0.1,
                                                  farPlaneMeters: 2_000))
    }

    private func view(_ id: UInt64, origin: WorldPosition,
                      previous: WorldPosition? = nil, current: WorldPosition? = nil,
                      mask: UInt64 = .max, maximumOffset: Double = 100,
                      directionalLight: SceneRenderDirectionalLight? = nil,
                      probe: SceneDiffuseIrradianceProbe? = nil) throws -> SceneRenderView {
        let previous = try cameraPose(previous ?? origin)
        let current = try cameraPose(current ?? origin)
        return try XCTUnwrap(SceneRenderView(identifier: identifier(id),
                                              previousCameraPose: previous,
                                              currentCameraPose: current,
                                              projection: projection(), worldOrigin: origin,
                                              maximumAxisOffsetMeters: maximumOffset,
                                              visibilityMask: mask,
                                              directionalLight: directionalLight,
                                              diffuseIrradianceProbe: probe))
    }

    func testViewProbeHasBoundedSnapshotPayloadAndBudgetAccounting() throws {
        var coefficients = [SIMD4<Float>](repeating: .zero, count: 9)
        coefficients[0] = [1, 0.5, 0.25, 0]
        let probe = try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients: coefficients))
        let origin = try world()
        let plain = try view(1, origin: origin)
        let probed = try view(2, origin: origin, probe: probe)
        let budget = try budget(views: 2, instances: 0)
        let withoutProbe = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [plain, view(2, origin: origin)], instances: [], budget: budget))
        let withProbe = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [plain, probed], instances: [], budget: budget))
        XCTAssertEqual(withProbe.logicalElementByteCount - withoutProbe.logicalElementByteCount,
                       SceneDiffuseIrradianceProbe.logicalCoefficientBytes)
        XCTAssertEqual(withProbe.views[1].diffuseIrradianceProbe, probe)
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [plain, probed], instances: [], budget: try self.budget(views: 2, instances: 0,
                bytes: withProbe.logicalElementByteCount - 1)))
    }

    private func budget(views: Int = 4, instances: Int = 128, bytes: Int = 1_048_576)
        throws -> SceneRenderSnapshotBudget {
        try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: views,
                                                 maximumInstances: instances,
                                                 maximumLogicalBytes: bytes))
    }

    private func instance(_ id: UInt64, entity: UInt64, mesh: UInt64,
                          previous: SceneRenderPose, current: SceneRenderPose,
                          mask: UInt64 = .max) throws -> SceneRenderInstance {
        SceneRenderInstance(identifier: try identifier(id), entityIdentifier: try identifier(entity),
                            meshIdentifier: try identifier(mesh), previousPose: previous,
                            currentPose: current, visibilityMask: mask)
    }

    func testOrientationNormalizesSafelyAndUsesShortestArc() throws {
        let normalized = try XCTUnwrap(SceneRenderOrientation(xyzw: [0, 0, 0, -9]))
        XCTAssertEqual(normalized.xyzw, [0, 0, 0, -1])
        XCTAssertNil(SceneRenderOrientation(xyzw: .zero))
        XCTAssertNil(SceneRenderOrientation(xyzw: [0, .infinity, 0, 1]))

        let halfway = try XCTUnwrap(orientation().interpolated(to: normalized, alpha: 0.5))
        XCTAssertGreaterThan(abs(simd_dot(halfway.xyzw, SIMD4<Float>(0, 0, 0, 1))), 0.999)
        XCTAssertEqual(try orientation().interpolated(to: normalized, alpha: 1), normalized)
        XCTAssertNil(try orientation().interpolated(to: normalized, alpha: .nan))
    }

    func testPoseInterpolationKeepsLargeWorldPositionInDoubleAndBoundsScale() throws {
        let start = try pose(world(1_000_000_000_000), orientation(), scale: [1, 2, 3])
        let end = try pose(world(1_000_000_000_002), orientation([0, 0, 1, 0]), scale: [3, 4, 5])
        let halfway = try XCTUnwrap(start.interpolated(to: end, alpha: 0.5))
        XCTAssertEqual(halfway.position.meters.x, 1_000_000_000_001)
        XCTAssertEqual(halfway.scale, [2, 3, 4])
        XCTAssertEqual(simd_length(halfway.orientation.xyzw), 1, accuracy: 0.000_01)
        XCTAssertNil(start.interpolated(to: end, alpha: 1.1))
        XCTAssertNil(SceneRenderPose(position: try world(), orientation: try orientation(), scale: [0, 1, 1]))

        let mirrored = try pose(world(), orientation(), scale: [-1, 1, 1])
        XCTAssertNil(start.interpolated(to: mirrored, alpha: 0.5),
                     "A sample at a singular zero scale must be rejected")

        let extremePosition = try XCTUnwrap(WorldPosition(meters: [Double.greatestFiniteMagnitude, 0, 0]))
        let extremePose = try pose(extremePosition)
        XCTAssertEqual(try XCTUnwrap(extremePose.interpolated(to: extremePose, alpha: 0.5)).position,
                       extremePosition)

        let distantStart = try pose(world(1e20))
        let nearerEnd = try pose(world(1))
        XCTAssertEqual(try XCTUnwrap(distantStart.interpolated(to: nearerEnd, alpha: 1)).position,
                       nearerEnd.position)
        let nearEndAlpha = Float(1).nextDown
        let nearEndPosition = try XCTUnwrap(distantStart.interpolated(to: nearerEnd, alpha: nearEndAlpha)).position
        XCTAssertTrue(nearEndPosition.meters.x.isFinite)
        XCTAssertGreaterThan(nearEndPosition.meters.x, nearerEnd.position.meters.x)
        XCTAssertEqual(try XCTUnwrap(cameraPose(world(1e20)).interpolated(to: cameraPose(world(1)), alpha: 1)).position,
                       try world(1))

        let maximumScale = try pose(world(), scale: [1_000_000, 1_000_000, 1_000_000])
        let minimumScale = try pose(world(), scale: [0.000_001, 0.000_001, 0.000_001])
        XCTAssertEqual(try XCTUnwrap(maximumScale.interpolated(to: minimumScale, alpha: 1)).scale,
                       minimumScale.scale)
        XCTAssertGreaterThan(try XCTUnwrap(maximumScale.interpolated(to: minimumScale, alpha: nearEndAlpha)).scale.x,
                             0)
    }

    func testProjectionAndViewValidateCameraAndPerViewOriginBudget() throws {
        XCTAssertNil(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi, aspectRatio: 1,
                                                 nearPlaneMeters: 0.1, farPlaneMeters: 10))
        XCTAssertNil(ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 0,
                                                 nearPlaneMeters: 0.1, farPlaneMeters: 10))
        XCTAssertNil(ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                 nearPlaneMeters: 10, farPlaneMeters: 10))

        let origin = try world(8_000_000_000_000)
        let movingView = try view(1, origin: origin,
                                  previous: world(8_000_000_000_000),
                                  current: world(8_000_000_000_002), mask: 0b01, maximumOffset: 4)
        XCTAssertEqual(movingView.localCameraPosition(at: 0.5), [1, 0, 0])
        XCTAssertNil(movingView.localCameraPosition(at: -0.1))
        XCTAssertNil(SceneRenderView(identifier: try identifier(2),
                                     previousCameraPose: try cameraPose(world(20)),
                                     currentCameraPose: try cameraPose(world(20)),
                                     projection: try projection(), worldOrigin: try world(),
                                     maximumAxisOffsetMeters: 2))
    }

    func testDirectionalKeyLightNormalizesAndStaysScopedToItsView() throws {
        let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [3, 4, 0],
                                                              linearColor: [0.8, 0.5, 0.2],
                                                              intensity: 12))
        XCTAssertEqual(light.directionTowardLight.x, 0.6, accuracy: 0.0001)
        XCTAssertEqual(light.directionTowardLight.y, 0.8, accuracy: 0.0001)
        XCTAssertEqual(light.directionTowardLight.z, 0, accuracy: 0.0001)
        XCTAssertNil(SceneRenderDirectionalLight(directionTowardLight: .zero,
                                                 linearColor: [1, 1, 1], intensity: 1))
        XCTAssertNil(SceneRenderDirectionalLight(directionTowardLight: [0, .infinity, 1],
                                                 linearColor: [1, 1, 1], intensity: 1))
        XCTAssertNil(SceneRenderDirectionalLight(directionTowardLight: [0, 1, 0],
                                                 linearColor: [1.01, 0, 0], intensity: 1))
        XCTAssertNil(SceneRenderDirectionalLight(directionTowardLight: [0, 1, 0],
                                                 linearColor: [1, 0, 0], intensity: 64.01))

        let origin = try world(4_000_000_000_000)
        let litView = try view(1, origin: origin, directionalLight: light)
        let unlitView = try view(2, origin: origin)
        let scene = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0.5,
                                                       views: [litView, unlitView], instances: [],
                                                       budget: try budget(views: 2, instances: 0)))
        XCTAssertEqual(scene.views[0].directionalLight, light)
        XCTAssertNil(scene.views[1].directionalLight)
        XCTAssertEqual(scene.logicalElementByteCount, 2 * MemoryLayout<SceneRenderView>.stride)
    }

    func testSnapshotSupportsMultipleViewsLayersAndInterpolatedInstances() throws {
        let origin = try world(1_000_000_000_000)
        let firstView = try view(1, origin: origin, mask: 0b01)
        let secondView = try view(2, origin: origin, mask: 0b10)
        let moving = try instance(100, entity: 5, mesh: 80,
                                  previous: pose(world(1_000_000_000_001)),
                                  current: pose(world(1_000_000_000_003)), mask: 0b01)
        let secondPart = try instance(101, entity: 5, mesh: 81,
                                      previous: pose(world(1_000_000_000_004)),
                                      current: pose(world(1_000_000_000_004)), mask: 0b11)
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 9, interpolationAlpha: 0.5,
                                                         views: [firstView, secondView],
                                                         instances: [moving, secondPart],
                                                         budget: budget()))

        XCTAssertEqual(snapshot.frameIdentifier, 9)
        XCTAssertEqual(snapshot.views.count, 2)
        XCTAssertEqual(snapshot.instances.count, 2)
        XCTAssertEqual(snapshot.logicalElementByteCount,
                       2 * MemoryLayout<SceneRenderView>.stride + 2 * MemoryLayout<SceneRenderInstance>.stride)
        XCTAssertEqual(moving.localPosition(in: firstView, at: snapshot.interpolationAlpha), [2, 0, 0])
        XCTAssertTrue(moving.isVisible(in: firstView))
        XCTAssertFalse(moving.isVisible(in: secondView))
        XCTAssertTrue(secondPart.isVisible(in: firstView))
        XCTAssertTrue(secondPart.isVisible(in: secondView))
    }

    func testSnapshotRejectsInvalidIdentifiersDuplicatesAndBudgetOverruns() throws {
        let origin = try world()
        let firstView = try view(1, origin: origin)
        let firstInstance = try instance(20, entity: 30, mesh: 40,
                                         previous: pose(origin), current: pose(origin))
        XCTAssertNil(SceneRenderIdentifier(rawValue: 0))
        XCTAssertNil(SceneRenderSnapshotBudget(maximumViews: 0, maximumInstances: 1, maximumLogicalBytes: 1024))
        XCTAssertNil(SceneRenderSnapshotBudget(maximumViews: 1,
                                                maximumInstances: SceneRenderSnapshotBudget.maximumInstanceCount + 1,
                                                maximumLogicalBytes: 1024))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0.5,
                                         views: [], instances: [], budget: try budget()))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: .infinity,
                                         views: [firstView], instances: [], budget: try budget()))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0.5,
                                         views: [firstView, firstView], instances: [], budget: try budget()))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0.5,
                                         views: [firstView], instances: [firstInstance, firstInstance],
                                         budget: try budget()))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0.5,
                                         views: [firstView], instances: [firstInstance, firstInstance],
                                         budget: try budget(instances: 1)))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0.5,
                                         views: [firstView], instances: [], budget: try budget(bytes: 1)))

        let singularInstance = try instance(21, entity: 30, mesh: 40,
                                            previous: pose(origin), current: pose(origin, scale: [-1, 1, 1]))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 2, interpolationAlpha: 0.5,
                                         views: [firstView], instances: [singularInstance], budget: try budget()))

        let maxScale = try pose(origin, scale: [1_000_000, 1_000_000, 1_000_000])
        let minScale = try pose(origin, scale: [0.000_001, 0.000_001, 0.000_001])
        let endpointInstance = try instance(22, entity: 30, mesh: 40,
                                            previous: maxScale, current: minScale)
        XCTAssertNotNil(RenderSceneSnapshot(frameIdentifier: 3, interpolationAlpha: 1,
                                            views: [firstView], instances: [endpointInstance], budget: try budget()))
    }

    func testDistantInstancesStayInSnapshotAndFailOnlyPerViewFloatConversion() throws {
        let origin = try world()
        let farView = try view(1, origin: origin, maximumOffset: 128)
        let farInstance = try instance(2, entity: 3, mesh: 4,
                                       previous: pose(world(1_000_000_000_000)),
                                       current: pose(world(1_000_000_000_000)))
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0,
                                                         views: [farView], instances: [farInstance],
                                                         budget: try budget()))
        XCTAssertEqual(snapshot.instances.count, 1)
        XCTAssertNil(farInstance.localPosition(in: farView, at: snapshot.interpolationAlpha))
    }
}
