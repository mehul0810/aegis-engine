import AegisAssets
@testable import AegisCore
import AegisPhysics
@testable import AegisPlatform
@testable import AegisMetal
import CryptoKit
import Dispatch
import Metal
import MetalFX
import simd
import XCTest

private final class WeakTargetSetReference {
    weak var value: SceneSnapshotRenderTargetSet?

    init(_ value: SceneSnapshotRenderTargetSet?) {
        self.value = value
    }
}

private final class WeakSceneSnapshotFrameReference {
    weak var value: SceneSnapshotFrame?

    init(_ value: SceneSnapshotFrame?) {
        self.value = value
    }
}

final class WeakSectorReference<Snapshot: AnyObject> {
    weak var value: Snapshot?

    init(_ snapshot: Snapshot?) {
        value = snapshot
    }
}

final class SectorCollisionFixture: Sendable {
    let world: PhysicsWorld
    let probe: PhysicsBody
    let obstacle: PhysicsBody
    private let retired: XCTestExpectation?

    init(origin: WorldPosition, blocked: Bool, retired: XCTestExpectation?) throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let probePosition = try XCTUnwrap(origin.offset(by: [-2, 0, 0]))
        let localProbe = try XCTUnwrap(probePosition.relative(to: origin, maximumAxisOffsetMeters: 4))
        probe = try world.createBox(position: localProbe, halfExtent: [0.5, 0.5, 0.5], motion: .kinematic)
        obstacle = try world.createBox(position: [0, blocked ? 0 : 2, 0],
                                       halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        self.world = world
        self.retired = retired
    }

    deinit { retired?.fulfill() }
}

private typealias QueryGeneration = WorldSectorGeneration<SceneMesh, SectorCollisionFixture, WalkabilityTile>
private typealias QueryStream = WorldSectorStream<UInt64, QueryGeneration>
private typealias QueryActivation = WorldSectorActivation<SceneMesh, SectorCollisionFixture, WalkabilityTile>

private actor SectorQueryLoader {
    enum Failure: Error, Equatable { case unavailable }

    private var attemptedReplacement = false
    private var released = false
    private var preparation: CheckedContinuation<Void, Never>?

    func load(_ request: QueryStream.Request, openMesh: SceneMesh, blockedMesh: SceneMesh,
              retryPrepared: XCTestExpectation, originalRetired: XCTestExpectation) async throws -> QueryGeneration {
        let blocked = request.generationID == 2
        if blocked && !attemptedReplacement {
            attemptedReplacement = true
            throw Failure.unavailable
        }
        let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: [-3, -1, -4], maximum: [3, 3, 1]))
        let manifest = try WorldSectorManifest(sectorID: request.id, generationID: request.generationID,
                                               origin: request.origin, localBounds: bounds,
                                               residentBytes: request.residentBytes)
        let collision = try SectorCollisionFixture(origin: request.origin, blocked: blocked,
                                                   retired: blocked ? nil : originalRetired)
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: 1, walkable: [true, !blocked, true]))
        let generation = try QueryGeneration(
            manifest: manifest, render: .init(manifest: manifest, payload: blocked ? blockedMesh : openMesh),
            collision: .init(manifest: manifest, payload: collision),
            walkability: .init(manifest: manifest, payload: tile)
        )
        if blocked && !released {
            await withCheckedContinuation { continuation in
                preparation = continuation
                retryPrepared.fulfill()
            }
        }
        return generation
    }

    func release() {
        released = true
        preparation?.resume()
        preparation = nil
    }
}

final class SceneSnapshotRendererTests: XCTestCase, @unchecked Sendable {
    func testTargetResidencyBudgetTracksConcurrentReservationsAndPeak() throws {
        let budget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 100)
        var first: SceneSnapshotRenderTargetResidencyBudget.Reservation? = try budget.reserve(70)
        var second: SceneSnapshotRenderTargetResidencyBudget.Reservation? = try budget.reserve(30)

        XCTAssertNotNil(second)
        XCTAssertEqual(budget.reservedByteCount, 100)
        XCTAssertEqual(budget.peakReservedByteCount, 100)
        XCTAssertThrowsError(try budget.reserve(1)) {
            XCTAssertEqual($0 as? SceneSnapshotRenderTargetError, .residencyBudgetExceeded(limit: 100))
        }
        XCTAssertThrowsError(try first?.resize(to: 71)) {
            XCTAssertEqual($0 as? SceneSnapshotRenderTargetError, .residencyBudgetExceeded(limit: 100))
        }
        try first?.resize(to: 60)
        XCTAssertEqual(budget.reservedByteCount, 90)
        second = nil
        XCTAssertEqual(budget.reservedByteCount, 60)
        first = nil
        XCTAssertEqual(budget.reservedByteCount, 0)
        XCTAssertEqual(budget.peakReservedByteCount, 100)
    }

    func testTargetResidencyBudgetRejectsInvalidLimitsAndAccountsForZeroLimit() throws {
        XCTAssertThrowsError(try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: -1)) {
            XCTAssertEqual($0 as? SceneSnapshotRenderTargetError, .invalidResidencyBudget)
        }
        XCTAssertThrowsError(try SceneSnapshotRenderTargetResidencyBudget(
            maximumByteCount: SceneSnapshotRenderTargetResidencyBudget.maximumBytes + 1
        )) {
            XCTAssertEqual($0 as? SceneSnapshotRenderTargetError, .invalidResidencyBudget)
        }
        let budget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 0)
        XCTAssertThrowsError(try budget.reserve(1)) {
            XCTAssertEqual($0 as? SceneSnapshotRenderTargetError, .residencyBudgetExceeded(limit: 0))
        }
        XCTAssertEqual(budget.reservedByteCount, 0)
    }

    func testSnapshotTargetResizeRetryGateRetriesAfterBackoffAndResetsAfterSuccess() {
        var gate = SnapshotTargetResizeRetryGate()

        XCTAssertTrue(gate.shouldAttempt(width: 1280, height: 800, now: 10))
        gate.recordFailure(width: 1280, height: 800, now: 10)
        XCTAssertFalse(gate.shouldAttempt(width: 1280, height: 800, now: 10))
        XCTAssertFalse(gate.shouldAttempt(width: 1280, height: 800, now: 10.999))
        XCTAssertTrue(gate.shouldAttempt(width: 1280, height: 800, now: 11))

        gate.recordSuccess()
        XCTAssertTrue(gate.shouldAttempt(width: 1280, height: 800, now: 11))
    }

    func testSnapshotTargetResizeTimingRestartsAfterBtoAtoBDuringRetryBackoff() {
        var retryGate = SnapshotTargetResizeRetryGate()
        var timing = SnapshotTargetResizeTiming()
        timing.begin(width: 1600, height: 900, at: 1)
        retryGate.recordFailure(width: 1600, height: 900, now: 1)
        timing.clear() // Returning to target A cancels the pending resize to B.
        timing.begin(width: 1600, height: 900, at: 1.2) // B returns before its retry is allowed.

        XCTAssertFalse(retryGate.shouldAttempt(width: 1600, height: 900, now: 1.2))
        XCTAssertTrue(retryGate.shouldAttempt(width: 1600, height: 900, now: 2))
        XCTAssertEqual(timing.elapsedMilliseconds(width: 1600, height: 900, at: 2, fallback: 1.2), 800)
    }

    func testSubmissionPlanSelectsLayersInterpolatesAndGroupsResolvedMeshes() throws {
        let snapshot = makeSnapshot(
            views: [makeView(1, mask: 3), makeView(2, mask: 2)],
            instances: [
                makeInstance(12, mesh: 7, x: 1, mask: 2),
                makeInstance(11, mesh: 2, x: -1, mask: 1),
                makeInstance(10, mesh: 7, previousX: 0, currentX: 2, mask: 1)
            ]
        )
        let resolved: Set<SceneRenderIdentifier> = [identifier(2), identifier(7)]

        let firstLayer = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
            resolvedMeshIdentifiers: resolved, submeshCounts: [identifier(2): 1, identifier(7): 1],
            maximumInstances: 8, maximumDrawCalls: 16
        )
        XCTAssertEqual(firstLayer.instances.count, 2)
        XCTAssertEqual(firstLayer.instances.map(\.origin.x), [-1, 0.5])
        XCTAssertEqual(firstLayer.groups, [
            SceneSnapshotMeshGroup(meshIdentifier: identifier(2), instanceRange: 0..<1),
            SceneSnapshotMeshGroup(meshIdentifier: identifier(7), instanceRange: 1..<2)
        ])

        let secondView = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(2), layerMask: 2,
            resolvedMeshIdentifiers: resolved, submeshCounts: [identifier(2): 1, identifier(7): 1],
            maximumInstances: 8, maximumDrawCalls: 16
        )
        XCTAssertEqual(secondView.instances.map(\.origin.x), [1])
        XCTAssertEqual(secondView.groups.map(\.meshIdentifier), [identifier(7)])

        let hiddenByLayer = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(2), layerMask: 1,
            resolvedMeshIdentifiers: resolved, submeshCounts: [identifier(2): 1, identifier(7): 1],
            maximumInstances: 8, maximumDrawCalls: 16
        )
        XCTAssertTrue(hiddenByLayer.instances.isEmpty)
        XCTAssertTrue(hiddenByLayer.groups.isEmpty)
    }

    func testSubmissionPlanRejectsUnresolvedVisibleMeshAndInstanceOverBudget() throws {
        let instance = makeInstance(10, mesh: 9, x: 0, mask: 1)
        let snapshot = makeSnapshot(views: [makeView(1, mask: 1)], instances: [instance])

        XCTAssertThrowsError(try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: .max,
            resolvedMeshIdentifiers: [], submeshCounts: [:], maximumInstances: 4, maximumDrawCalls: 4
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .unresolvedMesh(9))
        }

        XCTAssertThrowsError(try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: .max,
            resolvedMeshIdentifiers: [identifier(9)], submeshCounts: [identifier(9): 1],
            maximumInstances: 0, maximumDrawCalls: 4
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .tooManyInstances(actual: 1, limit: 0))
        }
    }

    func testReusableCameraIndexMatchesScanAcrossMotionAndRejectsStaleBounds() throws {
        let renderer = SceneSnapshotRendererIdentity()
        let view = makeView(1)
        let mesh = identifier(9)
        var instances: [SceneRenderInstance] = []
        for i in 0..<24 {
            let mask: UInt64 = i.isMultiple(of: 3) ? 2 : 1
            let x = Double(i * 2 - 12)
            instances.append(makeInstance(UInt64(i + 10), mesh: 9, x: x, mask: mask, scale: [-1, 1, 1]))
        }
        let source = makeSnapshot(views: [view], instances: instances)
        let index = try XCTUnwrap(SceneSnapshotCameraIndex(snapshot: source, view: view, renderer: renderer,
                                                          meshBoundingRadii: [mesh: 0.5], lodGroups: [:]))
        XCTAssertGreaterThan(index.logicalByteCount, 0)
        XCTAssertFalse(index.matches(source, view: view, renderer: SceneSnapshotRendererIdentity()))
        XCTAssertFalse(index.matches(source, view: makeView(1, maximumAxisOffsetMeters: 10), renderer: renderer))
        XCTAssertFalse(index.matches(source, view: makeView(1, origin: WorldPosition(meters: [2, 0, 0])!),
                                     renderer: renderer))
        let changedAlpha = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 42, interpolationAlpha: 0.5,
            views: [view], instances: instances,
            budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 32, maximumLogicalBytes: 65_536)!))
        XCTAssertFalse(index.matches(changedAlpha, view: view, renderer: renderer))
        var moved = instances
        moved[0] = makeInstance(10, mesh: 9, x: 0, mask: 1)
        for cameraX in [0.0, 8, 16] {
            let camera = makeView(1, cameraX: cameraX)
            for (set, matches) in [(instances, true), (moved, false)] {
                let snapshot = makeSnapshot(views: [camera], instances: set)
                XCTAssertEqual(index.matches(snapshot, view: camera, renderer: renderer), matches)
                func plan(_ index: SceneSnapshotCameraIndex?) throws -> SceneSnapshotSubmissionPlan {
                    try SceneSnapshotSubmissionPlan.compile(
                        snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                        resolvedMeshIdentifiers: [mesh], submeshCounts: [mesh: 1],
                        maximumInstances: 32, maximumDrawCalls: 4, meshBoundingRadii: [mesh: 0.5],
                        cameraFrustumCullingEnabled: true, cameraIndex: index, rendererIdentity: renderer)
                }
                let scanned = try plan(nil), indexed = try plan(index)
                XCTAssertFalse(scanned.usedCameraIndex)
                XCTAssertEqual(indexed.usedCameraIndex, matches)
                XCTAssertFalse(scanned.instances.isEmpty)
                XCTAssertEqual(scanned.instances, indexed.instances)
                XCTAssertEqual(scanned.groups, indexed.groups)
            }
        }
        XCTAssertNil(SceneSnapshotCameraIndex(snapshot: source, view: view, renderer: renderer,
                                              meshBoundingRadii: [:], lodGroups: [:]))
    }

    func testSubmissionPlanOptInFrustumCullingKeepsIntersectingSpheresAndDropsOutsideMeshes() throws {
        let view = makeView(1)
        let mesh = identifier(9)
        let instances = [
            makeInstance(10, mesh: 9, x: 0, mask: 1),
            makeInstance(11, mesh: 9, x: 3, mask: 1), // sphere overlaps the right clip plane
            makeInstance(12, mesh: 9, x: 4, mask: 1), // sphere lies outside the right clip plane
            makeInstance(13, mesh: 9, x: 100, mask: 0) // hidden layers are still excluded first
        ]
        let snapshot = makeSnapshot(views: [view], instances: instances)
        let resolved: Set<SceneRenderIdentifier> = [mesh]
        let unculled = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
            resolvedMeshIdentifiers: resolved, submeshCounts: [mesh: 1],
            maximumInstances: 8, maximumDrawCalls: 8
        )
        XCTAssertThrowsError(try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
            resolvedMeshIdentifiers: resolved, submeshCounts: [mesh: 1],
            maximumInstances: 8, maximumDrawCalls: 8,
            cameraFrustumCullingEnabled: true
        )) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidFrustumCullingBounds)
        }
        let culled = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
            resolvedMeshIdentifiers: resolved, submeshCounts: [mesh: 1],
            maximumInstances: 8, maximumDrawCalls: 8,
            meshBoundingRadii: [mesh: 0.5], cameraFrustumCullingEnabled: true
        )

        XCTAssertEqual(unculled.instances.count, 3)
        XCTAssertEqual(culled.instances.count, 2)
        XCTAssertEqual(culled.instances.map(\.origin.x), [0, 3])
        XCTAssertEqual(culled.groups, [SceneSnapshotMeshGroup(meshIdentifier: mesh, instanceRange: 0..<2)])
    }

    func testFrustumKeepsBoundsWhenLargeFloatProjectionTermsCancel() {
        let scale = Float(1).nextUp
        let x: Float = 100_000_000
        let y = scale * x
        // A rounded Float product minus y is zero. Evaluating the same plane
        // in Double puts the point outside, even with a small support radius.
        XCTAssertGreaterThan(Double(scale) * Double(x) - Double(y), 1.5)
        let frustum = SceneSnapshotCameraFrustum(viewProjection: simd_float4x4(columns: (
            [scale, 0, 0, 0], [-1, 0, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]
        )))
        XCTAssertTrue(frustum.intersectsSphere(center: [x, y, 0.5], radiusMeters: 0.1))
        XCTAssertTrue(frustum.intersectsAABB(center: [Double(x), Double(y), 0.5],
                                             halfExtent: .init(repeating: 0.1)))
        XCTAssertFalse(frustum.intersectsSphere(center: [x, y + 1024, 0.5], radiusMeters: 0.1))
    }

    func testCameraFrustumUsesAllMetalClipPlanesAndFailsOpenForNonfiniteSphereData() throws {
        let view = makeView(1)
        let camera = try XCTUnwrap(SceneSnapshotCameraMath.uniform(for: view, alpha: 1))
        let frustum = SceneSnapshotCameraFrustum(viewProjection: camera.viewProjection)

        XCTAssertTrue(frustum.intersectsSphere(center: [0, 0, -5], radiusMeters: 0.2))
        XCTAssertTrue(frustum.intersectsSphere(center: [3, 0, -5], radiusMeters: 0.2))
        XCTAssertFalse(frustum.intersectsSphere(center: [4, 0, -5], radiusMeters: 0.2))
        XCTAssertFalse(frustum.intersectsSphere(center: [-4, 0, -5], radiusMeters: 0.2))
        XCTAssertFalse(frustum.intersectsSphere(center: [0, 4, -5], radiusMeters: 0.2))
        XCTAssertFalse(frustum.intersectsSphere(center: [0, -4, -5], radiusMeters: 0.2))
        XCTAssertTrue(frustum.intersectsSphere(center: [0, 0, -0.05], radiusMeters: 0.1))
        XCTAssertFalse(frustum.intersectsSphere(center: [0, 0, -0.05], radiusMeters: 0.01))
        XCTAssertTrue(frustum.intersectsSphere(center: [0, 0, -99.9], radiusMeters: 0.2))
        XCTAssertFalse(frustum.intersectsSphere(center: [0, 0, -101], radiusMeters: 0.2))
        XCTAssertTrue(frustum.intersectsSphere(center: [Float.infinity, 0, -5], radiusMeters: 0.2))
        XCTAssertTrue(frustum.intersectsSphere(center: [0, 0, -5], radiusMeters: .infinity))
    }

    func testSubmissionPlanBoundsDrawCallsBeforeEncoding() throws {
        let snapshot = makeSnapshot(views: [makeView(1, mask: 1)],
                                    instances: [makeInstance(10, mesh: 9, x: 0, mask: 1)])
        XCTAssertThrowsError(try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: .max,
            resolvedMeshIdentifiers: [identifier(9)], submeshCounts: [identifier(9): 3],
            maximumInstances: 4, maximumDrawCalls: 2
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .tooManyDrawCalls(actual: 3, limit: 2))
        }
    }

    func testSubmissionPlanUsesCameraOrientationAsCameraToWorldRotation() throws {
        let halfTurn = Float.pi / 4
        let orientation = SceneRenderOrientation(xyzw: [0, sin(halfTurn), 0, cos(halfTurn)])!
        let snapshot = makeSnapshot(views: [makeView(1, orientation: orientation)], instances: [])
        let plan = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: .max,
            resolvedMeshIdentifiers: [], submeshCounts: [:], maximumInstances: 0, maximumDrawCalls: 0
        )

        let forward = SceneSnapshotCameraMath.rotate([0, 0, -1], by: orientation.xyzw)
        XCTAssertEqual(forward.x, -1, accuracy: 0.0001)
        XCTAssertEqual(forward.y, 0, accuracy: 0.0001)
        XCTAssertEqual(forward.z, 0, accuracy: 0.0001)
        XCTAssertTrue(plan.camera.viewProjection.columns.0.x.isFinite)
        let clip = plan.camera.viewProjection * SIMD4<Float>(-5, 0, 0, 1)
        XCTAssertEqual(clip.x, 0, accuracy: 0.0001)
        XCTAssertEqual(clip.y, 0, accuracy: 0.0001)
        XCTAssertEqual(clip.w, 5, accuracy: 0.0001)
        XCTAssertEqual(MemoryLayout<SceneSnapshotInstanceUniform>.stride, 48)
    }

    func testSubmissionPlanSelectsLODFromDistanceViewportAndVerticalFOV() throws {
        let group = try XCTUnwrap(makeLODGroup(full: 7, coarse: 8, error: 1))
        let config = SceneSnapshotLODGroupConfiguration(levels: group.levels,
                                                        conservativeRadiusMeters: 1.5)
        let lodGroups = [identifier(7): config]
        let resolved: Set<SceneRenderIdentifier> = [identifier(7), identifier(8)]
        let submeshes = [identifier(7): 1, identifier(8): 1]

        let nearSnapshot = makeSnapshot(views: [makeView(1)],
                                        instances: [makeInstance(10, mesh: 7, x: 0, mask: 1)])
        let farSnapshot = makeSnapshot(views: [makeView(1)],
                                       instances: [makeInstance(10, mesh: 7, x: 0, mask: 1, z: -50)])
        let near = try compile(nearSnapshot, resolved: resolved, submeshes: submeshes,
                               lodGroups: lodGroups, maximumError: 8, viewportHeight: 128)
        let far = try compile(farSnapshot, resolved: resolved, submeshes: submeshes,
                              lodGroups: lodGroups, maximumError: 8, viewportHeight: 128)
        XCTAssertEqual(near.groups.map(\.meshIdentifier), [identifier(7)])
        XCTAssertEqual(far.groups.map(\.meshIdentifier), [identifier(8)])

        let shortViewport = try compile(nearSnapshot, resolved: resolved, submeshes: submeshes,
                                        lodGroups: lodGroups, maximumError: 13, viewportHeight: 32)
        XCTAssertEqual(shortViewport.groups.map(\.meshIdentifier), [identifier(8)])

        let wideFOVSnapshot = makeSnapshot(views: [makeView(1, verticalFieldOfViewRadians: 2.6)],
                                           instances: [makeInstance(10, mesh: 7, x: 0, mask: 1)])
        let wideFOV = try compile(wideFOVSnapshot, resolved: resolved, submeshes: submeshes,
                                  lodGroups: lodGroups, maximumError: 8, viewportHeight: 128)
        XCTAssertEqual(wideFOV.groups.map(\.meshIdentifier), [identifier(8)])

        let nearPlaneSnapshot = makeSnapshot(views: [makeView(1, nearPlaneMeters: 4)],
                                             instances: [makeInstance(10, mesh: 7, x: 0, mask: 1)])
        let nearPlane = try compile(nearPlaneSnapshot, resolved: resolved, submeshes: submeshes,
                                    lodGroups: lodGroups, maximumError: 64, viewportHeight: 128)
        XCTAssertEqual(nearPlane.groups.map(\.meshIdentifier), [identifier(7)])
    }

    func testSubmissionPlanBoundsOffAxisDepthErrorConservatively() throws {
        let group = try XCTUnwrap(makeLODGroup(full: 7, coarse: 8, error: 0.5))
        let config = SceneSnapshotLODGroupConfiguration(levels: group.levels,
                                                        conservativeRadiusMeters: 0.5)
        let snapshot = makeSnapshot(views: [makeView(1, aspectRatio: 2)], instances: [
            makeInstance(10, mesh: 7, x: 5.5, mask: 1, z: -5)
        ])
        let resolved: Set<SceneRenderIdentifier> = [identifier(7), identifier(8)]
        let submeshes = [identifier(7): 1, identifier(8): 1]
        let focalPixels = 128 / (2 * tan(Double.pi / 6))
        let actualDepthDisplacement = focalPixels * 5.5 / 4.5 - focalPixels * 5.5 / 5
        XCTAssertGreaterThan(actualDepthDisplacement, 13)

        let belowActualError = try compile(snapshot, resolved: resolved, submeshes: submeshes,
                                           lodGroups: [identifier(7): config], maximumError: 13,
                                           viewportWidth: 256, viewportHeight: 128)
        XCTAssertEqual(belowActualError.groups.map(\.meshIdentifier), [identifier(7)])

        let aboveConservativeBound = try compile(snapshot, resolved: resolved, submeshes: submeshes,
                                                 lodGroups: [identifier(7): config], maximumError: 25,
                                                 viewportWidth: 256, viewportHeight: 128)
        XCTAssertEqual(aboveConservativeBound.groups.map(\.meshIdentifier), [identifier(8)])
    }

    func testSubmissionPlanFallsBackWhenLargeLocalCoordinatesExceedFloatPrecision() throws {
        let group = try XCTUnwrap(makeLODGroup(full: 7, coarse: 8, error: 0.5))
        let config = SceneSnapshotLODGroupConfiguration(levels: group.levels,
                                                        conservativeRadiusMeters: 6.5)
        let largeCoordinate = 100_000_000.0
        let snapshot = makeSnapshot(
            views: [makeView(1, cameraX: largeCoordinate, maximumAxisOffsetMeters: 200_000_000)],
            instances: [makeInstance(10, mesh: 7, x: largeCoordinate, mask: 1, z: -90)]
        )
        let plan = try compile(snapshot, resolved: [identifier(7), identifier(8)],
                               submeshes: [identifier(7): 1, identifier(8): 1],
                               lodGroups: [identifier(7): config], maximumError: 1,
                               viewportWidth: 128, viewportHeight: 128)
        XCTAssertEqual(plan.groups.map(\.meshIdentifier), [identifier(7)])
    }

    func testSubmissionPlanUsesLargestScaleAxisAndDefaultsToFullDetail() throws {
        let group = try XCTUnwrap(makeLODGroup(full: 7, coarse: 8, error: 0.25))
        let config = SceneSnapshotLODGroupConfiguration(levels: group.levels,
                                                        conservativeRadiusMeters: 0.5)
        let snapshot = makeSnapshot(views: [makeView(1)], instances: [
            makeInstance(10, mesh: 7, x: 0, mask: 1, scale: [1, 4, 1])
        ])
        let resolved: Set<SceneRenderIdentifier> = [identifier(7), identifier(8)]
        let submeshes = [identifier(7): 1, identifier(8): 1]

        let scaled = try compile(snapshot, resolved: resolved, submeshes: submeshes,
                                 lodGroups: [identifier(7): config], maximumError: 8,
                                 viewportHeight: 128)
        XCTAssertEqual(scaled.groups.map(\.meshIdentifier), [identifier(7)])

        let defaultFullDetail = try compile(snapshot, resolved: resolved, submeshes: submeshes,
                                            lodGroups: [identifier(7): config], maximumError: nil,
                                            viewportHeight: 128)
        XCTAssertEqual(defaultFullDetail.groups.map(\.meshIdentifier), [identifier(7)])

        let zeroError = try compile(snapshot, resolved: resolved, submeshes: submeshes,
                                    lodGroups: [identifier(7): config], maximumError: 0,
                                    viewportHeight: 128)
        XCTAssertEqual(zeroError.groups.map(\.meshIdentifier), [identifier(7)])
    }

    func testSubmissionPlanRejectsInvalidLODErrorPolicy() {
        let snapshot = makeSnapshot(views: [makeView(1)], instances: [])
        for error in [-0.1, Float.nan, Float.infinity, 64.1] {
            XCTAssertThrowsError(try compile(snapshot, resolved: [], submeshes: [:],
                                             lodGroups: [:], maximumError: error, viewportHeight: 128)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidLODPolicy)
            }
        }
        XCTAssertThrowsError(try compile(snapshot, resolved: [], submeshes: [:],
                                         lodGroups: [:], maximumError: nil, viewportHeight: 0)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidLODPolicy)
        }
        XCTAssertThrowsError(try compile(snapshot, resolved: [], submeshes: [:],
                                         lodGroups: [:], maximumError: nil,
                                         viewportWidth: 0, viewportHeight: 128)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidLODPolicy)
        }
    }

    func testLODGroupRequiresFullDetailBaseAndStrictlyIncreasingUniqueLevels() {
        let full = SceneRenderLODLevel(meshIdentifier: identifier(7), geometricErrorMeters: 0)!
        let coarse = SceneRenderLODLevel(meshIdentifier: identifier(8), geometricErrorMeters: 1)!
        let sameError = SceneRenderLODLevel(meshIdentifier: identifier(9), geometricErrorMeters: 1)!
        XCTAssertNotNil(SceneRenderLODGroup(identifier: identifier(7), levels: [full, coarse]))
        XCTAssertNil(SceneRenderLODGroup(identifier: identifier(8), levels: [full, coarse]))
        XCTAssertNil(SceneRenderLODGroup(identifier: identifier(7), levels: [coarse, full]))
        XCTAssertNil(SceneRenderLODGroup(identifier: identifier(7), levels: [full, coarse, sameError]))
        XCTAssertNil(SceneRenderLODLevel(meshIdentifier: identifier(8), geometricErrorMeters: .infinity))
    }

    func testLODResolverChecksRegisteredMeshesAndBounds() throws {
        let group = try XCTUnwrap(makeLODGroup(full: 7, coarse: 8, error: 1))
        let resolved = try SceneSnapshotLODGroupConfiguration.resolve(
            [group], meshBounds: [identifier(7): 0.5, identifier(8): 2]
        )
        XCTAssertEqual(resolved[identifier(7)]?.levels, group.levels)
        XCTAssertEqual(resolved[identifier(7)]?.conservativeRadiusMeters, 2)

        for meshBounds in [[identifier(7): 0.5], [identifier(7): .infinity, identifier(8): 1]] {
            XCTAssertThrowsError(try SceneSnapshotLODGroupConfiguration.resolve([group], meshBounds: meshBounds)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidLODConfiguration)
            }
        }
        XCTAssertThrowsError(try SceneSnapshotLODGroupConfiguration.resolve(
            [group, group], meshBounds: [identifier(7): 0.5, identifier(8): 1]
        )) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidLODConfiguration)
        }
    }

    func testLODResolverRejectsTooManyGroupsBeforeResolvingTheirMeshes() throws {
        let group = try XCTUnwrap(makeLODGroup(full: 7, coarse: 8, error: 1))
        let excessiveGroups = Array(repeating: group, count: SceneRenderLODGroup.maximumGroupCount + 1)
        XCTAssertThrowsError(try SceneSnapshotLODGroupConfiguration.resolve(excessiveGroups, meshBounds: [:])) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidLODConfiguration)
        }
    }

    func testCameraUniformCarriesTheSelectedViewsDirectionalLight() throws {
        let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0, 2, 0],
                                                              linearColor: [0.2, 0.4, 0.8],
                                                              intensity: 5))
        let view = makeView(1, directionalLight: light)
        let uniform = try XCTUnwrap(SceneSnapshotCameraMath.uniform(for: view, alpha: 0.5))

        XCTAssertEqual(uniform.directionalLightDirection, [0, 1, 0, 1])
        XCTAssertEqual(uniform.directionalLightColorIntensity, [0.2, 0.4, 0.8, 5])

        let defaultUniform = try XCTUnwrap(SceneSnapshotCameraMath.uniform(for: makeView(2), alpha: 0.5))
        XCTAssertEqual(defaultUniform.directionalLightDirection, .zero)
        XCTAssertEqual(defaultUniform.directionalLightColorIntensity, .zero)
    }

    func testDominantPixelCheckHandlesFullRangeChannelValues() {
        let brightRed: [UInt8] = [0, 0, 255, 255, 0, 0, 0, 255,
                                  0, 0, 0, 255, 0, 0, 0, 255]
        XCTAssertEqual(countDominant(brightRed, size: 2, channel: 2, leftHalf: true), 1)
    }

    func testFrameSlotPoolReturnsTheReleasedSlotAfterOutOfOrderCompletion() throws {
        let pool = SceneSnapshotFrameSlotPool(count: 3)
        let first = try XCTUnwrap(pool.acquire())
        let second = try XCTUnwrap(pool.acquire())
        let third = try XCTUnwrap(pool.acquire())
        XCTAssertEqual([first, second, third], [0, 1, 2])
        XCTAssertNil(pool.acquire())

        pool.release(second)
        let reused = try XCTUnwrap(pool.acquire())
        XCTAssertEqual(reused, second)
        XCTAssertNil(pool.acquire())

        pool.release(reused)
        pool.release(first)
        pool.release(third)
        XCTAssertEqual(Set([pool.acquire(), pool.acquire(), pool.acquire()].compactMap { $0 }), [0, 1, 2])
        XCTAssertNil(pool.acquire())
    }

    func testFrameRetirementWaitsForCleanupBeforeUnblockingWaiters() {
        let barrier = SceneSnapshotFrameRetirementBarrier()
        let cleanupStarted = DispatchSemaphore(value: 0)
        let allowCleanupToFinish = DispatchSemaphore(value: 0)
        let waiterFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            barrier.finish(after: {
                cleanupStarted.signal()
                _ = allowCleanupToFinish.wait(timeout: .now() + 2)
            })
        }
        XCTAssertEqual(cleanupStarted.wait(timeout: .now() + 2), .success)

        DispatchQueue.global().async {
            barrier.waitUntilRetired()
            waiterFinished.signal()
        }
        XCTAssertEqual(waiterFinished.wait(timeout: .now() + 0.05), .timedOut)

        allowCleanupToFinish.signal()
        XCTAssertEqual(waiterFinished.wait(timeout: .now() + 2), .success)
    }

    func testRequiredArtifactDoesNotReportMissingSourceOrCompileFallback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let mesh = SceneRenderMesh(identifier: identifier(70), mesh: makeQuad(color: [1, 0, 0]))
        // The engine source bundle has valid source but no packaged artifact.
        let bundle = try MetalShaderResources.require()
        XCTAssertThrowsError(try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb, meshes: [mesh], requiredShaderLibraryBundle: bundle
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .resourceAllocation)
        }
        _ = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: [mesh])
    }

    func testAdaptiveOverlapBoundsRetirementAndCutFeedback() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let event = device.makeSharedEvent(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device)
        else { throw XCTSkip("Metal shared events and spatial scaling required") }
        defer { if event.signaledValue < 1 { event.signaledValue = 1 } }
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
            meshes: [SceneRenderMesh(identifier: identifier(3), mesh: makeQuad(color: [1, 0, 0]))])
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 16 << 20, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 16 << 20, maximumTotalLogicalBytes: 16 << 20, maximumLiveLeaseCount: 16)))
        let snapshot = makeSnapshot(views: [makeView(1)], instances: [makeInstance(2, mesh: 3, x: 0, mask: 1)])
        let outputs = try [256, 256, 128, 128].map { size in
            try XCTUnwrap(makeTarget(device: device, format: ToneMapPass.outputFormat, size: size))
        }
        for capacity in [0, 4, Int.max] {
            XCTAssertThrowsError(try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
                budgetMilliseconds: 1, maximumFramesInFlight: capacity))
        }
        let view = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
            budgetMilliseconds: 0.000001, maximumFramesInFlight: 3)
        func encode(_ frame: SceneSnapshotFrame, _ index: Int) throws -> AdaptiveSceneResolution.Decision {
            try view.encode(snapshot: snapshot, viewIdentifier: identifier(1), output: outputs[index], frame: frame)
        }
        func busy(_ index: Int) throws {
            let unused = try renderer.beginFrame()
            XCTAssertThrowsError(try encode(unused, index)) {
                XCTAssertEqual($0 as? AdaptiveSceneResolution.Failure, .busy)
            }
        }
        let first = try renderer.beginFrame()
        try first.wait(for: event, value: 1)
        XCTAssertNil(try encode(first, 0).previousGPUTimeMS)
        try busy(1) // unsubmitted predecessor
        try first.submit()
        try busy(0) // still writing this output
        let second = try renderer.beginFrame()
        try second.wait(for: event, value: 1)
        XCTAssertNil(try encode(second, 1).previousGPUTimeMS)
        try second.submit()
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 6)
        // Leave room for only part of a replacement generation.
        let charge = try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: 1, estimatedByteCount: 1))
        let pressure = try (0..<6).map { _ in try ledger.admit(charge, to: .resident) }
        let third = try renderer.beginFrame()
        try third.wait(for: event, value: 1)
        XCTAssertThrowsError(try encode(third, 2)) { XCTAssertTrue($0 is ResourceResidencyBudgetError) }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 12)
        for lease in pressure { XCTAssertTrue(ledger.release(lease)) }
        XCTAssertNil(try encode(third, 2).previousGPUTimeMS)
        try third.submit()
        try busy(3) // all slots occupied, including two old-size submissions
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 10)
        event.signaledValue = 1
        for frame in [first, second, third] {
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
        }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 6)
        // Only the third completion belongs to the current size.
        for sample in 1...4 {
            let frame = try renderer.beginFrame()
            let decision = try encode(frame, 2)
            XCTAssertNotNil(decision.previousGPUTimeMS)
            XCTAssertEqual(decision.mode, sample == 4 ? .spatial : .native)
            try frame.submit()
            try frame.waitUntilCompleted()
        }

        // Hold the new camera's first frame until the previous camera completes.
        defer { event.signaledValue = 3 }
        let old = try renderer.beginFrame()
        try old.wait(for: event, value: 2)
        _ = try encode(old, 2)
        try old.submit()
        let cut = try renderer.beginFrame()
        try cut.wait(for: event, value: 3)
        _ = try view.encode(snapshot: snapshot, viewIdentifier: identifier(1), output: outputs[3],
                            frame: cut, reset: true)
        try cut.submit()
        event.signaledValue = 2
        try old.waitUntilCompleted()
        XCTAssertEqual(old.status, .completed)
        XCTAssertGreaterThan(old.gpuStartTime, 0)
        XCTAssertGreaterThan(old.gpuEndTime, old.gpuStartTime)
        let after = try renderer.beginFrame()
        XCTAssertNil(try encode(after, 2).previousGPUTimeMS)
        try after.submit()
        event.signaledValue = 3
        try cut.waitUntilCompleted()
        try after.waitUntilCompleted()
        XCTAssertEqual(after.status, .completed)
    }

    func testAdaptiveTargetsFollowSubmissionAndDroppedFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let event = device.makeSharedEvent()
        else { throw XCTSkip("Metal shared events unavailable") }
        defer { event.signaledValue = 1 }
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
            meshes: [SceneRenderMesh(identifier: identifier(3), mesh: makeQuad(color: [1, 0, 0]))])
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 1 << 20, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 1 << 20, maximumTotalLogicalBytes: 1 << 20, maximumLiveLeaseCount: 4)))
        let snapshot = makeSnapshot(views: [makeView(1)], instances: [makeInstance(2, mesh: 3, x: 0, mask: 1)])
        let target = try XCTUnwrap(makeTarget(device: device, format: ToneMapPass.outputFormat, size: 64))
        let invalid = try XCTUnwrap(makeTarget(device: device, format: .rgba16Float, size: 64))
        XCTAssertThrowsError(try AdaptiveSceneResolution(renderer: renderer, ledger: ledger, budgetMilliseconds: 0))
        var view: AdaptiveSceneResolution? = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
                                                                        budgetMilliseconds: 16)
        var dropped: SceneSnapshotFrame? = try renderer.beginFrame()
        let other = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
            meshes: [SceneRenderMesh(identifier: identifier(3), mesh: makeQuad(color: [1, 0, 0]))])
        let unrelated = try other.beginFrame()
        try unrelated.withBlitCommandEncoder { _ in }
        XCTAssertThrowsError(try view?.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                              output: target, frame: unrelated)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .incompatibleFrame)
        }
        try unrelated.submit()
        try unrelated.waitUntilCompleted()
        XCTAssertEqual(unrelated.status, .completed)
        weak let weakFrame = dropped
        XCTAssertThrowsError(try view?.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                              output: invalid, frame: XCTUnwrap(dropped))) {
            XCTAssertEqual($0 as? AdaptiveSceneResolution.Failure, .invalidOutput)
        }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
        _ = try view?.encode(snapshot: snapshot, viewIdentifier: identifier(1), output: target,
                             frame: XCTUnwrap(dropped))
        dropped = nil
        XCTAssertNil(weakFrame)
        let smaller = try XCTUnwrap(makeTarget(device: device, format: ToneMapPass.outputFormat, size: 32))
        let before = ledger.snapshot.currentLogicalByteCount
        let badView = try renderer.beginFrame()
        XCTAssertThrowsError(try view?.encode(snapshot: snapshot, viewIdentifier: identifier(99),
                                              output: smaller, frame: badView))
        badView.abandon()
        XCTAssertEqual(ledger.snapshot.currentLogicalByteCount, before)
        let free = (1 << 20) - ledger.snapshot.currentEstimatedByteCount
        let pressure = try ledger.admit(XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: free,
            estimatedByteCount: free)), to: .resident)
        let frame = try renderer.beginFrame()
        try frame.wait(for: event, value: 1)
        let result = try XCTUnwrap(view?.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                                 output: target, frame: frame, spatialEnabled: false))
        XCTAssertNil(result.previousGPUTimeMS)
        XCTAssertEqual(result.mode, .unavailable)
        XCTAssertTrue(ledger.release(pressure))
        try frame.submit()
        XCTAssertThrowsError(try view?.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                              output: target, frame: renderer.beginFrame())) {
            XCTAssertEqual($0 as? AdaptiveSceneResolution.Failure, .busy)
        }
        view = nil
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 2)
        event.signaledValue = 1
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed)
        XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, 0)
    }

    func testFrameAbandonmentAndSubmittedMultiViewRetirement() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for generic frame lifetime validation.")
        }
        guard let event = device.makeSharedEvent() else {
            throw XCTSkip("Metal shared events are unavailable for deterministic frame retirement validation.")
        }
        defer { event.signaledValue = 1 }
        let meshID = identifier(70)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.04, 0.03]))]
        )
        let snapshot = makeSnapshot(
            views: [makeView(1), makeView(2)],
            instances: [makeInstance(71, mesh: meshID.rawValue, x: 0, mask: .max)]
        )
        guard let abandonedColor = makeTarget(device: device, format: .bgra8Unorm_srgb, size: 64),
              let abandonedDepth = makeTarget(device: device, format: StreetRenderer.depthFormat, size: 64),
              let firstColor = makeTarget(device: device, format: .bgra8Unorm_srgb, size: 64),
              let firstDepth = makeTarget(device: device, format: StreetRenderer.depthFormat, size: 64),
              let secondColor = makeTarget(device: device, format: .bgra8Unorm_srgb, size: 64),
              let secondDepth = makeTarget(device: device, format: StreetRenderer.depthFormat, size: 64),
              let blockedColor = makeTarget(device: device, format: .bgra8Unorm_srgb, size: 64),
              let blockedDepth = makeTarget(device: device, format: StreetRenderer.depthFormat, size: 64) else {
            throw XCTSkip("Metal could not allocate the small frame-lifetime targets.")
        }
        for _ in 0..<5 {
            let frame = try renderer.beginFrame()
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                    pass: makePass(color: abandonedColor, depth: abandonedDepth), frame: frame)
            frame.abandon()
            frame.abandon()
            XCTAssertEqual(frame.status, .notEnqueued)
            XCTAssertThrowsError(try frame.submit()) { error in
                XCTAssertEqual(error as? SceneSnapshotRendererError, .frameTerminated)
            }
            let probeFrame = try renderer.beginFrame()
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                    pass: makePass(color: abandonedColor, depth: abandonedDepth), frame: probeFrame)
            probeFrame.abandon()
        }

        do {
            var droppedFrame: SceneSnapshotFrame? = try renderer.beginFrame()
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                    pass: makePass(color: abandonedColor, depth: abandonedDepth),
                                    frame: try XCTUnwrap(droppedFrame))
            droppedFrame = nil
        }
        let teardownProbeFrame = try renderer.beginFrame()
        _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                pass: makePass(color: abandonedColor, depth: abandonedDepth),
                                frame: teardownProbeFrame)
        teardownProbeFrame.abandon()

        var submittedFrames: [SceneSnapshotFrame] = []
        for (index, views) in [[identifier(1), identifier(2)], [identifier(1)]].enumerated() {
            let frame = try renderer.beginFrame()
            try frame.wait(for: event, value: 1)
            for view in views {
                let targetColor = index == 0 && view == identifier(2) ? secondColor : firstColor
                let targetDepth = index == 0 && view == identifier(2) ? secondDepth : firstDepth
                _ = try renderer.encode(snapshot: snapshot, viewIdentifier: view,
                                        pass: makePass(color: targetColor, depth: targetDepth), frame: frame)
            }
            try frame.submit()
            XCTAssertThrowsError(try frame.submit()) { error in
                XCTAssertEqual(error as? SceneSnapshotRendererError, .frameTerminated)
            }
            frame.abandon()
            frame.abandon()
            submittedFrames.append(frame)
        }

        let blockedFrame = try renderer.beginFrame()
        XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                                 pass: makePass(color: blockedColor, depth: blockedDepth),
                                                 frame: blockedFrame)) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .frameResourcesBusy)
        }
        blockedFrame.abandon()

        event.signaledValue = 1
        for frame in submittedFrames {
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed, frame.error?.localizedDescription ?? "")
        }

        let recovered = try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: .max,
                                   device: device, size: 64)
        XCTAssertGreaterThan(countDominant(recovered.pixels, size: 64, channel: 2, leftHalf: false), 20)
    }

    func testUnsubmittedFrameRejectsCapturingCompletionHandlerAndReleasesOnDrop() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for frame callback lifetime validation.")
        }
        let meshID = identifier(81)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.05, 0.04]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                   instances: [makeInstance(82, mesh: meshID.rawValue, x: 0, mask: .max)])
        guard let color = makeTarget(device: device, format: .bgra8Unorm_srgb, size: 64),
              let depth = makeTarget(device: device, format: StreetRenderer.depthFormat, size: 64) else {
            throw XCTSkip("Metal could not allocate the small callback-lifetime targets.")
        }

        for _ in 0..<SceneSnapshotRenderer.framesInFlight {
            var frame: SceneSnapshotFrame? = try renderer.beginFrame()
            let weakFrame = WeakSceneSnapshotFrameReference(frame)
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                    pass: makePass(color: color, depth: depth),
                                    frame: try XCTUnwrap(frame))

            var handler: ((MTLCommandBufferStatus, (any Error)?) -> Void)?
            do {
                let capturedFrame = try XCTUnwrap(frame)
                handler = { [capturedFrame] _, _ in _ = capturedFrame.status }
            }
            XCTAssertThrowsError(try XCTUnwrap(frame).addCompletedHandler(try XCTUnwrap(handler))) { error in
                XCTAssertEqual(error as? SceneSnapshotRendererError, .frameTerminated)
            }
            handler = nil
            frame = nil
            XCTAssertNil(weakFrame.value, "A rejected callback must not keep an unsubmitted frame alive.")
        }

        let recovered = try renderer.beginFrame()
        _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                pass: makePass(color: color, depth: depth), frame: recovered)
        recovered.abandon()

        let submitted = try renderer.beginFrame()
        try submitted.submit()
        let completed = expectation(description: "submitted frame completion callback")
        try submitted.addCompletedHandler { status, error in
            XCTAssertEqual(status, .completed, error?.localizedDescription ?? "")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
    }

    func testNegativeScaleParityPreservesNormalMapTangentHandedness() throws {
        let snapshot = makeSnapshot(views: [makeView(1, mask: 1)], instances: [
            makeInstance(10, mesh: 9, x: 0, mask: 1, scale: [-1, 1, 1]),
            makeInstance(11, mesh: 9, x: 0, mask: 1, scale: [-1, -1, 1])
        ])
        let plan = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: .max,
            resolvedMeshIdentifiers: [identifier(9)], submeshCounts: [identifier(9): 1],
            maximumInstances: 4, maximumDrawCalls: 4
        )
        XCTAssertEqual(plan.instances.map(\.scale.w), [-1, 1])
    }

    func testSnapshotUploadStagingIsAtomicAndReleasedBeforeDrawing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let image = try XCTUnwrap(SceneMesh.BaseColor(width: 7, height: 5, rgba: .init(repeating: 200, count: 140)))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 3, height: 1, rgba: .init(repeating: 128, count: 12)))
        let first = makeTexturedQuad(baseColor: image)
        let second = makeTexturedQuad(baseColor: image, normalMap: normal)
        let meshes = [SceneRenderMesh(identifier: identifier(1), mesh: first),
                      SceneRenderMesh(identifier: identifier(2), mesh: second)]
        let residentOnly = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 2, maximumInstances: 1, maximumResourceBytes: 1 << 20))
        let tracked = residentOnly.chargingUploadStaging()
        let resident = try SceneSnapshotRenderer.admittedLogicalResourceBytes(meshes, budget: tracked)
        // The second mesh's packed points and tangents plus 7x5 -> 3x2 -> 1x1
        // and two lookup tables. The maps and both meshes upload serially.
        let staging = 4 * (48 + 16) + (3 * 2 + 1) * 4 + 256 * (8 + 8)

        func budget(_ temporary: Int, total: Int, leases: Int = 2, generations: Int = 1) throws
            -> ResourceResidencyBudget {
            let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(
                maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: temporary,
                maximumResidentEstimatedBytes: resident * generations, maximumInFlightRetirementEstimatedBytes: 0,
                maximumTotalEstimatedBytes: total, maximumTotalLogicalBytes: resident * generations,
                maximumLiveLeaseCount: leases))
            return ResourceResidencyBudget(limits: limits)
        }

        func load(_ ledger: ResourceResidencyBudget?, _ plan: SceneSnapshotRendererBudget) throws
            -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: meshes,
                                      budget: plan, sharedBudget: ledger)
        }
        XCTAssertThrowsError(try load(nil, tracked)) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .invalidBudget)
        }
        let combined = resident + staging
        let phaseShort = try budget(staging - 1, total: combined)
        let totalShort = try budget(staging, total: combined - 1)
        let slotShort = try budget(staging, total: combined, leases: 1)
        for (ledger, expected) in [
            (phaseShort, ResourceResidencyBudgetError.phaseBudgetExceeded(
                phase: .staging, requiredEstimatedByteCount: staging, limit: staging - 1)),
            (totalShort, .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: combined, limit: combined - 1)),
            (slotShort, .leaseCountBudgetExceeded(limit: 1))
        ] {
            let before = ledger.snapshot
            XCTAssertThrowsError(try load(ledger, tracked)) { error in
                XCTAssertEqual(error as? ResourceResidencyBudgetError, expected)
            }
            XCTAssertEqual(ledger.snapshot, before)
        }
        let ledger = try budget(staging, total: combined)
        var renderer: SceneSnapshotRenderer? = try load(ledger, tracked)
        XCTAssertEqual(renderer?.logicalResourceByteCount, resident)
        let ready = ledger.snapshot
        XCTAssertEqual(ready.staging.peakEstimatedByteCount, staging)
        XCTAssertEqual(ready.staging.estimatedByteCount, 0)
        XCTAssertEqual(ready.peakEstimatedByteCount, combined)
        XCTAssertEqual(ready.currentLogicalByteCount, resident)
        XCTAssertEqual(ready.resident.estimatedByteCount, resident)
        XCTAssertEqual(ready.peakLiveLeaseCount, 2)
        XCTAssertEqual(ready.liveLeaseCount, 1)
        let pending = try XCTUnwrap(renderer).beginFrame()
        renderer = nil
        XCTAssertEqual(ledger.snapshot, ready)
        pending.abandon()
        XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, 0)
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)

        // Keep the old generation live, then reject a replacement by one
        // aggregate byte. The old renderer must still admit a frame.
        let both = 2 * resident + staging
        let overlap = try budget(staging, total: both - 1, leases: 3, generations: 2)
        let old = try load(overlap, tracked)
        let prior = overlap.snapshot
        XCTAssertThrowsError(try load(overlap, tracked)) { error in
            XCTAssertEqual(error as? ResourceResidencyBudgetError,
                           .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: both, limit: both - 1))
        }
        XCTAssertEqual(overlap.snapshot, prior)
        let stillUsable = try old.beginFrame()
        stillUsable.abandon()

        let compatible = try budget(0, total: resident, leases: 1)
        let legacy = try load(compatible, residentOnly)
        XCTAssertEqual(legacy.logicalResourceByteCount, resident)
        XCTAssertEqual(compatible.snapshot.staging.peakEstimatedByteCount, 0)
        XCTAssertEqual(compatible.snapshot.peakEstimatedByteCount, resident)
    }

    func testLogicalResourceAccountingChargesTheVersionedMipChainForEachMaterialVariant() throws {
        let dimension = 128
        let colorBytes = [UInt8](repeating: 128, count: dimension * dimension * 4)
        let mapBytes = [UInt8](repeating: 160, count: dimension * dimension * 4)
        let baseColor = try XCTUnwrap(SceneMesh.BaseColor(width: dimension, height: dimension, rgba: colorBytes))
        let mappedData = try XCTUnwrap(SceneMesh.LinearTexture(width: dimension, height: dimension, rgba: mapBytes))
        let albedoOnly = makeTexturedQuad(baseColor: baseColor)
        let scalarTextured = makeTexturedQuad(baseColor: baseColor, scalarFactors: true)
        let mapped = makeTexturedQuad(baseColor: baseColor, metallicRoughnessMap: mappedData)
        let normalMapped = makeTexturedQuad(baseColor: baseColor, normalMap: mappedData)
        let textureBytes = try XCTUnwrap(SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(
            width: dimension, height: dimension
        ))
        let geometryAndFrames = 3 * MemoryLayout<SceneSnapshotInstanceUniform>.stride
            + 4 * 48 + 6 * MemoryLayout<UInt16>.stride
        let singleMapBytes = geometryAndFrames + textureBytes
        let mappedBytes = singleMapBytes + textureBytes + 4
        let normalMappedBytes = mappedBytes + 4 * MemoryLayout<SIMD4<Float>>.stride
        let singleMapBudget = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 1, maximumInstances: 1, maximumResourceBytes: singleMapBytes,
            maximumTextures: 1, maximumDrawCalls: 1
        ))
        let mappedBudget = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 1, maximumInstances: 1, maximumResourceBytes: mappedBytes,
            maximumTextures: 3, maximumDrawCalls: 1
        ))
        let normalMappedBudget = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 1, maximumInstances: 1, maximumResourceBytes: normalMappedBytes,
            maximumTextures: 3, maximumDrawCalls: 1
        ))

        XCTAssertEqual(try SceneSnapshotRenderer.admittedLogicalResourceBytes(
            [SceneRenderMesh(identifier: identifier(71), mesh: albedoOnly)], budget: singleMapBudget
        ), singleMapBytes)
        XCTAssertEqual(try SceneSnapshotRenderer.admittedLogicalResourceBytes(
            [SceneRenderMesh(identifier: identifier(72), mesh: scalarTextured)], budget: singleMapBudget
        ), singleMapBytes)
        XCTAssertEqual(try SceneSnapshotRenderer.admittedLogicalResourceBytes(
            [SceneRenderMesh(identifier: identifier(73), mesh: mapped)], budget: mappedBudget
        ), mappedBytes)
        XCTAssertEqual(try SceneSnapshotRenderer.admittedLogicalResourceBytes(
            [SceneRenderMesh(identifier: identifier(74), mesh: normalMapped)], budget: normalMappedBudget
        ), normalMappedBytes)
        let oneByteShort = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 1, maximumInstances: 1, maximumResourceBytes: singleMapBytes - 1,
            maximumTextures: 1, maximumDrawCalls: 1
        ))
        XCTAssertThrowsError(try SceneSnapshotRenderer.admittedLogicalResourceBytes(
            [SceneRenderMesh(identifier: identifier(71), mesh: albedoOnly)], budget: oneByteShort
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError,
                           .resourceBudgetExceeded(required: singleMapBytes,
                                                   limit: oneByteShort.maximumResourceBytes))
        }
    }

    func testSnapshotSkinSpreadsDiffuseAtTerminatorOnlyWhenSelected() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let image = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [230,230,230,255]))
        let mesh = makeTexturedQuad(baseColor: image, scalarFactors: true)
        var input = SceneRenderMesh(identifier: identifier(44), mesh: mesh)
        let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [1,0,0],
                                                              linearColor: [1,1,1], intensity: 6))
        let snapshot = makeSnapshot(views: [makeView(1, directionalLight: light)],
                                    instances: [makeInstance(2, mesh: 44, x: 0, mask: .max)])
        func pixels(_ model: SceneRenderMesh) throws -> [UInt8] {
            let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                     meshes: [model], budget: .standard)
            return try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: .max,
                              device: device, size: 32).pixels
        }
        let control = try pixels(input)
        let profile = try XCTUnwrap(SkinDiffuseProfile(material: .init(rawValue: 0), radius: 22,
                                                       lengths: [2.45,1.05,0.56]))
        input.surface = .skin(profile)
        let spread = try pixels(input)
        let mid = (16*32+16)*4
        XCTAssertGreaterThan(spread[mid+2], spread[mid+1])
        XCTAssertGreaterThan(spread[mid+1], spread[mid])
        XCTAssertGreaterThan(spread[mid+2], control[mid+2])
        input.surface = .skin(try XCTUnwrap(SkinDiffuseProfile(material: .init(rawValue: 7),
                                                              radius: 22, lengths: [2,1,0.5])))
        XCTAssertThrowsError(try pixels(input))
        input.surface = .standard
        XCTAssertEqual(try pixels(input), control)
    }

    func testSnapshotGlazingComposesAfterOpaqueAndRejectsAmbiguousLayers() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 3, maximumInstances: 4,
            maximumResourceBytes: 1_048_576, maximumTextures: 2, maximumDrawCalls: 4,
            maximumRainStreaks: 0, allowsGlazing: true))
        var shell = SceneRenderMesh(identifier: identifier(1), mesh: makeQuad(color: .zero))
        let wall = SceneRenderMesh(identifier: identifier(2),
                                   mesh: makeQuad(color: .zero, emissiveFactor: [0.8,0.2,0.1]))
        func make(_ inputs: [SceneRenderMesh]) throws -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: inputs, budget: budget)
        }
        for invalid: Float in [-0.01,1.01,.nan,.infinity] {
            shell.surface = .glazing(absorption: invalid)
            XCTAssertThrowsError(try make([shell]))
        }
        shell.surface = .glazing(absorption: 0.32)
        var duplicate = SceneRenderMesh(identifier: identifier(3), mesh: shell.mesh)
        duplicate.surface = shell.surface
        XCTAssertThrowsError(try make([shell,duplicate]))
        XCTAssertThrowsError(try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                      meshes: [shell], budget: .standard))
        let renderer = try make([shell,wall])
        let front = makeInstance(5, mesh: 1, x: 0, mask: .max, z: -3)
        let back = makeInstance(6, mesh: 2, x: 0, mask: .max, z: -4)
        func pixels(_ instances: [SceneRenderInstance]) throws -> [UInt8] {
            let snapshot = makeSnapshot(views: [makeView(9)], instances: instances)
            return try render(renderer, snapshot: snapshot, view: identifier(9),
                              layerMask: .max, device: device, size: 32).pixels
        }
        let clear = try pixels([back])
        let tinted = try pixels([front,back])
        let red = (16*32+16)*4+2
        XCTAssertLessThan(tinted[red], clear[red])
        XCTAssertGreaterThan(tinted[red], 0)
        XCTAssertEqual(tinted, try pixels([back,front]))
        XCTAssertEqual(clear, try pixels([back,makeInstance(7, mesh: 1, x: 0, mask: .max, z: -5)]))
        XCTAssertThrowsError(try pixels([front,makeInstance(8, mesh: 1, x: 0, mask: .max)]))
        XCTAssertEqual(try pixels([front,back]), tinted)

        // A blue planar reflection behind the absorbing shell is attenuated.
        // Placing it in front must preserve more of its blue contribution.
        func blue(_ z: Double) throws -> UInt8 {
            let sheet = try XCTUnwrap(SceneGlazing(minimum: WorldPosition(meters: [-1,-1,z])!,
                maximum: WorldPosition(meters: [1,1,z])!, absorption: 0.2,
                upper: [0,0,1], lower: [0,0,1]))
            let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 42, interpolationAlpha: 1,
                views: [makeView(9)], instances: [front,makeInstance(6, mesh: 2, x: 0, mask: .max, z: -6)],
                budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 4, maximumLogicalBytes: 8192)!,
                localLights: nil, rain: nil, glazing: sheet))
            return try render(renderer, snapshot: snapshot, view: identifier(9),
                              layerMask: .max, device: device, size: 32).pixels[red-2]
        }
        XCTAssertThrowsError(try blue(-3))
        XCTAssertGreaterThan(try blue(-1.3), try blue(-5.2))
    }

    func testOptInSeparatedShellLayersSplitInstancesAndRejectOverlapBeforeDrawing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        func budget(_ draws: Int) -> SceneSnapshotRendererBudget {
            SceneSnapshotRendererBudget(maximumMeshes: 3, maximumInstances: 4,
                maximumResourceBytes: 1_048_576, maximumTextures: 2, maximumDrawCalls: draws,
                maximumRainStreaks: 0, allowsGlazing: true, maximumGlazingShells: 2)!
        }
        var shell = SceneRenderMesh(identifier: identifier(1), mesh: makeQuad(color: .zero))
        shell.surface = .glazing(absorption: 0.32)
        let back = SceneRenderMesh(identifier: identifier(2),
                                  mesh: makeQuad(color: .zero, emissiveFactor: [0.8,0.2,0.1]))
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                meshes: [shell, back], budget: budget(4))
        let first = makeInstance(5, mesh: 1, x: 0, mask: .max, z: -3)
        let second = makeInstance(6, mesh: 1, x: 0, mask: .max, z: -7)
        let wall = makeInstance(7, mesh: 2, x: 0, mask: .max, z: -10)
        func output(_ inputs: [SceneRenderInstance], _ owner: SceneSnapshotRenderer? = nil) throws
            -> (pixels: [UInt8], statistics: SceneSnapshotRenderStatistics) {
            try render(owner ?? renderer, snapshot: makeSnapshot(views: [makeView(9)], instances: inputs),
                       view: identifier(9), layerMask: .max, device: device, size: 32)
        }
        let one = try output([first,wall])
        let two = try output([second,wall,first])
        XCTAssertEqual(two.statistics.drawCalls, 3)
        XCTAssertEqual(two.pixels, try output([first, second, wall]).pixels)
        let centerBlueIndex = (16 * 32 + 16) * 4 + 2
        XCTAssertLessThan(two.pixels[centerBlueIndex], one.pixels[centerBlueIndex])
        XCTAssertThrowsError(try output([first,makeInstance(8, mesh: 1, x: 0, mask: .max, z: -4),wall]))
        let capped = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                               meshes: [shell,back], budget: budget(2))
        XCTAssertThrowsError(try output([first,second,wall], capped))
        XCTAssertEqual(try output([first,second,wall]).pixels, two.pixels)
    }

    func testAlbedoOnlyAndMappedMaterialsUseTheSameMipPolicyAndBudgetedChain() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for material mip-policy readback.")
        }

        let dimension = 128
        var checker = [UInt8]()
        checker.reserveCapacity(dimension * dimension * 4)
        var averageColor = [UInt8]()
        averageColor.reserveCapacity(dimension * dimension * 4)
        var metallicRoughness = [UInt8]()
        metallicRoughness.reserveCapacity(dimension * dimension * 4)
        var normalMap = [UInt8]()
        normalMap.reserveCapacity(dimension * dimension * 4)
        for y in 0..<dimension {
            for x in 0..<dimension {
                let color = (x + y).isMultiple(of: 2) ? UInt8(255) : UInt8(0)
                checker.append(contentsOf: [color, color, color, 255])
                // sRGB 188 is the rounded encoding of the checker's 50% linear mip average.
                averageColor.append(contentsOf: [188, 188, 188, 255])
                // Keep the mapped scalar path neutral so its shaded albedo is directly comparable.
                metallicRoughness.append(contentsOf: [255, 204, 0, 255])
                // A valid, consistent tangent-space normal exercises the normal-map pipeline too.
                normalMap.append(contentsOf: [140, 128, 254, 255])
            }
        }
        let checkerTexture = try XCTUnwrap(SceneMesh.BaseColor(width: dimension, height: dimension, rgba: checker))
        let averageTexture = try XCTUnwrap(SceneMesh.BaseColor(width: dimension, height: dimension,
                                                              rgba: averageColor))
        let metallicRoughnessTexture = try XCTUnwrap(SceneMesh.LinearTexture(width: dimension, height: dimension,
                                                                            rgba: metallicRoughness))
        let normalTexture = try XCTUnwrap(SceneMesh.LinearTexture(width: dimension, height: dimension,
                                                                  rgba: normalMap))

        let variants: [(name: String, checker: SceneMesh, average: SceneMesh,
                        mapped: Bool, normalMapped: Bool)] = [
            ("albedo-only", makeTexturedQuad(baseColor: checkerTexture),
             makeTexturedQuad(baseColor: averageTexture), false, false),
            ("scalar-textured", makeTexturedQuad(baseColor: checkerTexture, scalarFactors: true),
             makeTexturedQuad(baseColor: averageTexture, scalarFactors: true), false, false),
            ("metallic-roughness mapped", makeTexturedQuad(baseColor: checkerTexture,
                                                             metallicRoughnessMap: metallicRoughnessTexture),
             makeTexturedQuad(baseColor: averageTexture, metallicRoughnessMap: metallicRoughnessTexture), true, false),
            ("normal mapped", makeTexturedQuad(baseColor: checkerTexture, normalMap: normalTexture),
             makeTexturedQuad(baseColor: averageTexture, normalMap: normalTexture), true, true)
        ]
        let textureBytes = try XCTUnwrap(SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(
            width: dimension, height: dimension
        ))
        let geometryAndFrames = 3 * MemoryLayout<SceneSnapshotInstanceUniform>.stride
            + 4 * 48 + 6 * MemoryLayout<UInt16>.stride
        let albedoBudgetBytes = geometryAndFrames + textureBytes
        let mappedBudgetBytes = albedoBudgetBytes + textureBytes + 4 // one mapped chain plus one 1×1 fallback
        let normalMappedBudgetBytes = mappedBudgetBytes + 4 * MemoryLayout<SIMD4<Float>>.stride
        let albedoBudget = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 1, maximumInstances: 1, maximumResourceBytes: albedoBudgetBytes,
            maximumTextures: 1, maximumDrawCalls: 1
        ))
        let mappedBudget = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 1, maximumInstances: 1, maximumResourceBytes: mappedBudgetBytes,
            maximumTextures: 3, maximumDrawCalls: 1
        ))
        let normalMappedBudget = try XCTUnwrap(SceneSnapshotRendererBudget(
            maximumMeshes: 1, maximumInstances: 1, maximumResourceBytes: normalMappedBudgetBytes,
            maximumTextures: 3, maximumDrawCalls: 1
        ))

        var sampledImages: [String: (far: [UInt8], close: [UInt8])] = [:]
        for (index, variant) in variants.enumerated() {
            let meshIdentifier = identifier(UInt64(71 + index))
            let budget = variant.normalMapped ? normalMappedBudget : (variant.mapped ? mappedBudget : albedoBudget)
            let checkerRenderer = try SceneSnapshotRenderer(
                device: device, color: .bgra8Unorm_srgb,
                meshes: [SceneRenderMesh(identifier: meshIdentifier, mesh: variant.checker)], budget: budget
            )
            let averageRenderer = try SceneSnapshotRenderer(
                device: device, color: .bgra8Unorm_srgb,
                meshes: [SceneRenderMesh(identifier: meshIdentifier, mesh: variant.average)], budget: budget
            )
            XCTAssertEqual(checkerRenderer.logicalResourceByteCount, budget.maximumResourceBytes, variant.name)
            XCTAssertEqual(averageRenderer.logicalResourceByteCount, budget.maximumResourceBytes, variant.name)
            if !variant.mapped {
                XCTAssertEqual(try SceneSnapshotRenderer.admittedLogicalResourceBytes(
                    [SceneRenderMesh(identifier: meshIdentifier, mesh: variant.checker)], budget: budget
                ), albedoBudgetBytes, variant.name)
            } else {
                let expectedBytes = variant.normalMapped ? normalMappedBudgetBytes : mappedBudgetBytes
                XCTAssertEqual(try SceneSnapshotRenderer.admittedLogicalResourceBytes(
                    [SceneRenderMesh(identifier: meshIdentifier, mesh: variant.checker)], budget: budget
                ), expectedBytes, variant.name)
            }

            func snapshot(cameraZ: Double) -> RenderSceneSnapshot {
                makeSnapshot(
                    views: [makeView(1, cameraZ: cameraZ)],
                    instances: [makeInstance(20, mesh: meshIdentifier.rawValue, x: 0, mask: 1, z: -5)]
                )
            }
            let farSnapshot = snapshot(cameraZ: 0)
            let closeSnapshot = snapshot(cameraZ: -4.0)
            let far = try render(checkerRenderer, snapshot: farSnapshot, view: identifier(1), layerMask: 1,
                                 device: device, size: dimension)
            let close = try render(checkerRenderer, snapshot: closeSnapshot, view: identifier(1), layerMask: 1,
                                   device: device, size: dimension)
            let repeatFar = try render(checkerRenderer, snapshot: farSnapshot, view: identifier(1), layerMask: 1,
                                       device: device, size: dimension)
            let averageFar = try render(averageRenderer, snapshot: farSnapshot, view: identifier(1), layerMask: 1,
                                        device: device, size: dimension)
            let averageClose = try render(averageRenderer, snapshot: closeSnapshot, view: identifier(1), layerMask: 1,
                                          device: device, size: dimension)
            let repeatAverageFar = try render(averageRenderer, snapshot: farSnapshot, view: identifier(1), layerMask: 1,
                                              device: device, size: dimension)

            XCTAssertEqual(far.pixels, repeatFar.pixels, "\(variant.name): the far → close → far path must repeat.")
            XCTAssertEqual(averageFar.pixels, repeatAverageFar.pixels,
                           "\(variant.name): the average-color control must repeat.")
            XCTAssertEqual(far.statistics.drawCalls, 1, variant.name)
            XCTAssertEqual(close.statistics.drawCalls, 1, variant.name)
            let farError = centralMeanAbsoluteRGBDifference(far.pixels, averageFar.pixels,
                                                            size: dimension, regionSize: 32)
            let closeDetail = centralMeanAbsoluteRGBDifference(close.pixels, averageClose.pixels,
                                                               size: dimension, regionSize: 32)
            XCTAssertLessThanOrEqual(farError, 2,
                                     "\(variant.name): distant checker should match its known linear-light average.")
            XCTAssertGreaterThan(closeDetail, 8,
                                 "\(variant.name): close view should retain checker detail versus the average control.")
            sampledImages[variant.name] = (far.pixels, close.pixels)
        }

        let scalar = try XCTUnwrap(sampledImages["scalar-textured"])
        let mapped = try XCTUnwrap(sampledImages["metallic-roughness mapped"])
        XCTAssertLessThanOrEqual(centralMeanAbsoluteRGBDifference(scalar.far, mapped.far,
                                                                   size: dimension, regionSize: 32), 1,
                                 "A neutral metallic-roughness map must preserve scalar albedo sampling.")
        XCTAssertLessThanOrEqual(centralMeanAbsoluteRGBDifference(scalar.close, mapped.close,
                                                                   size: dimension, regionSize: 32), 1,
                                 "A neutral metallic-roughness map must preserve close-up albedo fidelity.")
    }

    func testVertexFramesPreserveSplitsAndValidateWeights() throws {
        let base = makeOffsetQuad(color: [1,0,0], xOffset: -2)
        let expanded = try XCTUnwrap(SceneMesh(vertices: base.indices.map { base.vertices[Int($0)] },
            indices: base.indices.indices.map { UInt16($0) }, materials: base.materials, submeshes: base.submeshes))
        let aligned = try XCTUnwrap(SceneMesh.alignedVertexFrames([base,expanded,base]))
        XCTAssertEqual(aligned.map { $0.vertices.count }, [6,6,6])
        XCTAssertEqual(aligned[0].indices, aligned[1].indices)
        XCTAssertEqual(aligned[2].vertices, expanded.vertices)
        XCTAssertNil(SceneMesh.alignedVertexFrames([base]))
        XCTAssertNil(SceneMesh.alignedVertexFrames(Array(repeating: base,count: 33)))
        XCTAssertNil(SceneMesh.alignedVertexFrames([base, makeTriangle(color: [1,0,0])]))
        let instance = makeInstance(1,mesh: 1,x: 0,mask: 1)
        for weight: Float in [-0.01,1.01,.infinity,.nan] {
            XCTAssertNil(instance.blendingVertices(by: weight))
        }
        let blended = try XCTUnwrap(instance.blendingVertices(by: 0.25))
        XCTAssertEqual(instance.vertexBlend, 0)
        let snapshot = makeSnapshot(views: [makeView(1)], instances: [blended])
        func compile(_ sources: Set<SceneRenderIdentifier>) throws -> SceneSnapshotSubmissionPlan {
            try SceneSnapshotSubmissionPlan.compile(snapshot: snapshot, viewIdentifier: identifier(1),
                layerMask: .max, resolvedMeshIdentifiers: [identifier(1)], submeshCounts: [identifier(1):1],
                maximumInstances: 2, maximumDrawCalls: 2, blendSources: sources)
        }
        XCTAssertThrowsError(try compile([]))
        XCTAssertEqual(try compile([identifier(1)]).instances.first?.origin.w, 0.25)
    }

    func testVertexBlendMatchesStaticReferenceAndRejectsBadPairs() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let color = SIMD3<Float>(1,0.1,0.1)
        let base = makeOffsetQuad(color: color,xOffset: -3)
        let source = SceneRenderMesh(identifier: identifier(1), mesh: base, vertexTarget: identifier(2))
        let target = SceneRenderMesh(identifier: identifier(2), mesh: makeOffsetQuad(color: color,xOffset: 1))
        let mid = SceneRenderMesh(identifier: identifier(3), mesh: makeOffsetQuad(color: color,xOffset: -1))
        func renderer(_ meshes: [SceneRenderMesh], groups: [SceneRenderLODGroup] = []) throws -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device,color: .bgra8Unorm_srgb,meshes: meshes,lodGroups: groups)
        }
        XCTAssertThrowsError(try renderer([source]))
        XCTAssertThrowsError(try renderer([source,SceneRenderMesh(identifier: identifier(2),mesh: makeTriangle(color: color))]))
        XCTAssertThrowsError(try renderer([source,target],groups: [try XCTUnwrap(makeLODGroup(full: 1,coarse: 2,error: 1))]))
        let scene = try renderer([source,target,mid])
        func pixels(_ id: UInt64, _ weight: Float) throws -> [UInt8] {
            let instance = try XCTUnwrap(makeInstance(10,mesh: id,x: 0,mask: 1).blendingVertices(by: weight))
            let snapshot = makeSnapshot(views: [makeView(1)],instances: [instance])
            return try render(scene,snapshot: snapshot,view: identifier(1),layerMask: .max,device: device,size: 64).pixels
        }
        // Indexing must not hide an invalid blend outside the frustum.
        let view = makeView(1)
        let invalid = try XCTUnwrap(makeInstance(20,mesh: 3,x: 100,mask: 1).blendingVertices(by: 0.5))
        XCTAssertNil(scene.makeCameraIndex(snapshot: makeSnapshot(views: [view], instances: [invalid]),
                                           viewIdentifier: view.identifier))
        let small = SceneRenderMesh(identifier: identifier(4),mesh: mid.mesh,vertexTarget: identifier(5))
        let far = SceneRenderMesh(identifier: identifier(5),mesh: makeOffsetQuad(color: color,xOffset: -11))
        let extended = try renderer([small,far])
        let shifted = try XCTUnwrap(makeInstance(21,mesh: 4,x: 10,mask: 1).blendingVertices(by: 1))
        let frame = makeSnapshot(views: [view],instances: [shifted])
        let index = try XCTUnwrap(extended.makeCameraIndex(snapshot: frame,viewIdentifier: view.identifier))
        let camera = try XCTUnwrap(SceneSnapshotCameraMath.uniform(for: view,alpha: 1))
        let frustum = SceneSnapshotCameraFrustum(viewProjection: camera.viewProjection)
        XCTAssertFalse(frustum.intersectsSphere(center: [10,0,-5],radiusMeters: 1.5))
        XCTAssertEqual(index.query(frustum).sourceIndices, [0])
        XCTAssertThrowsError(try pixels(3,0.5))
        let midpoint = try pixels(1,0.5)
        XCTAssertEqual(midpoint,try pixels(3,0))
        XCTAssertNotEqual(midpoint,try pixels(1,0))
        XCTAssertNotEqual(midpoint,try pixels(1,1))
        XCTAssertEqual(try pixels(1,1),try pixels(2,0))
    }

    func testMetalPathRendersTheSelectedViewAndLayerWhenDeviceIsAvailable() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for snapshot image validation.")
        }
        let redID = identifier(7), greenID = identifier(2)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: redID, mesh: makeQuad(color: [0.95, 0.04, 0.03])),
                     SceneRenderMesh(identifier: greenID, mesh: makeQuad(color: [0.03, 0.9, 0.06]))]
        )
        let snapshot = makeSnapshot(
            views: [makeView(1, mask: 3), makeView(2, mask: 2)],
            instances: [makeInstance(20, mesh: redID.rawValue, x: -1.5, mask: 1),
                        makeInstance(21, mesh: greenID.rawValue, x: 1.5, mask: 2)]
        )

        let redFrame = try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: 1,
                                  device: device, size: 128)
        XCTAssertEqual(redFrame.statistics.submittedInstances, 1)
        XCTAssertEqual(redFrame.statistics.drawCalls, 1)
        XCTAssertGreaterThan(countDominant(redFrame.pixels, size: 128, channel: 2, leftHalf: true), 100)
        XCTAssertEqual(countDominant(redFrame.pixels, size: 128, channel: 1, leftHalf: true), 0)

        let greenFrame = try render(renderer, snapshot: snapshot, view: identifier(2), layerMask: 2,
                                    device: device, size: 128)
        XCTAssertEqual(greenFrame.statistics.submittedInstances, 1)
        XCTAssertEqual(greenFrame.statistics.drawCalls, 1)
        XCTAssertGreaterThan(countDominant(greenFrame.pixels, size: 128, channel: 1, leftHalf: false), 100)
        XCTAssertEqual(countDominant(greenFrame.pixels, size: 128, channel: 2, leftHalf: false), 0)

        let bothLayers = try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: 3,
                                    device: device, size: 128)
        XCTAssertEqual(bothLayers.statistics.submittedInstances, 2)
        XCTAssertEqual(bothLayers.statistics.drawCalls, 2)
        XCTAssertGreaterThan(countDominant(bothLayers.pixels, size: 128, channel: 2, leftHalf: true), 100)
        XCTAssertGreaterThan(countDominant(bothLayers.pixels, size: 128, channel: 1, leftHalf: false), 100)

        if let otherDevice = MTLCopyAllDevices().first(where: { $0.registryID != device.registryID }),
           let foreignColor = makeTarget(device: otherDevice, format: .bgra8Unorm_srgb, size: 128),
           let foreignDepth = makeTarget(device: otherDevice, format: StreetRenderer.depthFormat, size: 128) {
            let foreignPass = makePass(color: foreignColor, depth: foreignDepth)
            let foreignFrame = try renderer.beginFrame()
            XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                                     layerMask: 1, pass: foreignPass, frame: foreignFrame)) { error in
                XCTAssertEqual(error as? SceneSnapshotRendererError, .invalidRenderTarget)
            }
            foreignFrame.abandon()
        }
    }

    func testCookedMaterialVariantsAndPipelineBudget() throws {
        let quad = makeQuad(color: [1, 1, 1])
        let white = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [255, 255, 255, 255]))
        let map = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [255, 255, 255, 255]))
        let flat = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 255, 255]))
        let matte = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 1))
        XCTAssertNil(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .zero, normalMap: flat))
        XCTAssertNil(SceneMesh.MaterialVariantV1(rawValue: 5))
        var inputs = [SceneRenderMesh]()
        for tangents in [false, true] {
            let vertices = quad.vertices.map {
                SceneMesh.Vertex(position: $0.position, normal: $0.normal, uv: $0.uv,
                                 tangent: tangents ? [1, 0, 0, 1] : nil)
            }
            var materials: [SceneMesh.Material] = []
            for i in 0..<6 {
                let coat: Float = i == 5 ? 0.5 : 0
                let surface = SceneMesh.Material(
                    handle: .init(rawValue: UInt16(i + 1)), linearColor: [0.2, 0.1, 0.05],
                    baseColor: i == 1 || i == 3 ? white : nil,
                    metallicRoughness: (2...4).contains(i) ? matte : nil,
                    metallicRoughnessMap: i == 4 ? map : nil, normalMap: tangents && i == 4 ? flat : nil,
                    clearcoatFactor: coat, clearcoatRoughnessFactor: 0.4)
                materials.append(try XCTUnwrap(surface))
            }
            let parts = try materials.enumerated().map { i, material in
                try XCTUnwrap(SceneMesh.Submesh(indexRange: (i * 3)..<(i * 3 + 3), material: material.handle))
            }
            let indices: [UInt16] = Array(repeating: [0, 1, 2], count: 6).flatMap { $0 }
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: indices,
                                               materials: materials, submeshes: parts))
            let bytes = try StaticMeshPack.encodeBinary(mesh)
            XCTAssertThrowsError(try StaticMeshPack.decode(Data(bytes.dropLast())))
            let cooked = try StaticMeshPack.decode(bytes)
            XCTAssertEqual(try StaticMeshPack.encodeBinary(cooked), bytes)
            XCTAssertEqual(cooked.materials.map { $0.variantV1.rawValue }, [0, 1, 2, 3, 4, 2])
            XCTAssertEqual(cooked.materials.last?.resolvedMetallicRoughness, matte)
            inputs.append(SceneRenderMesh(identifier: identifier(tangents ? 2 : 1), mesh: cooked))
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try SceneSnapshotRenderer(device: device, color: .invalid, meshes: inputs))
        for format in [MTLPixelFormat.bgra8Unorm_srgb, .rgba8Unorm_srgb, .rgba16Float] {
            let renderer = try SceneSnapshotRenderer(device: device, color: format, meshes: inputs)
            XCTAssertEqual(renderer.materialPipelineStatistics.requests, 12)
            XCTAssertEqual(renderer.materialPipelineStatistics.creations, 10)
        }
    }

    func testNeutralMaterialFallbackMatchesExplicitFactors() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let quad = makeQuad(color: [1, 1, 1])
        let snapshot = makeSnapshot(views: [makeView(1)], instances: [makeInstance(2, mesh: 3, x: 0, mask: 1)])
        func pixels(_ factors: SceneMesh.MetallicRoughness?) throws -> Data {
            let mesh = try XCTUnwrap(SceneMesh(vertices: quad.vertices, indices: quad.indices,
                linearColor: [0.1, 0.2, 0.1], metallicRoughness: factors, emissiveFactor: [0, 0.5, 0]))
            let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                meshes: [SceneRenderMesh(identifier: identifier(3), mesh: mesh)])
            return Data(try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: 1,
                                   device: device, size: 128).pixels)
        }
        let explicit = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 1))
        XCTAssertEqual(try pixels(nil), try pixels(explicit))
        XCTAssertNotEqual(try pixels(nil), try pixels(.init(metallic: 1, roughness: 1)))
    }

    func testPBRMaterialEmissiveFactorAddsLinearRadianceWhenDeviceIsAvailable() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for emissive-material readback.")
        }
        let meshID = identifier(188)
        let neutral = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.01, 0.01, 0.01]))]
        )
        let emissive = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID,
                                     mesh: makeQuad(color: [0.01, 0.01, 0.01],
                                                    emissiveFactor: [0, 0.5, 0]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                    instances: [makeInstance(189, mesh: meshID.rawValue, x: 0, mask: 1)])
        let neutralPixels = try render(neutral, snapshot: snapshot, view: identifier(1), layerMask: 1,
                                       device: device, size: 128).pixels
        let emissivePixels = try render(emissive, snapshot: snapshot, view: identifier(1), layerMask: 1,
                                        device: device, size: 128).pixels
        XCTAssertGreaterThan(countDominant(emissivePixels, size: 128, channel: 1, leftHalf: true), 100)
        XCTAssertEqual(countDominant(neutralPixels, size: 128, channel: 1, leftHalf: true), 0)
        XCTAssertGreaterThan(centralMeanAbsoluteRGBDifference(neutralPixels, emissivePixels,
                                                              size: 128, regionSize: 32), 30)
    }

    func testMetalPathAppliesDistinctPerViewDirectionalLightColorsWhenDeviceIsAvailable() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for directional-light image validation.")
        }
        let meshID = identifier(25)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.95, 0.95]))]
        )
        let redLight = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                                                 linearColor: [1, 0, 0], intensity: 4))
        let blueLight = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                                                  linearColor: [0, 0, 1], intensity: 4))
        let snapshot = makeSnapshot(
            views: [makeView(1, directionalLight: redLight), makeView(2, directionalLight: blueLight)],
            instances: [makeInstance(30, mesh: meshID.rawValue, x: 0, mask: .max)]
        )
        let redFrame = try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: .max,
                                  device: device, size: 128)
        let blueFrame = try render(renderer, snapshot: snapshot, view: identifier(2), layerMask: .max,
                                   device: device, size: 128)

        XCTAssertGreaterThan(countDominant(redFrame.pixels, size: 128, channel: 2, leftHalf: true), 100)
        XCTAssertEqual(countDominant(redFrame.pixels, size: 128, channel: 0, leftHalf: true), 0)
        XCTAssertGreaterThan(countDominant(blueFrame.pixels, size: 128, channel: 0, leftHalf: true), 100)
        XCTAssertEqual(countDominant(blueFrame.pixels, size: 128, channel: 2, leftHalf: true), 0)
    }

    func testMetalPathRendersSelectedGenericSceneLODWhenDeviceIsAvailable() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for scene LOD image validation.")
        }
        let fullID = identifier(31), coarseID = identifier(32)
        let fullMesh = makeQuad(color: [0.95, 0.04, 0.03])
        let coarseMesh = makeTriangle(color: [0.03, 0.9, 0.06])
        let group = try XCTUnwrap(makeLODGroup(full: fullID.rawValue, coarse: coarseID.rawValue,
                                               error: 0.8))
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: fullID, mesh: fullMesh),
                     SceneRenderMesh(identifier: coarseID, mesh: coarseMesh)],
            lodGroups: [group]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                    instances: [makeInstance(20, mesh: fullID.rawValue, x: 0, mask: 1)])

        let fullDetailFrame = try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: 1,
                                         device: device, size: 128)
        XCTAssertGreaterThan(countDominant(fullDetailFrame.pixels, size: 128, channel: 2, leftHalf: false), 100)
        XCTAssertEqual(countDominant(fullDetailFrame.pixels, size: 128, channel: 1, leftHalf: false), 0)

        let coarseFrame = try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: 1,
                                     device: device, size: 128, maximumProjectedErrorPixels: 64)
        XCTAssertEqual(coarseFrame.statistics.submittedInstances, 1)
        XCTAssertEqual(coarseFrame.statistics.drawCalls, 1)
        XCTAssertEqual(fullDetailFrame.statistics.submittedTriangles, fullMesh.indices.count / 3)
        XCTAssertEqual(coarseFrame.statistics.submittedTriangles, coarseMesh.indices.count / 3)
        XCTAssertGreaterThan(countDominant(coarseFrame.pixels, size: 128, channel: 1, leftHalf: false), 100)
        XCTAssertEqual(countDominant(coarseFrame.pixels, size: 128, channel: 2, leftHalf: false), 0)

        // The middle distance meets the hard 36 px ceiling but lacks 10% entry headroom.
        func triangles(_ distance: Double, id: UInt64 = 20, limit: Float = 36) throws -> Int {
            let scene = makeSnapshot(views: [makeView(1)], instances: [
                makeInstance(id, mesh: fullID.rawValue, x: 0, mask: 1, z: -distance)
            ])
            return try render(renderer, snapshot: scene, view: identifier(1), layerMask: 1,
                              device: device, size: 128, maximumProjectedErrorPixels: limit)
                .statistics.submittedTriangles
        }
        let route = [4.7, 5, 4.7, 5, 5.5, 5, 4.7]
        XCTAssertEqual(try route.map { try triangles($0) }, [2, 1, 2, 1, 1, 1, 2])
        renderer.setLODHistoryView(identifier(1))
        XCTAssertEqual(try route.map { try triangles($0) }, [2, 2, 2, 2, 1, 1, 2])
        XCTAssertThrowsError(try triangles(5.5, limit: .nan))
        XCTAssertEqual(try triangles(5), 2)
        XCTAssertEqual(try triangles(5, id: 21), 1)
        XCTAssertEqual(try triangles(4.7), 2)
        renderer.setLODHistoryView(identifier(1))
        XCTAssertEqual(try triangles(5), 1)
        renderer.setLODHistoryView(nil)
        XCTAssertEqual(try triangles(4.7), 2)
        XCTAssertEqual(try triangles(5), 1)
    }

    func testMetalPathKeepsFullLODWhenLargeOriginMakesFloatRoundingVisible() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for large-origin LOD validation.")
        }
        let fullID = identifier(41), coarseID = identifier(42)
        let fullMesh = makeOffsetQuad(color: [0.95, 0.04, 0.03], xOffset: 3.9)
        let coarseMesh = makeOffsetTriangle(color: [0.95, 0.04, 0.03], xOffset: 4.4)
        let group = try XCTUnwrap(makeLODGroup(full: fullID, coarse: coarseID, error: 0.5))
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: fullID, mesh: fullMesh),
                     SceneRenderMesh(identifier: coarseID, mesh: coarseMesh)],
            lodGroups: [group]
        )
        let largeCoordinate = 100_000_000.0
        let snapshot = makeSnapshot(
            views: [makeView(1, cameraX: largeCoordinate, maximumAxisOffsetMeters: 200_000_000)],
            instances: [makeInstance(20, mesh: fullID.rawValue, x: largeCoordinate,
                                     mask: 1, z: -90)]
        )

        let budgetedFrame = try render(renderer, snapshot: snapshot, view: identifier(1), layerMask: 1,
                                       device: device, size: 128,
                                       maximumProjectedErrorPixels: 1)
        XCTAssertEqual(budgetedFrame.statistics.submittedTriangles, fullMesh.indices.count / 3)
    }

    func testHeapSnapshotsTrackActualGenerationsWithoutChangingReservations() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let budget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 4 * 1_024 * 1_024)
        var original: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, residencyBudget: budget)
        let nativeAlignment: Int = try {
            let current = try XCTUnwrap(original)
            let reported = [current.colorTexture, current.depthTexture].map { texture in
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat,
                    width: texture.width, height: texture.height, mipmapped: false)
                descriptor.usage = texture.usage
                descriptor.storageMode = texture.storageMode
                descriptor.hazardTrackingMode = texture.hazardTrackingMode
                return device.heapTextureSizeAndAlign(descriptor: descriptor).align
            }
            return try XCTUnwrap(reported.max())
        }()
        XCTAssertEqual(original?.maximumTextureAlignment, nativeAlignment)
        XCTAssertEqual(original?.heapSnapshot(alignment: nativeAlignment)?.requestedAlignment, nativeAlignment)
        let first = try XCTUnwrap(original?.heapSnapshot(alignment: 256))
        XCTAssertEqual(first.requestedAlignment, 256)
        XCTAssertEqual(first.plannedHeapBytes, original?.plannedHeapByteCount)
        XCTAssertEqual(first.reservedHeapBytes, original?.allocatedByteCount)
        XCTAssertGreaterThanOrEqual(first.heapSizeBytes, first.usedSizeBytes)
        XCTAssertGreaterThanOrEqual(first.heapSizeBytes, first.largestAvailableAllocationBytes)
        XCTAssertGreaterThan(first.usedSizeBytes, 0)
        XCTAssertNil(original?.heapSnapshot(alignment: 0))
        XCTAssertNil(original?.heapSnapshot(alignment: 3))
        XCTAssertNil(original?.heapSnapshot(alignment: Int.max))
        var replacement: SceneSnapshotRenderTargetSet? = try XCTUnwrap(original).resized(width: 96, height: 96)
        let second = try XCTUnwrap(replacement?.heapSnapshot(alignment: 256))
        XCTAssertEqual(budget.reservedByteCount, first.reservedHeapBytes + second.reservedHeapBytes)
        XCTAssertEqual(budget.peakReservedByteCount, budget.reservedByteCount)
        print("Target heaps device=\(device.name) alignment=256 " +
              "first=\(first.heapSizeBytes)/\(first.usedSizeBytes)/\(first.currentAllocatedSizeBytes)/\(first.largestAvailableAllocationBytes) " +
              "replacement=\(second.heapSizeBytes)/\(second.usedSizeBytes)/\(second.currentAllocatedSizeBytes)/\(second.largestAvailableAllocationBytes) " +
              "overlapReserved=\(budget.reservedByteCount)")
        original = nil
        XCTAssertEqual(budget.reservedByteCount, second.reservedHeapBytes)
        replacement = nil
        XCTAssertEqual(budget.reservedByteCount, 0)
    }

    func testGraphTargetGenerationRendersResizesAndFollowsFrameLifetime() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for graph target image validation.")
        }
        let meshID = identifier(7)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.04, 0.03]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1, mask: 1)],
                                    instances: [makeInstance(20, mesh: meshID.rawValue, x: 0, mask: 1)])
        let residencyBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
        var targets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 128, height: 128, allocationBudgetBytes: 1_048_576,
            residencyBudget: residencyBudget
        )
        let originalAllocationByteCount = try XCTUnwrap(targets).allocatedByteCount
        let weakTargets = WeakTargetSetReference(targets)
        XCTAssertEqual(targets?.logicalByteCount, 128 * 128 * 8)
        XCTAssertLessThanOrEqual(targets!.allocatedByteCount, targets!.allocationBudgetBytes)
        XCTAssertEqual(residencyBudget.reservedByteCount, targets!.allocatedByteCount)
        XCTAssertTrue(try targets!.resized(width: 128, height: 128) === targets)
        let resized = try targets!.resized(width: 96, height: 128)
        XCTAssertEqual(resized.width, 96)
        XCTAssertEqual(resized.height, 128)
        XCTAssertEqual(resized.colorPixelFormat, .bgra8Unorm_srgb)
        XCTAssertEqual(residencyBudget.reservedByteCount,
                       targets!.allocatedByteCount + resized.allocatedByteCount)
        XCTAssertEqual(residencyBudget.peakReservedByteCount, residencyBudget.reservedByteCount)
        let rgbaTargets = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .rgba8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576
        )
        XCTAssertEqual(rgbaTargets.colorTexture.pixelFormat, .rgba8Unorm_srgb)

        XCTAssertThrowsError(try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 0, height: 128, allocationBudgetBytes: 1_048_576
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRenderTargetError, .invalidDimensions)
        }
        XCTAssertThrowsError(try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 128, height: 128, allocationBudgetBytes: 0
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRenderTargetError, .invalidAllocationBudget)
        }

        var color: (any MTLTexture)? = targets!.colorTexture
        let rowBytes = 128 * 4
        let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * 128, options: .storageModeShared))
        var callerPass: MTLRenderPassDescriptor? = targets!.makeRenderPassDescriptor(
            clearColor: MTLClearColorMake(0, 0, 1, 1)
        )
        let mismatchedFrame = try renderer.beginFrame()
        XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                                 renderTargets: targets!,
                                                 pass: resized.makeRenderPassDescriptor(),
                                                 frame: mismatchedFrame)) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .incompatibleRenderTargetSet)
        }
        mismatchedFrame.abandon()
        let frame = try renderer.beginFrame()
        let statistics = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                             renderTargets: targets!, pass: callerPass!, frame: frame)
        XCTAssertEqual(statistics.submittedInstances, 1)
        XCTAssertEqual(statistics.drawCalls, 1)
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: color!, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 128, height: 128, depth: 1),
                      to: readback, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * 128)
        }

        targets = nil
        XCTAssertNotNil(weakTargets.value, "The submitted frame must retain the graph generation.")
        try frame.submit()
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed, frame.error?.localizedDescription ?? "")
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        let pixels = Array(UnsafeBufferPointer(start: bytes, count: rowBytes * 128))
        XCTAssertGreaterThan(countDominant(pixels, size: 128, channel: 2, leftHalf: true), 100)
        XCTAssertEqual(countDominant(pixels, size: 128, channel: 1, leftHalf: true), 0)
        let untouchedCorner = (4 * 128 + 4) * 4
        XCTAssertGreaterThan(pixels[untouchedCorner], 240, "The caller's blue clear color must be preserved.")
        XCTAssertLessThan(pixels[untouchedCorner + 2], 10)
        XCTAssertNil(weakTargets.value)
        XCTAssertEqual(residencyBudget.reservedByteCount,
                       originalAllocationByteCount + resized.allocatedByteCount,
                       "The caller's old texture and pass descriptor keep that generation charged.")
        callerPass = nil
        XCTAssertEqual(residencyBudget.reservedByteCount,
                       originalAllocationByteCount + resized.allocatedByteCount,
                       "The separately retained old color texture keeps its generation charged.")
        color = nil
        XCTAssertEqual(residencyBudget.reservedByteCount, resized.allocatedByteCount)

        let detachedBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
        var detachedTargets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576,
            residencyBudget: detachedBudget
        )
        let weakDetachedTargets = WeakTargetSetReference(detachedTargets)
        let detachedAllocatedBytes = try XCTUnwrap(detachedTargets).allocatedByteCount
        var detachedTexture: (any MTLTexture)? = detachedTargets?.colorTexture
        var detachedPass: MTLRenderPassDescriptor? = detachedTargets?.makeRenderPassDescriptor()
        var detachedHeap: (any MTLHeap)? = detachedTexture?.heap
        XCTAssertNotNil(detachedTexture)
        XCTAssertNotNil(detachedPass)
        XCTAssertNotNil(detachedHeap)
        detachedTargets = nil
        XCTAssertNil(weakDetachedTargets.value)
        XCTAssertEqual(detachedBudget.reservedByteCount, detachedAllocatedBytes)
        detachedTexture = nil
        XCTAssertEqual(detachedBudget.reservedByteCount, detachedAllocatedBytes,
                       "The render-pass descriptor still retains the target textures.")
        XCTAssertNil(detachedTexture)
        detachedPass = nil
        XCTAssertNil(detachedPass)
        XCTAssertEqual(detachedBudget.reservedByteCount, detachedAllocatedBytes,
                       "The retained Metal heap keeps the target reservation alive.")
        detachedHeap = nil
        XCTAssertEqual(detachedBudget.reservedByteCount, 0)

        let abandonedBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
        var abandonedTargets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576,
            residencyBudget: abandonedBudget
        )
        let weakAbandonedTargets = WeakTargetSetReference(abandonedTargets)
        let abandonedBytes = try XCTUnwrap(abandonedTargets).allocatedByteCount
        let abandonedFrame = try renderer.beginFrame()
        _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                renderTargets: try XCTUnwrap(abandonedTargets), frame: abandonedFrame)
        abandonedTargets = nil
        XCTAssertEqual(abandonedBudget.reservedByteCount, abandonedBytes)
        abandonedFrame.abandon()
        abandonedFrame.abandon()
        XCTAssertEqual(abandonedFrame.status, .notEnqueued)
        XCTAssertNil(weakAbandonedTargets.value)
        XCTAssertEqual(abandonedBudget.reservedByteCount, 0,
                       "Abandoning an unsubmitted frame releases its graph generation promptly.")
        XCTAssertThrowsError(try abandonedFrame.submit()) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .frameTerminated)
        }
    }

    func testGraphTargetResidencyPressureRejectsOvercommitAndRecoversAfterCleanup() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for graph target residency lifecycle validation.")
        }

        let probeBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
        XCTAssertEqual(probeBudget.reservedByteCount, 0, "The allocation probe starts at the empty baseline.")
        var probe: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576,
            residencyBudget: probeBudget
        )
        let deviceReportedTargetBytes = try XCTUnwrap(probe).allocatedByteCount
        XCTAssertGreaterThanOrEqual(deviceReportedTargetBytes, try XCTUnwrap(probe).logicalByteCount)
        XCTAssertEqual(probeBudget.reservedByteCount, deviceReportedTargetBytes)
        probe = nil
        XCTAssertEqual(probeBudget.reservedByteCount, 0, "The probe target must return to the pre-allocation baseline.")

        let constrainedBudget = try SceneSnapshotRenderTargetResidencyBudget(
            maximumByteCount: deviceReportedTargetBytes
        )
        XCTAssertEqual(constrainedBudget.reservedByteCount, 0, "The constrained scenario starts at the empty baseline.")
        var target: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576,
            residencyBudget: constrainedBudget
        )
        let chargedBytes = try XCTUnwrap(target).allocatedByteCount
        XCTAssertEqual(chargedBytes, deviceReportedTargetBytes,
                       "Repeat the same device, format, and extent used to measure the charge.")
        XCTAssertEqual(constrainedBudget.reservedByteCount, chargedBytes)

        var retainedColorTexture: (any MTLTexture)? = target?.colorTexture
        target = nil
        XCTAssertNotNil(retainedColorTexture)
        XCTAssertEqual(constrainedBudget.reservedByteCount, chargedBytes,
                       "Retaining a target texture must keep its heap reservation charged.")
        XCTAssertThrowsError(try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: 1_048_576,
            residencyBudget: constrainedBudget
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRenderTargetError,
                           .residencyBudgetExceeded(limit: deviceReportedTargetBytes))
        }
        XCTAssertEqual(constrainedBudget.reservedByteCount, chargedBytes,
                       "A refused allocation must leave the existing charge intact.")

        retainedColorTexture = nil
        XCTAssertEqual(constrainedBudget.reservedByteCount, 0,
                       "Dropping the last retained target texture must restore the baseline.")
        var retry: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576,
            residencyBudget: constrainedBudget
        )
        XCTAssertEqual(try XCTUnwrap(retry).allocatedByteCount, chargedBytes)
        XCTAssertEqual(constrainedBudget.reservedByteCount, chargedBytes)
        retry = nil
        XCTAssertEqual(constrainedBudget.reservedByteCount, 0,
                       "Retry teardown must return to the same zero-reservation baseline.")
    }

    /// Runs 16 cycles normally. Set AEGIS_RESIZE_STRESS_SECONDS=180 for a timed,
    /// offscreen M1 Max diagnostic. Pressure below is a target-budget limit,
    /// not an induced macOS memory-pressure event.
    func testRepeatedGraphTargetResizeBudgetPressureAndRecovery() throws {
        try exerciseResizePressure(scheduled: false)
    }

    func testScheduledResizePressureAndResolveRecovery() throws {
        try exerciseResizePressure(scheduled: true)
    }

    private func exerciseResizePressure(scheduled: Bool) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let gate = device.makeSharedEvent() else {
            throw XCTSkip("Metal and shared events are required for resize stress.")
        }
        let longRun = ProcessInfo.processInfo.environment["AEGIS_RESIZE_STRESS_SECONDS"] == "180"
        let allocationLimit = 1_048_576
        let probeBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: allocationLimit)
        func measureTarget(_ extent: Int) throws -> Int {
            var target: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
                device: device, colorPixelFormat: .bgra8Unorm_srgb, width: extent, height: extent,
                allocationBudgetBytes: allocationLimit, residencyBudget: probeBudget)
            let bytes = try XCTUnwrap(target).allocatedByteCount
            target = nil
            return bytes
        }
        let smallBytes = try measureTarget(64)
        let largeBytes = try measureTarget(96)
        XCTAssertEqual(probeBudget.reservedByteCount, 0)
        let residencyLimit = smallBytes + largeBytes
        let budget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: residencyLimit)
        let meshID = identifier(7)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.04, 0.03]))])
        let snapshot = makeSnapshot(views: [makeView(1, mask: 1)],
                                    instances: [makeInstance(20, mesh: meshID.rawValue, x: 0, mask: 1)])
        func encodeGeneration(_ targets: SceneSnapshotRenderTargetSet, frame: SceneSnapshotFrame) throws {
            if scheduled {
                let output = try XCTUnwrap(makeTarget(device: device, format: .bgra8Unorm_srgb, size: 64))
                _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                                 renderTargets: targets, pass: targets.makeRenderPassDescriptor(),
                                                 frame: frame)
                try renderer.encodeResolve(renderTargets: targets, to: output, frame: frame)
            } else {
                _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                        renderTargets: targets, frame: frame)
            }
        }
        let before = MetalMemorySample(device: device)
        var peakMetalBytes = before.metalAllocatedBytes
        var peakProcessBytes = before.processPhysicalFootprintBytes ?? 0
        var cycles = 0
        var delayedReleases = 0
        var longestObservedWait = 0.0
        // Metal textures and heaps can outlive the renderer's completion callback.
        // Keep the full charge until those owners actually release their references.
        func requireReservation(_ expected: Int) throws {
            let initial = budget.reservedByteCount
            if initial != expected {
                XCTAssertGreaterThan(initial, expected)
                delayedReleases += 1
                let start = ProcessInfo.processInfo.systemUptime
                while budget.reservedByteCount > expected, ProcessInfo.processInfo.systemUptime - start < 1 {
                    Thread.sleep(forTimeInterval: 0.0001)
                }
                longestObservedWait = max(longestObservedWait, ProcessInfo.processInfo.systemUptime - start)
            }
            guard budget.reservedByteCount == expected else {
                throw RenderError.badCommand("Resize did not recover to the expected reservation of \(expected) bytes")
            }
        }
        var lastReport = ProcessInfo.processInfo.systemUptime
        let started = lastReport
        let maximumCycles = 1_000_000
        func sample() {
            let current = MetalMemorySample(device: device)
            peakMetalBytes = max(peakMetalBytes, current.metalAllocatedBytes)
            peakProcessBytes = max(peakProcessBytes, current.processPhysicalFootprintBytes ?? 0)
        }
        while cycles < maximumCycles && (longRun ? ProcessInfo.processInfo.systemUptime - started < 180 : cycles < 16) {
            try autoreleasepool {
                let nextGate = UInt64(cycles + 1)
                defer { gate.signaledValue = nextGate }
                var original: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
                    device: device, colorPixelFormat: .bgra8Unorm_srgb, width: 64, height: 64,
                    allocationBudgetBytes: allocationLimit, residencyBudget: budget)
                let frame = try renderer.beginFrame()
                try frame.wait(for: gate, value: nextGate)
                try encodeGeneration(XCTUnwrap(original), frame: frame)
                try frame.submit()
                var resized: SceneSnapshotRenderTargetSet? = try XCTUnwrap(original).resized(width: 96, height: 96)
                original = nil
                XCTAssertEqual(budget.reservedByteCount, residencyLimit)
                XCTAssertThrowsError(try XCTUnwrap(resized).resized(width: 64, height: 64)) { error in
                    XCTAssertEqual(error as? SceneSnapshotRenderTargetError,
                                   .residencyBudgetExceeded(limit: residencyLimit))
                }
                XCTAssertEqual(budget.reservedByteCount, residencyLimit)
                sample()
                gate.signaledValue = nextGate
                try frame.waitUntilCompleted()
                XCTAssertEqual(frame.status, .completed)
                try requireReservation(largeBytes)
                var retry: SceneSnapshotRenderTargetSet? = try XCTUnwrap(resized).resized(width: 64, height: 64)
                XCTAssertEqual(budget.reservedByteCount, residencyLimit)
                let retryFrame = try renderer.beginFrame()
                try encodeGeneration(XCTUnwrap(retry), frame: retryFrame)
                try retryFrame.submit()
                try retryFrame.waitUntilCompleted()
                XCTAssertEqual(retryFrame.status, .completed)
                resized = nil
                retry = nil
            }
            try requireReservation(0)
            sample()
            cycles += 1
            let now = ProcessInfo.processInfo.systemUptime
            if longRun && now - lastReport >= 30 {
                print("Resize budget replay elapsed=\(Int(now - started))s cycles=\(cycles) peakReservation=\(budget.peakReservedByteCount) peakMetal=\(peakMetalBytes) peakProcess=\(peakProcessBytes)")
                lastReport = now
            }
        }
        let after = MetalMemorySample(device: device)
        XCTAssertGreaterThan(cycles, 0)
        XCTAssertEqual(budget.peakReservedByteCount, residencyLimit)
        XCTAssertEqual(budget.reservedByteCount, 0)
        if longRun { XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 180) }
        print("Resize budget replay device=\(device.name) seconds=\(ProcessInfo.processInfo.systemUptime - started) cycles=\(cycles) delayedReleases=\(delayedReleases) maxWaitMS=\(longestObservedWait * 1000) reservationPeak=\(budget.peakReservedByteCount) reservationEnd=\(budget.reservedByteCount) metalBefore=\(before.metalAllocatedBytes) metalPeak=\(peakMetalBytes) metalEnd=\(after.metalAllocatedBytes) processBefore=\(before.processPhysicalFootprintBytes.map(String.init) ?? "unavailable") processPeak=\(peakProcessBytes) processEnd=\(after.processPhysicalFootprintBytes.map(String.init) ?? "unavailable")")
    }

    /// Windowless lifecycle diagnostic. Set AEGIS_TEST_WARMED_LIFECYCLE=1 to run
    /// four warm-up sessions and 32 measured sessions on a physical Metal device.
    @MainActor
    func testWarmedGenericHostSessionRetirementAndResize() async throws {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_WARMED_LIFECYCLE"] == "1" else {
            throw XCTSkip("Set AEGIS_TEST_WARMED_LIFECYCLE=1 for the warmed Metal lifecycle diagnostic.")
        }
        guard let device = MTLCreateSystemDefaultDevice(), let gate = device.makeSharedEvent() else {
            throw XCTSkip("Metal and shared events are required for the lifecycle diagnostic.")
        }
        let meshID = identifier(7)
        let snapshot = makeSnapshot(views: [makeView(1, mask: 1)],
                                    instances: [makeInstance(20, mesh: meshID.rawValue, x: 0, mask: 1)])
        var gateValue: UInt64 = 0
        var totalRetired: UInt64 = 0
        var maximumPending = 0
        let warmups = 4
        let measuredSessions = 32
        var baseline: MetalMemorySample?
        var last: MetalMemorySample?
        var peakMetal = 0
        var peakProcess: UInt64 = 0
        weak var lastRenderer: SceneSnapshotRenderer?
        func runSession() async throws -> (SceneSnapshotRenderTargetResidencyBudget, NativeFrameSubmissionMetrics) {
            let runtime = try makeNativeSnapshotRuntime(configuration: .nativeLab,
                rendererSubsystem: EngineSubsystem(identifier: "renderer", start: {}, stop: {}))
            let lifecycle = NativeHostLifecycle(runtime: runtime)
            try lifecycle.start()
            let job = try runtime.submitJob(estimatedMemoryBytes: 64) { 42 }
            let result = try await job.value()
            XCTAssertEqual(result, 42)
            let renderer = try SceneSnapshotRenderer(
                device: device, color: .bgra8Unorm_srgb,
                meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.04, 0.03]))])
            lastRenderer = renderer
            let rendererHandle = try runtime.retainResource(renderer)
            let budget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
            var targets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
                device: device, colorPixelFormat: .bgra8Unorm_srgb, width: 64, height: 64,
                allocationBudgetBytes: 1_048_576, residencyBudget: budget)
            let submissions = lifecycle.submissions
            func submit(_ target: SceneSnapshotRenderTargetSet, waitingFor value: UInt64?) throws -> SceneSnapshotFrame {
                let ticket = try XCTUnwrap(submissions.reserve())
                let frame = try renderer.beginFrame()
                if let value { try frame.wait(for: gate, value: value) }
                _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                        renderTargets: target, frame: frame)
                guard try submissions.submit(ticket, committing: { try frame.submit() }) else {
                    frame.abandon()
                    throw SceneSnapshotRendererError.frameTerminated
                }
                try frame.addCompletedHandler { _, _ in submissions.complete(ticket) }
                return frame
            }
            let first = try submit(XCTUnwrap(targets), waitingFor: nil)
            try first.waitUntilCompleted()
            XCTAssertEqual(first.status, .completed)
            // Renderer retirement can precede the host completion callback.
            let deadline = ContinuousClock.now + .seconds(2)
            while !submissions.canReplaceTargetGeneration && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertTrue(submissions.canReplaceTargetGeneration)
            targets = try XCTUnwrap(targets).resized(width: 96, height: 96)
            gateValue += 1
            let currentGate = gateValue
            defer { gate.signaledValue = max(gate.signaledValue, currentGate) }
            let second = try submit(XCTUnwrap(targets), waitingFor: currentGate)
            XCTAssertFalse(submissions.canReplaceTargetGeneration)
            XCTAssertEqual(submissions.metrics.pendingCount, 1)
            guard case .waitingForFrames = await lifecycle.shutdown(timeout: 0) else {
                gate.signaledValue = currentGate
                XCTFail("The held GPU command must prevent resource shutdown")
                throw SceneSnapshotRendererError.frameTerminated
            }
            XCTAssertNotNil(rendererHandle.resource)
            XCTAssertEqual(runtime.ownedResourceCount, 1)
            XCTAssertNil(submissions.reserve())
            XCTAssertThrowsError(try runtime.submitJob(estimatedMemoryBytes: 64) { 0 })
            gate.signaledValue = currentGate
            try second.waitUntilCompleted()
            XCTAssertEqual(second.status, .completed)
            guard case let .stopped(released, metrics, jobs) = await lifecycle.shutdown(timeout: 2) else {
                XCTFail("Session did not finish after the GPU command retired")
                throw SceneSnapshotRendererError.frameTerminated
            }
            XCTAssertEqual(released, 1)
            let drained = try XCTUnwrap(jobs)
            XCTAssertEqual(drained.succeededCount, 1)
            XCTAssertEqual(drained.queuedJobCount, 0)
            XCTAssertEqual(drained.runningJobCount, 0)
            XCTAssertEqual(drained.reservedMemoryBytes, 0)
            XCTAssertEqual(metrics.submittedCount, 2)
            XCTAssertEqual(metrics.retiredCount, 2)
            XCTAssertEqual(metrics.pendingCount, 0)
            XCTAssertEqual(metrics.reservedCount, 0)
            XCTAssertEqual(metrics.failedCommitCount, 0)
            XCTAssertTrue(metrics.isClosed)
            XCTAssertNil(rendererHandle.resource)
            XCTAssertEqual(runtime.ownedResourceCount, 0)
            targets = nil
            return (budget, metrics)
        }
        for sessionIndex in 0..<(warmups + measuredSessions) {
            let (budget, metrics) = try await runSession()
            // Sample outside the session scope, after local frame and renderer owners retire.
            let deadline = ContinuousClock.now + .seconds(2)
            while (budget.reservedByteCount != 0 || lastRenderer != nil) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertNil(lastRenderer)
            XCTAssertEqual(budget.reservedByteCount, 0)
            if sessionIndex >= warmups {
                let memory = MetalMemorySample(device: device)
                if baseline == nil { baseline = memory }
                last = memory
                totalRetired += metrics.retiredCount
                maximumPending = max(maximumPending, metrics.peakPendingCount)
                peakMetal = max(peakMetal, memory.metalAllocatedBytes)
                peakProcess = max(peakProcess, memory.processPhysicalFootprintBytes ?? 0)
            }
        }
        let initial = try XCTUnwrap(baseline)
        let final = try XCTUnwrap(last)
        XCTAssertEqual(totalRetired, UInt64(measuredSessions * 2))
        print("Warmed generic host lifecycle device=\(device.name) warmupSessions=\(warmups) measuredSessions=\(measuredSessions) retired=\(totalRetired) peakPending=\(maximumPending) liveResourcesEnd=0 targetReservationsEnd=0 metalFirst=\(initial.metalAllocatedBytes) metalPeak=\(peakMetal) metalLast=\(final.metalAllocatedBytes) processFirst=\(initial.processPhysicalFootprintBytes.map(String.init) ?? "unavailable") processPeak=\(peakProcess) processLast=\(final.processPhysicalFootprintBytes.map(String.init) ?? "unavailable")")
    }

    func testScheduledResolveBindsBothMetalReadbacksToTheSubmittedFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device for paired readback.") }
        let size = 128
        let format = MTLPixelFormat.rgba8Unorm_srgb
        let meshID = identifier(25)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: format,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.95, 0.95]))]
        )
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: format,
                                                       width: size, height: size, allocationBudgetBytes: 1_048_576)
        let output = try XCTUnwrap(makeTarget(device: device, format: format, size: size))
        XCTAssertFalse(targets.colorTexture === output)
        // Only the route clock and metadata are synthetic. No presented events are injected.
        let collector = try NativeFrameDiagnosticCollector(metadata: .init(
            evidenceScope: .synthetic, hostProfile: .synthetic,
            source: .init(commit: String(repeating: "a", count: 40), buildID: "synthetic-fixed-resolve-v1",
                          binarySHA256: String(repeating: "b", count: 64), toolchain: "synthetic"),
            hardwareReportSHA256: String(repeating: "c", count: 64), routeSHA256: String(repeating: "d", count: 64),
            workloadSHA256: String(repeating: "e", count: 64),
            target: .init(targetFPS: 60, outputMode: .native, internalWidth: size, internalHeight: size,
                          outputWidth: size, outputHeight: size)), limits: .init(maximumRequests: 2))
        var hashes: [String] = []
        for (step, channel) in [0, 2].enumerated() {
            let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                                                  linearColor: channel == 0 ? [1, 0, 0] : [0, 0, 1],
                                                                  intensity: 4))
            let snapshot = makeSnapshot(frameIdentifier: UInt64(101 + step), views: [makeView(1, directionalLight: light)],
                                        instances: [makeInstance(30, mesh: meshID.rawValue, x: 0, mask: .max)])
            let start = ProcessInfo.processInfo.systemUptime
            let frame = try renderer.beginFrame()
            let stats = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1),
                                                      renderTargets: targets, pass: targets.makeRenderPassDescriptor(),
                                                      frame: frame)
            try renderer.encodeResolve(renderTargets: targets, to: output, frame: frame)
            let receipt = try XCTUnwrap(collector.recordFreshRender(
                routeFrameID: stats.frameIdentifier, elapsedSeconds: 60 + Double(step) / 60,
                cpuStartSeconds: start, cpuEndSeconds: nil, internalWidth: targets.width, internalHeight: targets.height,
                outputWidth: output.width, outputHeight: output.height, drawableWidth: output.width,
                drawableHeight: output.height, internalPixelSHA256: nil, outputPixelSHA256: nil))
            let copies = try frame.withBlitCommandEncoder { blit in
                try [targets.colorTexture, output].map { texture in
                    let rowBytes = texture.width * 4
                    let buffer = try XCTUnwrap(device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared))
                    blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                              to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                              destinationBytesPerImage: rowBytes * texture.height)
                    return (identity: receipt.frame, width: texture.width, height: texture.height, buffer: buffer)
                }
            }
            try frame.submit()
            let end = ProcessInfo.processInfo.systemUptime
            XCTAssertTrue(collector.resolveFreshRender(receipt.frame, outcome: .committed(cpuEndSeconds: end)))
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            XCTAssertTrue(collector.recordGPUCompletion(for: receipt.frame, startSeconds: frame.gpuStartTime,
                                                        endSeconds: frame.gpuEndTime))
            let pixels = copies.map { Data(bytes: $0.buffer.contents(), count: $0.width * $0.height * 4) }
            XCTAssertEqual(pixels[0], pixels[1])
            XCTAssertGreaterThan(countDominant(Array(pixels[1]), size: size, channel: channel, leftHalf: true), 100)
            let samples = zip(copies, pixels).map { copy, data in
                NativeFrameDiagnosticCollector.FixedPixelSample(
                    frame: copy.identity, width: copy.width, height: copy.height,
                    sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
            }
            XCTAssertTrue(collector.recordFixedPixelPair(internalSample: samples[0], outputSample: samples[1]))
            hashes.append(samples[0].sha256)
        }
        XCTAssertEqual(Set(hashes).count, 2)
        let report = try XCTUnwrap(collector.finish())
        XCTAssertEqual(report.missingPixelDigests, 0)
        XCTAssertEqual(report.callbacksReceived, 0)
        XCTAssertFalse(report.captureEvidenceComplete)
        let ledger = try XCTUnwrap(report.ledgerJSONL)
        let rows = try String(decoding: ledger, as: UTF8.self).split(separator: "\n").map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }.filter { $0["type"] as? String == "render" }
        XCTAssertEqual(rows.compactMap { $0["routeFrameId"] as? String }, ["route-101", "route-102"])
        XCTAssertEqual(rows.compactMap { $0["internalPixelSha256"] as? String }, hashes)
        XCTAssertEqual(rows.compactMap { $0["outputPixelSha256"] as? String }, hashes)
        print("Synthetic fixed resolve device=\(device.name) RGBA8=\(size)x\(size) route-101=\(hashes[0]) "
              + "route-102=\(hashes[1]) callbacks=\(report.callbacksReceived) complete=\(report.captureEvidenceComplete)")
    }

    func testSnapshotRendererRepeatedFramesCompleteWithOneResidentTarget() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for repeated headless frame validation.")
        }
        let frameCount = 24
        let meshID = identifier(201)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.95, 0.04, 0.03]))]
        )
        let views = [makeView(1, mask: 1)]
        let instances = [makeInstance(202, mesh: meshID.rawValue, x: 0, mask: 1)]
        let residencyBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
        XCTAssertEqual(residencyBudget.reservedByteCount, 0)
        var targets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: 1_048_576,
            residencyBudget: residencyBudget
        )
        let weakTargets = WeakTargetSetReference(targets)
        let targetBytes = try XCTUnwrap(targets).allocatedByteCount
        XCTAssertEqual(residencyBudget.reservedByteCount, targetBytes)
        let rowBytes = 64 * 4
        let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * 64, options: .storageModeShared))
        var completedFrameCount = 0

        for frameIndex in 0..<frameCount {
            let snapshot = makeSnapshot(frameIdentifier: UInt64(10_000 + frameIndex),
                                        views: views, instances: instances)
            let frameTargets = try XCTUnwrap(targets)
            let frame = try renderer.beginFrame()
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                    renderTargets: frameTargets,
                                    pass: frameTargets.makeRenderPassDescriptor(), frame: frame)
            try frame.withBlitCommandEncoder { blit in
                blit.copy(from: frameTargets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: 64, height: 64, depth: 1),
                          to: readback, destinationOffset: 0,
                          destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * 64)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed, frame.error?.localizedDescription ?? "")
            completedFrameCount += 1

            let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
            let pixels = Array(UnsafeBufferPointer(start: bytes, count: rowBytes * 64))
            XCTAssertGreaterThan(countDominant(pixels, size: 64, channel: 2, leftHalf: false), 20,
                                 "Every completed frame must contain the synthetic red mesh.")
            XCTAssertEqual(residencyBudget.reservedByteCount, targetBytes,
                           "Repeated frames must reuse the same target reservation.")
        }

        XCTAssertEqual(completedFrameCount, frameCount, "Every submitted synthetic frame must complete.")
        XCTAssertEqual(residencyBudget.peakReservedByteCount, targetBytes,
                       "Repeated rendering must not grow graph target reservations.")
        var retainedColorTexture: (any MTLTexture)? = targets?.colorTexture
        targets = nil
        XCTAssertNil(weakTargets.value, "The target set owner should be released after all frames complete.")
        XCTAssertNotNil(retainedColorTexture)
        XCTAssertEqual(residencyBudget.reservedByteCount, targetBytes,
                       "The retained texture control must keep its target reservation alive.")
        retainedColorTexture = nil
        XCTAssertEqual(residencyBudget.reservedByteCount, 0,
                       "The final frame target teardown must restore the empty baseline.")

        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        print("Synthetic frame lifecycle: fixture=scene-snapshot-repeated-frames-v1 revision=\(revision) device=\(device.name) resolution=64x64 frames=\(completedFrameCount) targetHeapBytes=\(targetBytes) peakReservedTargetBytes=\(residencyBudget.peakReservedByteCount) finalReservedTargetBytes=\(residencyBudget.reservedByteCount)")
    }

    func testSnapshotRendererOverlappingFramesRetainAndRetireDistinctTargets() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for overlapping headless frame validation.")
        }
        guard let event = device.makeSharedEvent() else {
            throw XCTSkip("Metal shared events are unavailable for deterministic overlapping-frame validation.")
        }
        event.signaledValue = 0
        defer { event.signaledValue = 1 }

        let redMeshID = identifier(211)
        let greenMeshID = identifier(212)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: redMeshID, mesh: makeQuad(color: [0.95, 0.04, 0.03])),
                     SceneRenderMesh(identifier: greenMeshID, mesh: makeQuad(color: [0.03, 0.95, 0.04]))]
        )
        let view = makeView(1, mask: 1)
        let redSnapshot = makeSnapshot(frameIdentifier: 20_001, views: [view],
                                       instances: [makeInstance(221, mesh: redMeshID.rawValue, x: 0, mask: 1)])
        let greenSnapshot = makeSnapshot(frameIdentifier: 20_002, views: [view],
                                         instances: [makeInstance(222, mesh: greenMeshID.rawValue, x: 0, mask: 1)])
        let probeBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
        var probe: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: 1_048_576,
            residencyBudget: probeBudget
        )
        let targetBytes = try XCTUnwrap(probe).allocatedByteCount
        XCTAssertGreaterThan(targetBytes, 0)
        probe = nil
        XCTAssertEqual(probeBudget.reservedByteCount, 0)
        let (aggregateLimit, overflow) = targetBytes.multipliedReportingOverflow(by: 2)
        XCTAssertFalse(overflow)

        let residencyBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: aggregateLimit)
        var redTargets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: 1_048_576,
            residencyBudget: residencyBudget
        )
        var greenTargets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: 1_048_576,
            residencyBudget: residencyBudget
        )
        let redBytes = try XCTUnwrap(redTargets).allocatedByteCount
        let greenBytes = try XCTUnwrap(greenTargets).allocatedByteCount
        XCTAssertEqual(redBytes, targetBytes)
        XCTAssertEqual(greenBytes, targetBytes)
        XCTAssertEqual(residencyBudget.reservedByteCount, aggregateLimit)
        XCTAssertEqual(residencyBudget.peakReservedByteCount, aggregateLimit)

        let rowBytes = 64 * 4
        let redReadback = try XCTUnwrap(device.makeBuffer(length: rowBytes * 64, options: .storageModeShared))
        let greenReadback = try XCTUnwrap(device.makeBuffer(length: rowBytes * 64, options: .storageModeShared))
        let redFrame = try renderer.beginFrame()
        try redFrame.wait(for: event, value: 1)
        _ = try renderer.encode(snapshot: redSnapshot, viewIdentifier: identifier(1), layerMask: 1,
                                renderTargets: try XCTUnwrap(redTargets),
                                pass: try XCTUnwrap(redTargets).makeRenderPassDescriptor(), frame: redFrame)
        try redFrame.withBlitCommandEncoder { blit in
            blit.copy(from: try XCTUnwrap(redTargets).colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 64, height: 64, depth: 1),
                      to: redReadback, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * 64)
        }
        try redFrame.submit()

        let greenFrame = try renderer.beginFrame()
        try greenFrame.wait(for: event, value: 1)
        _ = try renderer.encode(snapshot: greenSnapshot, viewIdentifier: identifier(1), layerMask: 1,
                                renderTargets: try XCTUnwrap(greenTargets),
                                pass: try XCTUnwrap(greenTargets).makeRenderPassDescriptor(), frame: greenFrame)
        try greenFrame.withBlitCommandEncoder { blit in
            blit.copy(from: try XCTUnwrap(greenTargets).colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 64, height: 64, depth: 1),
                      to: greenReadback, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * 64)
        }
        try greenFrame.submit()

        XCTAssertNotEqual(redFrame.status, .completed, "The unsignaled GPU gate must keep the red frame in flight.")
        XCTAssertNotEqual(greenFrame.status, .completed, "The unsignaled GPU gate must keep the green frame in flight.")
        let weakRedTargets = WeakTargetSetReference(redTargets)
        let weakGreenTargets = WeakTargetSetReference(greenTargets)
        redTargets = nil
        greenTargets = nil
        XCTAssertNotNil(weakRedTargets.value, "The pending red frame must retain its render targets.")
        XCTAssertNotNil(weakGreenTargets.value, "The pending green frame must retain its render targets.")
        XCTAssertEqual(residencyBudget.reservedByteCount, aggregateLimit)
        XCTAssertThrowsError(try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: 1_048_576,
            residencyBudget: residencyBudget
        )) { error in
            XCTAssertEqual(error as? SceneSnapshotRenderTargetError,
                           .residencyBudgetExceeded(limit: aggregateLimit))
        }
        XCTAssertEqual(residencyBudget.reservedByteCount, aggregateLimit,
                       "Budget pressure while both frames are pending must not disturb either target.")

        event.signaledValue = 1
        try redFrame.waitUntilCompleted()
        try greenFrame.waitUntilCompleted()
        XCTAssertEqual(redFrame.status, .completed, redFrame.error?.localizedDescription ?? "")
        XCTAssertEqual(greenFrame.status, .completed, greenFrame.error?.localizedDescription ?? "")

        let redBytesOut = redReadback.contents().assumingMemoryBound(to: UInt8.self)
        let greenBytesOut = greenReadback.contents().assumingMemoryBound(to: UInt8.self)
        let redPixels = Array(UnsafeBufferPointer(start: redBytesOut, count: rowBytes * 64))
        let greenPixels = Array(UnsafeBufferPointer(start: greenBytesOut, count: rowBytes * 64))
        XCTAssertGreaterThan(countDominant(redPixels, size: 64, channel: 2, leftHalf: false), 20)
        XCTAssertEqual(countDominant(redPixels, size: 64, channel: 1, leftHalf: false), 0,
                       "The red submission must read back from its own target and buffer.")
        XCTAssertGreaterThan(countDominant(greenPixels, size: 64, channel: 1, leftHalf: false), 20)
        XCTAssertEqual(countDominant(greenPixels, size: 64, channel: 2, leftHalf: false), 0,
                       "The green submission must read back from its own target and buffer.")
        XCTAssertNil(weakRedTargets.value, "Completed red work must retire its graph target.")
        XCTAssertNil(weakGreenTargets.value, "Completed green work must retire its graph target.")
        XCTAssertEqual(residencyBudget.reservedByteCount, 0)

        var reusedTargets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: 1_048_576,
            residencyBudget: residencyBudget
        )
        XCTAssertEqual(try XCTUnwrap(reusedTargets).allocatedByteCount, targetBytes)
        let reuseFrame = try renderer.beginFrame()
        _ = try renderer.encode(snapshot: redSnapshot, viewIdentifier: identifier(1), layerMask: 1,
                                renderTargets: try XCTUnwrap(reusedTargets),
                                pass: try XCTUnwrap(reusedTargets).makeRenderPassDescriptor(), frame: reuseFrame)
        try reuseFrame.withBlitCommandEncoder { blit in
            blit.copy(from: try XCTUnwrap(reusedTargets).colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 64, height: 64, depth: 1),
                      to: redReadback, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * 64)
        }
        try reuseFrame.submit()
        try reuseFrame.waitUntilCompleted()
        XCTAssertEqual(reuseFrame.status, .completed, reuseFrame.error?.localizedDescription ?? "")
        reusedTargets = nil
        XCTAssertEqual(residencyBudget.reservedByteCount, 0,
                       "A fresh render-target generation must also retire after its completed frame.")

        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        print("Synthetic overlapping frames: fixture=scene-snapshot-overlap-v1 revision=\(revision) device=\(device.name) resolution=64x64 frames=2 targetHeapBytes=\(targetBytes) peakReservedTargetBytes=\(residencyBudget.peakReservedByteCount) finalReservedTargetBytes=\(residencyBudget.reservedByteCount) redReadback=red greenReadback=green")
    }

    func testStreamedSectorRetrySwitchesRenderCollisionAndRouteTogether() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for streamed-sector readback.")
        }
        let gate = try XCTUnwrap(device.makeSharedEvent())
        gate.signaledValue = 0
        defer { gate.signaledValue = 1 }
        let origin = try XCTUnwrap(WorldPosition(meters: [1_000_000_000_000, 0, 0]))
        let shifted = try XCTUnwrap(origin.offset(by: [-4, 0, 0]))
        let original = QueryStream.Request(id: 1, origin: origin, residentBytes: 64, generationID: 1)
        let replacement = QueryStream.Request(id: 1, origin: origin, residentBytes: 64, generationID: 2)
        let retryPrepared = expectation(description: "replacement components prepared before admission")
        let originalRetired = expectation(description: "original collision resource owner released")
        let openMesh = makeQuad(color: [0.95, 0.04, 0.03])
        let blockedMesh = makeQuad(color: [0.03, 0.95, 0.04])
        let loader = SectorQueryLoader()
        defer { Task { await loader.release() } }
        let stream = try XCTUnwrap(QueryGeneration.makeValidatedStream(
            maximumSectors: 2, maximumSectorBytes: 64, maximumResidentBytes: 128, maximumConcurrentLoads: 1
        ) { request in
            try await loader.load(request, openMesh: openMesh, blockedMesh: blockedMesh,
                                  retryPrepared: retryPrepared, originalRetired: originalRetired)
        })

        let owner = QueryActivation(stream: stream, sectorID: original.id)
        try await stream.update([original])
        await stream.waitForLoads()
        let initialID = await owner.beginTick(0, requesting: original, relativeTo: origin,
                                              maximumAxisOffsetMeters: 4)?.generation.manifest.generationID
        XCTAssertEqual(initialID, 1)
        try await stream.update([original, replacement])
        await stream.waitForLoads()
        let failure = await stream.loadError(for: replacement)
        XCTAssertEqual(failure as? SectorQueryLoader.Failure, .unavailable)

        try await stream.update([original, replacement], retryFailedLoads: true)
        await fulfillment(of: [retryPrepared], timeout: 10)
        let staged = await stream.payload(for: replacement)
        XCTAssertNil(staged, "Prepared components must stay invisible until admission.")
        let pausedUsage = await stream.usage
        XCTAssertEqual(pausedUsage.residentBytes, 64)
        XCTAssertEqual(pausedUsage.loadingBytes, 64)
        let paused = try submitSector(await owner.beginTick(1, requesting: replacement, relativeTo: shifted,
                                                           maximumAxisOffsetMeters: 4),
                                      tick: 1, device: device)
        let pausedRGB = try paused.readRGB()
        XCTAssertEqual(paused.consumerIDs, [1, 1, 1])
        XCTAssertEqual(paused.frameOrigin, origin)
        XCTAssertGreaterThan(Int(pausedRGB.x), Int(pausedRGB.y) + 20)
        XCTAssertNil(paused.hit)
        XCTAssertEqual(paused.route, .path([[0, 0], [1, 0], [2, 0]]))

        await loader.release()
        await stream.waitForLoads()
        let overlapUsage = await stream.usage
        XCTAssertEqual(overlapUsage.residentBytes, 128)
        XCTAssertEqual(overlapUsage.loadingBytes, 0)
        let ambiguous = await stream.payload(for: original.id)
        XCTAssertNil(ambiguous, "An unqualified sector lookup must never choose between two generations.")

        // Both generations are resident. Only the local-frame limit changes on retry.
        let held = WeakSectorReference(await owner.beginTick(2, requesting: replacement, relativeTo: shifted,
                                                             maximumAxisOffsetMeters: 3))
        let rejected = try submitSector(held.value, tick: 2, device: device, waitFor: gate)
        XCTAssertEqual(rejected.consumerIDs, [1, 1, 1])
        XCTAssertEqual(rejected.frameOrigin, origin)
        XCTAssertNil(rejected.hit)
        XCTAssertEqual(rejected.route, paused.route)

        let next = await owner.beginTick(3, requesting: replacement, relativeTo: shifted,
                                         maximumAxisOffsetMeters: 4)
        XCTAssertEqual(next?.generation.manifest.generationID, 2)
        XCTAssertEqual(next?.frameOrigin, shifted)
        XCTAssertEqual(next?.localOrigin, [4, 0, 0])
        try await stream.update([replacement])
        XCTAssertNotEqual(rejected.frame.status, .completed)
        XCTAssertNotNil(held.value, "Eviction released the generation used by a pending frame")
        gate.signaledValue = 1
        let rejectedRGB = try rejected.readRGB()
        XCTAssertEqual(rejectedRGB, pausedRGB)
        await fulfillment(of: [originalRetired], timeout: 10)
        XCTAssertNil(held.value, "A retired frame kept the old generation alive")
        let retired = await stream.payload(for: original)
        XCTAssertNil(retired)
        let committed = try submitSector(next, tick: 3, device: device)
        XCTAssertEqual(committed.consumerIDs, [2, 2, 2])
        let committedRGB = try committed.readRGB()
        XCTAssertGreaterThan(Int(committedRGB.y), Int(committedRGB.x) + 20)
        let hit = try XCTUnwrap(committed.hit)
        XCTAssertEqual(hit.fraction, 0.25, accuracy: 0.03)
        XCTAssertLessThan(hit.normal.x, -0.9)
        XCTAssertEqual(committed.route, .unreachable)
        let committedUsage = await stream.usage
        XCTAssertEqual(committedUsage.residentBytes, 64)
        XCTAssertEqual(committedUsage.loadingBytes, 0)
        await owner.stop()
        try await stream.update([])
        let finalUsage = await stream.usage
        XCTAssertEqual(finalUsage.residentBytes, 0)
        XCTAssertEqual(finalUsage.loadingBytes, 0)

        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        let observations = [paused, rejected, committed]
        let ids = observations.map { $0.consumerIDs.map { String($0) }.joined(separator: "/") }
        let origins = observations.map { String($0.frameOrigin.meters.x) }
        print("Streamed sector observers: fixture=sector-retry-observers-v2 revision=\(revision) "
              + "device=\(device.name) consumerIDs=\(ids.joined(separator: ",")) originX=\(origins.joined(separator: ",")) "
              + "pausedRGB=\(pausedRGB) pausedRoute=\(paused.route) pausedHit=\(paused.hit != nil) "
              + "rejectedRGB=\(rejectedRGB) rejectedRoute=\(rejected.route) rejectedHit=\(rejected.hit != nil) "
              + "committedRGB=\(committedRGB) committedRoute=\(committed.route) committedHitFraction=\(hit.fraction) "
              + "reservedBytes=\(pausedUsage.residentBytes + pausedUsage.loadingBytes),\(overlapUsage.residentBytes),"
              + "\(committedUsage.residentBytes),\(finalUsage.residentBytes)")
    }

    private struct SectorObservation {
        let consumerIDs: [UInt64]
        let frameOrigin: WorldPosition
        let frame: SceneSnapshotFrame
        let readback: any MTLBuffer
        let hit: PhysicsHit?
        let route: WalkabilityTile.QueryResult

        func readRGB() throws -> SIMD3<UInt8> {
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed, frame.error?.localizedDescription ?? "")
            let pixels = readback.contents().assumingMemoryBound(to: UInt8.self)
            let center = (32 * 64 + 32) * 4
            return SIMD3(pixels[center + 2], pixels[center + 1], pixels[center])
        }
    }

    private func submitSector(_ active: QueryActivation.Snapshot?, tick: UInt64, device: any MTLDevice,
                              waitFor gate: (any MTLEvent)? = nil) throws -> SectorObservation {
        let active = try XCTUnwrap(active)
        let sector = active.generation
        let view = makeView(1, origin: active.frameOrigin, cameraX: Double(active.localOrigin.x))
        let instance = makeInstance(2, mesh: 3, x: sector.manifest.origin.meters.x, mask: 1, z: -3)
        let snapshot = makeSnapshot(frameIdentifier: tick, views: [view], instances: [instance])
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                 meshes: [.init(identifier: identifier(3), mesh: sector.render.payload)])
        let frame = try submitReadback(renderer, snapshot: snapshot, view: view.identifier,
                                       layerMask: 1, device: device, size: 64) { frame in
            try frame.retainSector(active)
            if let gate { try frame.wait(for: gate, value: 1) }
        }
        XCTAssertEqual(frame.statistics.submittedInstances, 1)
        XCTAssertEqual(frame.statistics.drawCalls, 1)
        let collision = sector.collision.payload
        let hit = try collision.world.castDynamic(collision.probe, displacement: [4, 0, 0])
        if let hit { XCTAssertEqual(hit.body, collision.obstacle) }
        let route = sector.walkability.payload.route(from: [0, 0], to: [2, 0], maximumExpansions: 3)
        let ids = [sector.render.revision.generationID, sector.collision.revision.generationID,
                   sector.walkability.revision.generationID]
        return SectorObservation(consumerIDs: ids, frameOrigin: active.frameOrigin, frame: frame.frame,
                                 readback: frame.readback, hit: hit, route: route)
    }

    func testScheduledOpaqueStageCaptureRefusalAndReuse() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let profiler: SerialRenderPassProfiler
        // Spare capacity must not let a second attempt discard the first capture.
        do { profiler = try SerialRenderPassProfiler(device: device, maximumPasses: 2) }
        catch SerialRenderPassProfiler.Failure.unsupported { throw XCTSkip("Stage timestamps unavailable") }
        let mesh = identifier(89)
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: mesh, mesh: makeQuad(color: [0.9, 0.05, 0.04]))])
        let snapshot = makeSnapshot(views: [makeView(1)],
                                    instances: [makeInstance(90, mesh: mesh.rawValue, x: 0, mask: .max)])
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576)
        func encode(_ frame: SceneSnapshotFrame, view: UInt64 = 1) throws {
            try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(view),
                                         renderTargets: targets, frame: frame, profiler: profiler)
        }
        let rejected = try renderer.beginFrame()
        XCTAssertThrowsError(try encode(rejected, view: 2))
        XCTAssertThrowsError(try profiler.readCompletedCommand())
        try encode(rejected)
        try profiler.discardUnsubmittedCommand()
        rejected.abandon()
        for _ in 0..<2 {
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            try encode(frame)
            XCTAssertThrowsError(try encode(frame))
            XCTAssertThrowsError(try profiler.readCompletedCommand())
            try frame.submit()
            try frame.waitUntilCompleted()
            let timings = try profiler.readCompletedCommand()
            XCTAssertEqual(timings.count, 1)
            XCTAssertGreaterThan(try XCTUnwrap(timings.first?.vertexMilliseconds), 0)
            XCTAssertGreaterThan(try XCTUnwrap(timings.first?.fragmentMilliseconds), 0)
            XCTAssertThrowsError(try encode(frame))
            XCTAssertThrowsError(try profiler.readCompletedCommand())
        }
    }

    func testScheduledGraphRouteEnforcesOrderOwnershipAndRetry() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for scheduled graph encoding validation.")
        }
        let meshID = identifier(89)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.9, 0.05, 0.04]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                   instances: [makeInstance(90, mesh: meshID.rawValue, x: 0, mask: .max)])
        var targets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576
        )
        let weakTargets = WeakTargetSetReference(targets)
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let presentation = try XCTUnwrap(makeTarget(device: device, format: .bgra8Unorm_srgb, size: 32))
        let mismatchedPresentation = try XCTUnwrap(makeTarget(device: device, format: .bgra8Unorm_srgb, size: 16))

        XCTAssertThrowsError(try renderer.encodeResolve(renderTargets: try XCTUnwrap(targets),
                                                        to: presentation, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
        }

        let scheduledPass = try XCTUnwrap(targets).makeRenderPassDescriptor()
        _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1),
                                         renderTargets: try XCTUnwrap(targets),
                                         pass: scheduledPass, frame: frame)

        let legacyPass = try XCTUnwrap(targets).makeRenderPassDescriptor()
        legacyPass.colorAttachments[0].storeAction = .dontCare
        XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                                 renderTargets: try XCTUnwrap(targets),
                                                 pass: legacyPass, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
        }

        let customPass = try XCTUnwrap(targets).makeRenderPassDescriptor()
        customPass.colorAttachments[0].storeAction = .dontCare
        XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                                 pass: customPass, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
        }

        XCTAssertThrowsError(try renderer.encodeResolve(renderTargets: try XCTUnwrap(targets),
                                                        to: mismatchedPresentation, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .incompatibleRenderTargetSet)
        }
        try renderer.encodeResolve(renderTargets: try XCTUnwrap(targets), to: presentation, frame: frame)

        targets = nil
        XCTAssertNotNil(weakTargets.value, "Scheduled encoding must retain its target generation in the frame.")
        frame.abandon()
        XCTAssertNil(weakTargets.value, "Abandoning the unsubmitted frame releases its target generation.")
    }

    func testScheduledResolveRejectsAnotherActiveGraphTargetWithoutAdvancingEitherResolve() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for scheduled resolve ownership validation.")
        }
        let meshID = identifier(92)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.9, 0.05, 0.04]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                   instances: [makeInstance(93, mesh: meshID.rawValue, x: 0, mask: .max)])
        let targetsA = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576
        )
        let targetsB = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576
        )
        let presentationA = try XCTUnwrap(makeTarget(device: device, format: .bgra8Unorm_srgb, size: 32))
        let presentationB = try XCTUnwrap(makeTarget(device: device, format: .bgra8Unorm_srgb, size: 32))
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }

        _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1),
                                         renderTargets: targetsA,
                                         pass: targetsA.makeRenderPassDescriptor(), frame: frame)
        _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1),
                                         renderTargets: targetsB,
                                         pass: targetsB.makeRenderPassDescriptor(), frame: frame)

        XCTAssertThrowsError(try renderer.encodeResolve(renderTargets: targetsA,
                                                        to: targetsB.colorTexture, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
        }

        try renderer.encodeResolve(renderTargets: targetsA, to: presentationA, frame: frame)
        try renderer.encodeResolve(renderTargets: targetsB, to: presentationB, frame: frame)
    }

    func testScheduledResolveRejectsViewsOfActiveGraphTargetsAndSource() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for scheduled texture-view ownership validation.")
        }
        let meshID = identifier(94)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.9, 0.05, 0.04]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                   instances: [makeInstance(95, mesh: meshID.rawValue, x: 0, mask: .max)])
        let targetsA = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576
        )
        let targetsB = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576
        )
        let sourceView = try XCTUnwrap(
            targetsA.colorTexture.makeTextureView(pixelFormat: .bgra8Unorm_srgb),
            "The render-target-only graph color descriptor should permit a same-format view."
        )
        let destinationView = try XCTUnwrap(
            targetsB.colorTexture.makeTextureView(pixelFormat: .bgra8Unorm_srgb),
            "The render-target-only graph color descriptor should permit a same-format view."
        )
        XCTAssertTrue(sourceView.parent === targetsA.colorTexture)
        XCTAssertTrue(destinationView.parent === targetsB.colorTexture)
        let presentationA = try XCTUnwrap(makeTarget(device: device, format: .bgra8Unorm_srgb, size: 32))
        let presentationB = try XCTUnwrap(makeTarget(device: device, format: .bgra8Unorm_srgb, size: 32))
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }

        _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1),
                                         renderTargets: targetsA,
                                         pass: targetsA.makeRenderPassDescriptor(), frame: frame)
        _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1),
                                         renderTargets: targetsB,
                                         pass: targetsB.makeRenderPassDescriptor(), frame: frame)

        XCTAssertThrowsError(try renderer.encodeResolve(renderTargets: targetsA,
                                                        to: destinationView, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
        }
        XCTAssertThrowsError(try renderer.encodeResolve(renderTargets: targetsA,
                                                        to: sourceView, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
        }

        let legacyPass = MTLRenderPassDescriptor()
        legacyPass.colorAttachments[0].texture = destinationView
        legacyPass.colorAttachments[0].loadAction = .clear
        legacyPass.colorAttachments[0].storeAction = .store
        legacyPass.depthAttachment.texture = targetsB.depthTexture
        legacyPass.depthAttachment.loadAction = .clear
        legacyPass.depthAttachment.storeAction = .dontCare
        XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                                 pass: legacyPass, frame: frame)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
        }

        try renderer.encodeResolve(renderTargets: targetsA, to: presentationA, frame: frame)
        try renderer.encodeResolve(renderTargets: targetsB, to: presentationB, frame: frame)
    }

    func testLegacyGraphTargetEncodingAllowsRepeatedPassesBeforeScheduleStarts() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for legacy graph-target encoding validation.")
        }
        let meshID = identifier(88)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.9, 0.05, 0.04]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                   instances: [makeInstance(89, mesh: meshID.rawValue, x: 0, mask: .max)])
        let targets = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576
        )
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }

        let clearPass = targets.makeRenderPassDescriptor()
        clearPass.depthAttachment.storeAction = .store
        _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                renderTargets: targets, pass: clearPass, frame: frame)

        let loadPass = targets.makeRenderPassDescriptor()
        loadPass.colorAttachments[0].loadAction = .load
        loadPass.depthAttachment.loadAction = .load
        loadPass.depthAttachment.storeAction = .store
        _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                renderTargets: targets, pass: loadPass, frame: frame)
    }

    func testFailedGraphTargetEncodesReleaseFrameRetentionBeforeRetry() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for graph target retention validation.")
        }
        let meshID = identifier(90)
        let renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: makeQuad(color: [0.9, 0.05, 0.04]))]
        )
        let snapshot = makeSnapshot(views: [makeView(1)],
                                   instances: [makeInstance(91, mesh: meshID.rawValue, x: 0, mask: .max)])
        let residencyBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 1_048_576)
        let frame = try renderer.beginFrame()

        for _ in 0..<SceneSnapshotRenderer.framesInFlight {
            var targets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
                device: device, colorPixelFormat: .bgra8Unorm_srgb,
                width: 32, height: 32, allocationBudgetBytes: 1_048_576,
                residencyBudget: residencyBudget
            )
            let weakTargets = WeakTargetSetReference(targets)
            XCTAssertGreaterThan(residencyBudget.reservedByteCount, 0)
            XCTAssertThrowsError(try renderer.encode(
                snapshot: snapshot, viewIdentifier: identifier(99),
                renderTargets: try XCTUnwrap(targets), frame: frame
            )) { error in
                XCTAssertEqual(error as? SceneSnapshotRendererError, .invalidView)
            }
            targets = nil
            XCTAssertNil(weakTargets.value, "A failed encode must not keep a new graph generation in the frame.")
            XCTAssertEqual(residencyBudget.reservedByteCount, 0)
        }

        var validTargets: SceneSnapshotRenderTargetSet? = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: 1_048_576,
            residencyBudget: residencyBudget
        )
        let weakValidTargets = WeakTargetSetReference(validTargets)
        let validAllocationBytes = try XCTUnwrap(validTargets).allocatedByteCount
        _ = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1),
                                renderTargets: try XCTUnwrap(validTargets), frame: frame)
        validTargets = nil
        XCTAssertNotNil(weakValidTargets.value, "A successful encode must retain its target generation.")
        XCTAssertEqual(residencyBudget.reservedByteCount, validAllocationBytes)
        frame.abandon()
        XCTAssertNil(weakValidTargets.value, "Abandoning the retried frame releases its graph generation.")
        XCTAssertEqual(residencyBudget.reservedByteCount, 0)
    }

    private func render(_ renderer: SceneSnapshotRenderer, snapshot: RenderSceneSnapshot,
                        view: SceneRenderIdentifier, layerMask: UInt64,
                        device: any MTLDevice, size: Int,
                        maximumProjectedErrorPixels: Float? = nil) throws -> (pixels: [UInt8], statistics: SceneSnapshotRenderStatistics) {
        let (frame, readback, statistics) = try submitReadback(
            renderer, snapshot: snapshot, view: view, layerMask: layerMask, device: device, size: size,
            maximumProjectedErrorPixels: maximumProjectedErrorPixels
        )
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed, frame.error?.localizedDescription ?? "")
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        return (Array(UnsafeBufferPointer(start: bytes, count: size * 4 * size)), statistics)
    }

    private func submitReadback(_ renderer: SceneSnapshotRenderer, snapshot: RenderSceneSnapshot,
                                view: SceneRenderIdentifier, layerMask: UInt64, device: any MTLDevice,
                                size: Int, maximumProjectedErrorPixels: Float? = nil,
                                prepare: (SceneSnapshotFrame) throws -> Void = { _ in }) throws
    -> (frame: SceneSnapshotFrame, readback: any MTLBuffer, statistics: SceneSnapshotRenderStatistics) {
        let rowBytes = size * 4
        guard let color = makeTarget(device: device, format: .bgra8Unorm_srgb, size: size),
              let depth = makeTarget(device: device, format: StreetRenderer.depthFormat, size: size),
              let readback = device.makeBuffer(length: rowBytes * size, options: .storageModeShared) else {
            throw XCTSkip("Metal could not allocate the bounded snapshot readback target.")
        }
        let pass = makePass(color: color, depth: depth)
        let frame = try renderer.beginFrame()
        try prepare(frame)
        let statistics = try renderer.encode(snapshot: snapshot, viewIdentifier: view,
                                             layerMask: layerMask, pass: pass, frame: frame,
                                             maximumProjectedErrorPixels: maximumProjectedErrorPixels)
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: size, height: size, depth: 1),
                      to: readback, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * size)
        }
        try frame.submit()
        return (frame, readback, statistics)
    }

    private func countDominant(_ pixels: [UInt8], size: Int, channel: Int, leftHalf: Bool) -> Int {
        var count = 0
        let range = leftHalf ? 0..<(size / 2) : (size / 2)..<size
        for y in 0..<size {
            for x in range {
                let offset = (y * size + x) * 4
                let dominant = pixels[offset + channel]
                let otherIndices = (0..<3).filter { $0 != channel }
                let otherA = pixels[offset + otherIndices[0]]
                let otherB = pixels[offset + otherIndices[1]]
                if Int(dominant) > 40 && Int(dominant) > Int(otherA) + 20
                    && Int(dominant) > Int(otherB) + 20 { count += 1 }
            }
        }
        return count
    }

    func testTemporalDepthMaskFollowsMovingQuadAndRejectsReveals() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let bytes = 1280 * 720 * 8 + 640 * 360 * 9
        func makeScaler(_ budget: Int) throws -> HDRTemporalUpscalePass {
            try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
                outputWidth: 1280, outputHeight: 720, depthReactivity: true, maximumTextureBytes: budget)
        }
        XCTAssertThrowsError(try makeScaler(bytes-1)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .budget)
        }
        guard #available(macOS 14.4, *), MTLFXTemporalScalerDescriptor.supportsDevice(device) else {
            XCTAssertThrowsError(try makeScaler(bytes)) {
                XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .unsupported)
            }
            throw XCTSkip("Depth reactivity unavailable")
        }
        let scaler = try makeScaler(bytes)
        let mask = try XCTUnwrap(scaler.depthReactiveMask)
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: [
            SceneRenderMesh(identifier: identifier(1), mesh: makeQuad(color: [1, 0, 0]))
        ])
        let view = makeView(1, aspectRatio: Float(640)/360)
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360, mipmapped: false)
            info.storageMode = .private
            info.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: info))
        }
        let pass = try makePass(color: target(.rgba16Float, scaler.requiredInputUsage),
                                depth: target(.depth32Float, scaler.requiredDepthUsage))
        pass.depthAttachment.storeAction = .store
        let buffer = try XCTUnwrap(device.makeBuffer(length: 768, options: .storageModeShared))
        func row(_ tick: UInt64, _ x: Double, _ jitter: Float) throws -> [UInt8] {
            let snapshot = makeSnapshot(frameIdentifier: tick, views: [view],
                                        instances: [makeInstance(1, mesh: 1, x: x, mask: 1)])
            let frame = try renderer.beginFrame()
            _ = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                                            frame: frame, scaler: scaler, cameraCutEpoch: 0, jitter: [jitter, 0])
            try frame.withBlitCommandEncoder {
                $0.copy(from: mask, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 180, z: 0),
                        sourceSize: MTLSize(width: 640, height: 1, depth: 1), to: buffer,
                        destinationOffset: 0, destinationBytesPerRow: 768, destinationBytesPerImage: 768)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed else { throw SceneSnapshotRendererError.invalidRenderTarget }
            return Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt8.self), count: 640))
        }
        XCTAssertEqual(try row(1, 0, -0.4), Array(repeating: 255, count: 640))
        let moving = try row(2, 2, 0.4)
        XCTAssertEqual(moving[0], 255)   // Previous jittered pixel falls outside the image.
        XCTAssertEqual(moving[80], 0)    // Stable background.
        XCTAssertEqual(moving[320], 255) // Old quad now exposes the background.
        XCTAssertEqual(moving[445], 0)   // Quad velocity maps to its old position.
        XCTAssertEqual(try row(3, 2, 0.4), Array(repeating: 0, count: 640))
        XCTAssertThrowsError(try row(4, 2, .nan))
        XCTAssertEqual(try row(4, 2, 0.4), Array(repeating: 255, count: 640))
        XCTAssertEqual(try row(5, 2, 0.4), Array(repeating: 0, count: 640))
    }

    func testTemporalSnapshotRejectsClippedPriorSurfacesWithoutResettingView() throws {
        guard #available(macOS 14.4, *), let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Depth reactivity unavailable") }
        let skin = try stretchingSkin()
        let wall = SceneRenderMesh(identifier: identifier(2), mesh: makeQuad(color: [1, 0, 0]))
        let animated = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
            staticMeshes: [wall], skinIdentifier: identifier(1), skin: skin)
        let meshes = [wall, SceneRenderMesh(identifier: identifier(1), mesh: skin.mesh)]
        let rigid = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes)
        try checkClipRejection(animated, skin: skin)
        try checkClipRejection(rigid)
        if let path = ProcessInfo.processInfo.environment["AEGIS_TEST_SNAPSHOT_BUNDLE"] {
            let staged = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes,
                requiredShaderLibraryBundle: XCTUnwrap(Bundle(path: path)))
            try checkClipRejection(staged)
        }
    }

    private func checkClipRejection(_ renderer: SceneSnapshotRenderer, skin: SkinBinding? = nil) throws {
        let device = renderer.device
        let scaler = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, depthReactivity: true, maximumTextureBytes: 10 << 20)
        let mask = try XCTUnwrap(scaler.depthReactiveMask)
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360, mipmapped: false)
            info.storageMode = .private
            info.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: info))
        }
        let pass = try makePass(color: target(.rgba16Float, scaler.requiredInputUsage),
                                depth: target(.depth32Float, scaler.requiredDepthUsage))
        pass.depthAttachment.storeAction = .store
        let buffer = try XCTUnwrap(device.makeBuffer(length: 640 * 4 + 768, options: .storageModeShared))
        let view = makeView(1, aspectRatio: Float(640) / 360)
        // The wall is within the camera depth tolerance of the arriving object.
        let wall = makeInstance(11, mesh: 2, x: 0, mask: 1, scale: .init(repeating: 2), z: -5.01)
        let previousDepths = [1.0, -0.05, -101, -0.11]
        for step in 0..<(previousDepths.count * 3) {
            let priorZ = previousDepths[step / 3]
            let arrival = step % 3 == 1
            let z = step % 3 == 0 ? priorZ : -5
            let actor = makeInstance(10, mesh: 1, x: 0, mask: 1, z: skin == nil ? z : -5)
            let snapshot = makeSnapshot(frameIdentifier: UInt64(step+1), views: [view], instances: [wall, actor])
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let jitter: SIMD2<Float> = arrival ? [0.5, 0.5] : [-0.5, -0.5]
            if let skin {
                let root = try XCTUnwrap(Skeleton.Transform(translation: [0, 0, Float(z+5)]))
                let pose = try XCTUnwrap(skin.skeleton.pose(localTransforms: [root, XCTUnwrap(Skeleton.Transform())]))
                _ = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                    frame: frame, scaler: scaler, cameraCutEpoch: 0, skinPose: pose, jitter: jitter)
            } else {
                _ = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                    frame: frame, scaler: scaler, cameraCutEpoch: 0, jitter: jitter)
            }
            XCTAssertEqual(scaler.lastReset, step == 0)
            try frame.withBlitCommandEncoder { blit in
                for (image, offset, stride) in [(scaler.motion, 0, 640 * 4), (mask, 640 * 4, 768)] {
                    blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 180, z: 0),
                        sourceSize: MTLSize(width: 640, height: 1, depth: 1), to: buffer, destinationOffset: offset,
                        destinationBytesPerRow: stride, destinationBytesPerImage: stride)
                }
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            if z != -5 { continue }
            let flags = buffer.contents().advanced(by: 640 * 4).assumingMemoryBound(to: UInt8.self)
            let motion = buffer.contents().assumingMemoryBound(to: SIMD2<Float16>.self)
            // The valid near quad filled the prior screen, uncovering this
            // wall sample. All three clipped cases leave the wall unchanged.
            let wasVisible = arrival && priorZ == -0.11
            XCTAssertEqual(flags[220], wasVisible ? 255 : 0, "step \(step)")
            for x in [300, 320, 340] {
                let v = SIMD2<Float>(motion[x])
                if wasVisible {
                    // The center was just inside the near plane. Preserve its
                    // real projection even though axial travel rejects depth.
                    XCTAssertEqual(flags[x], 255)
                    if x == 320 { XCTAssertLessThanOrEqual(simd_length(v), 0.05) }
                } else if arrival {
                    XCTAssertEqual(flags[x], 255, "step \(step), x \(x)")
                    let previousX = Float(x) + 0.5 - jitter.x + v.x - 0.5
                    XCTAssertTrue(previousX < 0 || previousX >= 640)
                    XCTAssertLessThanOrEqual(abs(v.x), 640)
                    XCTAssertEqual(v.y, 0)
                } else {
                    XCTAssertEqual(flags[x], 0)
                    XCTAssertLessThanOrEqual(simd_length(v), 0.05)
                }
            }
        }
    }

    private func stretchingSkin() throws -> SkinBinding {
        let rest = try XCTUnwrap(Skeleton.Transform())
        let rig = try XCTUnwrap(Skeleton(id: 81, joints: [
            .init(id: 1, parentIndex: nil, restLocal: rest),
            .init(id: 2, parentIndex: 0, restLocal: rest)
        ], maximumJoints: 2))
        let mesh = makeOffsetQuad(color: [1, 1, 1], xOffset: -1)
        let influences = try mesh.vertices.map { vertex in
            try XCTUnwrap(SkinBinding.Influences(jointIndices: [0, 1, 0, 0],
                weights: vertex.position.x < 0 ? [1, 0, 0, 0] : [0, 1, 0, 0]))
        }
        return try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh, influences: influences))
    }

    func testGroomWeightChangesAreBoundedAndUndoRestoresTheOriginalInfluences() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let skin = try stretchingSkin()
        let count = skin.mesh.vertices.count
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let pass = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 1, budgetBytes: 1<<20)
        let bytes = pass.logicalBufferBytes
        var locals = skin.skeleton.restPose.locals
        let original = locals[1]
        locals[1] = try XCTUnwrap(Skeleton.Transform(translation: original.translation + [0.4,0.2,0],
                                                     rotationXYZW: original.rotationXYZW, scale: original.scale))
        let pose = try XCTUnwrap(skin.skeleton.pose(localTransforms: locals))
        func read() throws -> [SIMD4<Float>] {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let output = try pass.encode(pose: pose, slot: 0, command: command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let v = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
            return (0..<count).map { v[$0].point }
        }
        func edit(_ weights: [SkinBinding.Influences]?) throws {
            _ = try pass.checkRestVertices(skin.mesh.vertices, policy: .standard, preserveWinding: true, influences: weights)
            pass.installRestVertices(skin.mesh.vertices, influences: weights)
        }
        let before = try read()
        let pinned = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        let missing = try XCTUnwrap(SkinBinding.Influences(jointIndices: [0,0,0,.max], weights: [1,0,0,0]))
        try edit(Array(repeating: pinned, count: count))
        let after = try read()
        XCTAssertNotEqual(after, before)
        XCTAssertThrowsError(try edit([pinned]))
        XCTAssertThrowsError(try edit(Array(repeating: missing, count: count)))
        XCTAssertEqual(try read(), after)
        try edit(nil)
        XCTAssertEqual(try read(), before)
        XCTAssertEqual(pass.logicalBufferBytes, bytes)
    }

    func testMultipartSkinSharesOnePoseAndRejectsPartialFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let first = try stretchingSkin()
        let second = try XCTUnwrap(SkinBinding(skeleton: first.skeleton,
            mesh: makeOffsetQuad(color: [0,1,0], xOffset: 1.4), influences: first.influences))
        let parts = [(identifier(1),first), (identifier(2),second)]
        func make(_ inputs: [(SceneRenderIdentifier,SkinBinding)], bytes: Int = 2936) throws -> SceneSnapshotRenderer {
            let limits = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 2,
                maximumResourceBytes: bytes, maximumDrawCalls: 2))
            return try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
                                             parts: inputs, budget: limits)
        }
        // Two quads, a three-slot instance ring and two 2-joint deformation rings.
        let renderer = try make(parts)
        XCTAssertEqual(renderer.logicalResourceByteCount, 2936)
        XCTAssertThrowsError(try make(parts, bytes: 2935))
        XCTAssertThrowsError(try make([parts[0],parts[0]]))
        let other = try XCTUnwrap(Skeleton(id: first.skeleton.id, joints: [
            first.skeleton.joints[0], .init(id: 99, parentIndex: 0, restLocal: first.skeleton.restPose.locals[1])
        ], maximumJoints: 2))
        let mismatch = try XCTUnwrap(SkinBinding(skeleton: other, mesh: first.mesh, influences: first.influences))
        XCTAssertThrowsError(try make([parts[0],(identifier(2),mismatch)]))

        let size = 256
        let color = try XCTUnwrap(makeTarget(device: device,format: .bgra8Unorm_srgb,size: size))
        let pass = makePass(color: color, depth: try XCTUnwrap(makeTarget(device: device,format: .depth32Float,size: size)))
        let view = makeView(1,mask: 1)
        let left = makeInstance(1,mesh: 1,x: -1,mask: 1)
        let right = makeInstance(2,mesh: 2,x: -1,mask: 1)
        let good = makeSnapshot(views: [view],instances: [left,right])
        let rest = first.skeleton.restPose
        let moved = try XCTUnwrap(first.skeleton.pose(localTransforms: [
            rest.locals[0],try XCTUnwrap(Skeleton.Transform(translation: [0.3,0,0]))
        ]))
        for instances in [[left],[left,makeInstance(2,mesh: 1,x: -1,mask: 1)],
                          [left,makeInstance(2,mesh: 2,x: -1,mask: 2)],
                          [left,makeInstance(2,mesh: 2,x: 0,mask: 1)]] {
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let bad = makeSnapshot(views: [view],instances: instances)
            XCTAssertThrowsError(try renderer.encode(snapshot: bad,viewIdentifier: view.identifier,
                                                      pass: pass,frame: frame,multipartPose: rest))
        }
        let held = try renderer.beginFrame()
        defer { held.abandon() }
        XCTAssertThrowsError(try renderer.encode(snapshot: good,viewIdentifier: view.identifier,pass: pass,frame: held))
        _ = try renderer.encode(snapshot: good,viewIdentifier: view.identifier,pass: pass,frame: held,multipartPose: rest)
        func row(_ pose: Skeleton.Pose) throws -> [UInt8] {
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let stats = try renderer.encode(snapshot: good,viewIdentifier: view.identifier,
                                            pass: pass,frame: frame,multipartPose: pose)
            XCTAssertEqual(stats.drawCalls,2)
            let bytes = size*4
            let buffer = try XCTUnwrap(device.makeBuffer(length: bytes,options: .storageModeShared))
            try frame.withBlitCommandEncoder {
                $0.copy(from: color,sourceSlice: 0,sourceLevel: 0,sourceOrigin: MTLOrigin(x: 0,y: size/2,z: 0),
                        sourceSize: MTLSize(width: size,height: 1,depth: 1),to: buffer,destinationOffset: 0,
                        destinationBytesPerRow: bytes,destinationBytesPerImage: bytes)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status,.completed)
            let pixels = buffer.contents().assumingMemoryBound(to: UInt8.self)
            return (0..<size).map { pixels[4*$0+1] }
        }
        XCTAssertThrowsError(try row(rest))
        typealias Edit = SceneSnapshotRenderer.PartEdit
        let originals = [identifier(1): Edit(vertices: first.mesh.vertices),
                         identifier(2): Edit(vertices: second.mesh.vertices)]
        XCTAssertThrowsError(try renderer.editParts(originals)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .frameResourcesBusy)
        }
        held.abandon()
        let before = try row(rest), after = try row(moved)
        for x in [134,240] {
            XCTAssertEqual(before[x],0)
            XCTAssertGreaterThan(after[x],0)
        }
        XCTAssertEqual(try row(rest),before)
        let shifted = parts.reduce(into: [SceneRenderIdentifier:Edit]()) { rows, part in
            rows[part.0] = Edit(vertices: part.1.mesh.vertices.map {
                .init(position: $0.position + SIMD3(0.3, 0, 0), normal: $0.normal, uv: $0.uv)
            })
        }
        var broken = shifted
        broken[identifier(2)] = Edit(vertices: [])
        XCTAssertThrowsError(try renderer.editParts(broken))
        broken[identifier(2)] = Edit(vertices: second.mesh.vertices, gain: [.nan,1,1])
        XCTAssertThrowsError(try renderer.editParts(broken))
        typealias Appearance = SceneSnapshotRenderer.PortraitAppearance
        func parameters(_ role: Appearance.Surface, cm: Float = 154, scale: Float = 1, age: Float = 0.7,
                        amount: Float = 0, brow: Float = 0, finish: Float = 0,
                        line: (Float, Float, Float)? = nil) -> Appearance? {
            Appearance(surface: role, eyeMidpointCM: [0, cm, 10], scale: [1, scale, 1],
                       maturity: age, weathering: amount, freckles: 0, pattern: 0,
                       creases: 0, silver: 0, iris: 0, lightness: 0, irisPattern: 0, rim: 0,
                       hairline: line, browDensity: brow, eyeFinish: finish)
        }
        XCTAssertEqual(parameters(.face)?.groom.x, 0)
        XCTAssertEqual(parameters(.face, line: (1.081, -0.4, 0.2))?.groom, [1.081, -0.4, 0.2, 1])
        XCTAssertNil(parameters(.face, line: (.nan, 0, 0)))
        XCTAssertNil(parameters(.face, line: (0, 0, 0)))
        XCTAssertNil(parameters(.face, line: (1.51, 0, 0)))
        XCTAssertNil(parameters(.locks, line: (0.983, 1.1, 0)))
        XCTAssertNil(parameters(.face, line: (0.983, 0, .infinity)))
        XCTAssertNil(parameters(.face, cm: .infinity))
        XCTAssertNil(parameters(.face, cm: 231))
        XCTAssertNil(parameters(.ribbons, scale: 0))
        XCTAssertNil(parameters(.locks, scale: .nan))
        XCTAssertNil(parameters(.brows, age: -0.1))
        XCTAssertNil(parameters(.eye, age: .nan))
        XCTAssertNil(parameters(.face, brow: .nan))
        XCTAssertNil(parameters(.face, brow: -0.01))
        XCTAssertNil(parameters(.face, brow: 1.01))
        XCTAssertNotNil(parameters(.face, brow: 1))
        XCTAssertNil(parameters(.eye, finish: .nan))
        XCTAssertNil(parameters(.eye, finish: 1.01))
        XCTAssertNotNil(parameters(.eye, finish: 1))
        XCTAssertNil(parameters(.face, amount: .nan))
        XCTAssertNil(parameters(.face, amount: 1.01))
        // A valid portrait chart cannot be installed on a standard mesh.
        for role: Appearance.Surface in [.face, .eye, .ribbons, .locks, .brows] {
            let chart = try XCTUnwrap(parameters(role))
            broken[identifier(2)] = Edit(vertices: second.mesh.vertices, appearance: chart)
            XCTAssertThrowsError(try renderer.editParts(broken)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
            }
        }
        broken[identifier(2)] = Edit(vertices: second.mesh.vertices, groomInfluences: second.influences)
        XCTAssertThrowsError(try renderer.editParts(broken))
        broken.removeValue(forKey: identifier(2))
        XCTAssertThrowsError(try renderer.editParts(broken))
        XCTAssertEqual(try row(rest), before)
        try renderer.editParts(shifted)
        XCTAssertNotEqual(try row(rest), before)
        try renderer.editParts(originals)
        XCTAssertEqual(try row(rest), before)
        XCTAssertEqual(renderer.logicalResourceByteCount, 2936)
    }

    func testMultipartShadowChargesEveryCasterAndHonorsDrawLimit() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let skin = try stretchingSkin()
        let lamp = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [-1,0,1],
                                                             linearColor: [1,1,1], intensity: 3))
        let view = makeView(1, directionalLight: lamp)
        let scene = makeSnapshot(views: [view], instances: [makeInstance(1,mesh: 1,x: 0,mask: 1),
                                                           makeInstance(2,mesh: 2,x: 0,mask: 1)])
        let pass = makePass(color: try XCTUnwrap(makeTarget(device: device,format: .bgra8Unorm_srgb,size: 128)),
                            depth: try XCTUnwrap(makeTarget(device: device,format: .depth32Float,size: 128)))
        func draw(limit: Int) throws -> SceneSnapshotRenderStatistics {
            let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 2,
                maximumResourceBytes: 2 << 20, maximumDrawCalls: limit))
            let renderer = try SceneSnapshotRenderer(device: device,color: .bgra8Unorm_srgb,staticMeshes: [],
                parts: [(identifier(1),skin),(identifier(2),skin)],
                skinShadow: try XCTUnwrap(SceneSnapshotSkinShadow(radiusMeters: 2)),budget: budget)
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let result = try renderer.encode(snapshot: scene,viewIdentifier: view.identifier,pass: pass,
                                             frame: frame,multipartPose: skin.skeleton.restPose)
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status,.completed)
            return result
        }
        XCTAssertThrowsError(try draw(limit: 3)) { error in
            guard case SceneSnapshotRendererError.tooManyDrawCalls(actual: 4,limit: 3) = error else {
                return XCTFail("Unexpected rejection: \(error)")
            }
        }
        let result = try draw(limit: 4)
        XCTAssertEqual(result.drawCalls,4)
        XCTAssertEqual(result.submittedTriangles,8)
    }

    private func portraitResolveRenderer(_ device: any MTLDevice) throws -> SceneSnapshotRenderer {
        let base = try stretchingSkin()
        let white = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [255,255,255,255]))
        let quad = makeTexturedQuad(baseColor: white, scalarFactors: true)
        let part = try XCTUnwrap(SkinBinding(skeleton: base.skeleton, mesh: quad, influences: base.influences))
        return try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
            staticMeshes: [], parts: [(identifier(1),part)], portrait: [identifier(1): .fiber], budget: .standard)
    }

    func testStaticSpatialResolveRequiresExplicitSelectionAndKeepsDirectFallback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let mesh = SceneRenderMesh(identifier: identifier(1), mesh: makeQuad(color: [1,1,1]))
        let direct = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: [mesh])
        XCTAssertFalse(direct.canResolvePortrait)
        let limited = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
            maximumResourceBytes: 1, maximumDrawCalls: 1))
        XCTAssertThrowsError(try SceneSnapshotRenderer(device: device, spatialResolveMeshes: [mesh], budget: limited))
        let filtered = try SceneSnapshotRenderer(device: device, spatialResolveMeshes: [mesh], budget: .standard)
        XCTAssertTrue(filtered.canResolvePortrait)
        XCTAssertFalse(direct.canResolvePortrait)
    }

    func testPortraitResolveAveragesFourLinearSamplesWithoutFlippingRows() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let renderer = try portraitResolveRenderer(device)
        XCTAssertTrue(renderer.canResolvePortrait)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 4, height: 4, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        // Each quadrant contains respectively 0, 1, 2 or 4 white samples.
        let source: [UInt32] = [
            0, 0, .max, 0,  0, 0, 0, 0,
            0, .max, .max, .max,  .max, 0, .max, .max
        ]
        source.withUnsafeBytes {
            input.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0,
                          withBytes: $0.baseAddress!, bytesPerRow: 16)
        }
        descriptor.width = 2
        descriptor.height = 2
        descriptor.usage = .renderTarget
        let output = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        descriptor.pixelFormat = .bgra8Unorm
        let linear = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        for invalid in [input,linear] {
            XCTAssertThrowsError(try renderer.encodePortraitResolve(source: input, destination: invalid, frame: frame)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
            }
        }
        try renderer.encodePortraitResolve(source: input, destination: output, frame: frame)
        try frame.submit()
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed)
        XCTAssertThrowsError(try renderer.encodePortraitResolve(source: input, destination: output, frame: frame))
        var result = [UInt8](repeating: 0, count: 16)
        output.getBytes(&result, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0)
        for (index, value) in [0,137,188,255].enumerated() {
            for channel in 0..<3 {
                XCTAssertLessThanOrEqual(abs(Int(result[4 * index + channel]) - value), 1)
            }
        }
    }

    func testPortraitGaussianResolveAgainstLinearConvolutionAndBoxFallback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let renderer = try portraitResolveRenderer(device)
        let bytes = renderer.logicalResourceByteCount
        func texture(_ w: Int, _ h: Int, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
            d.usage = usage
            d.storageMode = .shared
            return try XCTUnwrap(device.makeTexture(descriptor: d))
        }
        let w = 35, h = 9
        let input = try texture(w*2, h*2, .shaderRead)
        let output = try texture(w, h, .renderTarget)
        let wrongSize = try texture(w+1, h, .renderTarget)
        let badInput = try texture(w*2, h*2, .renderTarget)
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        for (source,destination) in [(input,wrongSize),(badInput,output)] {
            XCTAssertThrowsError(try renderer.encodePortraitResolve(
                source: source, destination: destination, filter: .gaussian, frame: frame)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidRenderTarget)
            }
        }
        // Each pair flips between fully dark and fully light on a one-pixel
        // pan. The last row and four corners exercise clamping on both axes.
        var source = [UInt8]()
        for y in 0..<(2*h) {
            for x in 0..<(2*w) {
                let impulse = (x == 0 || x == w*2-1) && (y == 0 || y == h*2-1)
                let bar = ((x/2) % 2 == 0) != (y >= h)
                source += [impulse ? 255 : 0, bar ? 255 : 0, UInt8((13*x + 23*y) % 256), 255]
            }
        }
        source.withUnsafeBytes {
            input.replace(region: MTLRegionMake2D(0,0,w*2,h*2), mipmapLevel: 0,
                          withBytes: $0.baseAddress!, bytesPerRow: w*8)
        }
        func finish(_ f: SceneSnapshotFrame) throws -> [UInt8] {
            try f.submit()
            try f.waitUntilCompleted()
            XCTAssertEqual(f.status, .completed)
            var result = [UInt8](repeating: 0, count: w*h*4)
            output.getBytes(&result, bytesPerRow: w*4, from: MTLRegionMake2D(0,0,w,h), mipmapLevel: 0)
            return result
        }
        try renderer.encodePortraitResolve(source: input, destination: output, filter: .gaussian, frame: frame)
        let actual = try finish(frame)
        XCTAssertThrowsError(try renderer.encodePortraitResolve(
            source: input, destination: output, filter: .gaussian, frame: frame))

        // Independent reference with 16 integer-coordinate taps, including
        // both sides of the sRGB breakpoint. RGB only, alpha stays linear.
        let taps = [1,7,7,1]
        for y in 0..<h {
            for x in 0..<w {
                let offset = (y*w+x)*4
                for c in 0..<3 {
                    var sum = 0.0
                    for i in 0..<4 {
                        for j in 0..<4 {
                            let u = min(2*w-1, max(0, 2*x+i-1))
                            let v = min(2*h-1, max(0, 2*y+j-1))
                            let s = Double(source[(v*w*2+u)*4+c])/255
                            let linear = s <= 0.04045 ? s/12.92 : pow((s+0.055)/1.055, 2.4)
                            sum += linear * Double(taps[i]*taps[j])/256
                        }
                    }
                    let encoded = sum <= 0.0031308 ? sum*12.92 : 1.055*pow(sum, 1/2.4)-0.055
                    let expected = Int((255*encoded).rounded())
                    XCTAssertLessThanOrEqual(abs(Int(actual[offset+c])-expected), 2, "pixel \(x),\(y),\(c)")
                }
                XCTAssertEqual(actual[offset+3], 255)
            }
        }
        let next = try renderer.beginFrame()
        defer { next.abandon() }
        try renderer.encodePortraitResolve(source: input, destination: output, frame: next)
        let box = try finish(next)
        for x in 1..<(w-1) {
            XCTAssertEqual(box[4*x+1], x.isMultiple(of: 2) ? 255 : 0)
            XCTAssertTrue((1...254).contains(actual[4*x+1]))
        }
        XCTAssertEqual(renderer.logicalResourceByteCount, bytes)
    }

    func testPortraitFiberCutoutMatchesCastShadowAndRejectsInvalidMappings() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let rig = try stretchingSkin().skeleton
        let light = try XCTUnwrap(SceneRenderDirectionalLight(
            directionTowardLight: [-1,0,1], linearColor: [1,1,1], intensity: 3))
        let view = makeView(1, directionalLight: light)
        let wall = makeInstance(1, mesh: 1, x: 0, mask: 1, scale: [3,3,1])
        let actor = makeInstance(2, mesh: 2, x: 0, mask: 1, scale: [0.5,0.5,1], z: -4)
        let snapshot = makeSnapshot(views: [view], instances: [actor, wall])
        let shadow = try XCTUnwrap(SceneSnapshotSkinShadow(radiusMeters: 2))
        let receiver = SceneRenderMesh(identifier: identifier(1), mesh: makeQuad(color: [1,1,1]))
        let size = 256
        let pass = makePass(color: try XCTUnwrap(makeTarget(device: device, format: .rgba16Float, size: size)),
                            depth: try XCTUnwrap(makeTarget(device: device, format: .depth32Float, size: size)))
        let readback = try XCTUnwrap(device.makeBuffer(length: size * 8, options: .storageModeShared))
        func draw(_ alpha: [UInt8]) throws -> [Float] {
            let row = alpha.flatMap { coverage -> [UInt8] in [25, 18, 14, coverage] }
            let texture = try XCTUnwrap(SceneMesh.BaseColor(width: 8, height: 8,
                rgba: Array(repeating: row, count: 8).flatMap { $0 }))
            let mesh = makeTexturedQuad(baseColor: texture, scalarFactors: true)
            let influence = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
            let part = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
                influences: Array(repeating: influence, count: mesh.vertices.count)))
            func make(_ map: [SceneRenderIdentifier: SceneSnapshotRenderer.PortraitMaterial]) throws
                -> SceneSnapshotRenderer {
                try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: [receiver],
                    parts: [(identifier(2),part)], portrait: map, skinShadow: shadow, budget: .standard)
            }
            let wrong = try XCTUnwrap(SkinDiffuseProfile(material: .init(rawValue: 9),
                radius: 22, lengths: [2.45,1.05,0.56]))
            XCTAssertThrowsError(try make([identifier(1): .fiber]))
            XCTAssertThrowsError(try make([identifier(2): .complexion(wrong)]))
            let renderer = try make([identifier(2): .fiber])
            XCTAssertFalse(renderer.canResolvePortrait)
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                                    frame: frame, multipartPose: rig.restPose)
            try frame.withBlitCommandEncoder {
                $0.copy(from: pass.colorAttachments[0].texture!, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 0, y: size/2, z: 0), sourceSize: MTLSize(width: size, height: 1, depth: 1),
                        to: readback, destinationOffset: 0, destinationBytesPerRow: size*8, destinationBytesPerImage: size*8)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            let pixels = readback.contents().assumingMemoryBound(to: SIMD4<Float16>.self)
            return (0..<size).map { Float(pixels[$0].x) }
        }
        let left = try draw([255,255,255,255,0,0,0,0])
        let right = try draw([0,0,0,0,255,255,255,255])
        // The caster spans +/-0.5 m at z=-4. Its shadow is 1 m right at z=-5.
        for x in [114,161] { XCTAssertLessThan(left[x], right[x] - 0.02) }
        for x in [140,183] { XCTAssertLessThan(right[x], left[x] - 0.02) }
        XCTAssertEqual(left[220], right[220])
    }

    func testPortraitSkinReceivesPosedShadowAndRecoversAfterZeroKey() throws {
        try checkPortraitShadow(garment: false)
    }

    func testFittedGarmentReceivesPosedShadowAndRecoversAfterZeroKey() throws {
        try checkPortraitShadow(garment: true)
    }

    private func checkPortraitShadow(garment: Bool) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let rig = try stretchingSkin().skeleton
        let weights = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        func panel(size: Float, z: Float, opacity: UInt8) throws -> SkinBinding {
            let white = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [255,255,255,opacity]))
            let quad = makeTexturedQuad(baseColor: white, scalarFactors: true)
            let vertices = quad.vertices.map {
                SceneMesh.Vertex(position: $0.position * size + [0,0,z], normal: $0.normal, uv: $0.uv)
            }
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: quad.indices,
                materials: quad.materials, submeshes: quad.submeshes))
            return try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
                influences: Array(repeating: weights, count: vertices.count)))
        }
        let profile = try XCTUnwrap(SkinDiffuseProfile(material: .init(rawValue: 0),
            radius: 22, lengths: [2.45,1.05,0.56]))
        let anatomy = try XCTUnwrap(PortraitAnatomy(
            negativeEye: [-0.031,0,0], positiveEye: [0.031,0,0], globeRadius: 0.012,
            irisRadius: 0.0055, lidHalfWidth: 0.012, upperOpening: 0.004, lowerOpening: 0.004,
            mouth: [0,-0.058,0.026], mouthHalfWidth: 0.021))
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [identifier(1):.garment]))
        func make(_ shadow: SceneSnapshotSkinShadow?) throws -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: [],
                parts: [(identifier(1),try panel(size: 3, z: 0, opacity: 145)),
                        (identifier(2),try panel(size: 0.5, z: 1, opacity: 255))],
                portrait: [identifier(1): garment ? .fiber : .complexion(profile), identifier(2): .fiber],
                rig: garment ? fit : nil, skinShadow: shadow, budget: .standard)
        }
        let shaded = try make(XCTUnwrap(SceneSnapshotSkinShadow(radiusMeters: 2)))
        let direct = try make(nil)
        let pass = makePass(color: try XCTUnwrap(makeTarget(device: device, format: .rgba16Float, size: 256)),
                            depth: try XCTUnwrap(makeTarget(device: device, format: .depth32Float, size: 256)))
        let readback = try XCTUnwrap(device.makeBuffer(length: 2048, options: .storageModeShared))
        func row(_ intensity: Float, withoutShadow: Bool = false) throws -> [Float] {
            let renderer = withoutShadow ? direct : shaded
            let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [-1,0,1],
                linearColor: [1,1,1], intensity: intensity))
            let view = makeView(1, directionalLight: light)
            let snapshot = makeSnapshot(views: [view], instances: [
                makeInstance(1,mesh: 1,x: 0,mask: 1), makeInstance(2,mesh: 2,x: 0,mask: 1)])
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let stats = try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                                            frame: frame, multipartPose: rig.restPose)
            XCTAssertEqual(stats.drawCalls, intensity == 0 || withoutShadow ? 2 : 4)
            try frame.withBlitCommandEncoder {
                $0.copy(from: pass.colorAttachments[0].texture!, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 0, y: 128, z: 0), sourceSize: MTLSize(width: 256, height: 1, depth: 1),
                        to: readback, destinationOffset: 0, destinationBytesPerRow: 2048, destinationBytesPerImage: 2048)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            let pixels = readback.contents().assumingMemoryBound(to: SIMD4<Float16>.self)
            return (0..<256).map { Float(pixels[$0].x) }
        }
        // With the key on the left, the two sample points on the rear panel
        // see the same angle to the camera, but only the right one is shaded.
        let lit = try row(3)
        XCTAssertGreaterThan(lit[83], lit[172] + 0.02)
        let dark = try row(0)
        if !garment { XCTAssertEqual(dark[83], dark[172], accuracy: 0.001) }
        // Fabric varies spatially, even in indirect light. Compare each
        // location against the same texel without a shadow pass.
        let unoccluded = try row(3, withoutShadow: true)
        XCTAssertEqual(dark, try row(0, withoutShadow: true))
        XCTAssertEqual(lit[83], unoccluded[83], accuracy: 0.001)
        XCTAssertLessThan(lit[172], unoccluded[172] - 0.02)
        XCTAssertEqual(try row(3), lit)
    }

    func testSnapshotSkinShadowFollowsThePosedSilhouette() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let skin = try stretchingSkin()
        let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [-1,0,1],
            linearColor: [1,1,1], intensity: 3))
        let view = makeView(1, directionalLight: light)
        let wall = makeInstance(1, mesh: 1, x: 0, mask: 1, scale: [3,3,1])
        let actor = makeInstance(2, mesh: 2, x: 0, mask: 1, z: -4)
        let shadow = try XCTUnwrap(SceneSnapshotSkinShadow(radiusMeters: 2))
        let white = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [255,255,255,255]))
        let map = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0,255,0,255]))
        let size = 256
        let pass = makePass(color: try XCTUnwrap(makeTarget(device: device, format: .rgba16Float, size: size)),
                            depth: try XCTUnwrap(makeTarget(device: device, format: .depth32Float, size: size)))
        let readback = try XCTUnwrap(device.makeBuffer(length: size * 8, options: .storageModeShared))
        let rest = skin.skeleton.restPose
        let extensionPose = try XCTUnwrap(skin.skeleton.pose(localTransforms: [
            rest.locals[0], try XCTUnwrap(Skeleton.Transform(translation: [0.5,0,0]))
        ]))
        for mesh in [makeQuad(color: [1,1,1]), makeTexturedQuad(baseColor: white, scalarFactors: true),
                     makeTexturedQuad(baseColor: white, metallicRoughnessMap: map)] {
            let meshes = [SceneRenderMesh(identifier: identifier(1), mesh: mesh)]
            let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: meshes,
                skinIdentifier: identifier(2), skin: skin, skinShadow: shadow)
            func row(_ pose: Skeleton.Pose?, _ camera: SceneRenderView) throws -> [SIMD4<Float16>] {
                let frame = try renderer.beginFrame()
                let snapshot = makeSnapshot(views: [camera], instances: pose == nil ? [wall] : [actor, wall])
                let stats: SceneSnapshotRenderStatistics
                if let pose {
                    stats = try renderer.encode(snapshot: snapshot, viewIdentifier: camera.identifier,
                                                pass: pass, frame: frame, skinPose: pose)
                } else {
                    stats = try renderer.encode(snapshot: snapshot, viewIdentifier: camera.identifier, pass: pass, frame: frame)
                }
                let expected = pose == nil ? 1 : (camera.directionalLight == nil ? 2 : 3)
                XCTAssertEqual(stats.drawCalls, expected)
                XCTAssertEqual(stats.submittedTriangles, expected * 2)
                try frame.withBlitCommandEncoder {
                    $0.copy(from: pass.colorAttachments[0].texture!, sourceSlice: 0, sourceLevel: 0,
                            sourceOrigin: MTLOrigin(x: 0, y: size/2, z: 0), sourceSize: MTLSize(width: size, height: 1, depth: 1),
                            to: readback, destinationOffset: 0, destinationBytesPerRow: size*8, destinationBytesPerImage: size*8)
                }
                try frame.submit()
                try frame.waitUntilCompleted()
                XCTAssertEqual(frame.status, .completed)
                let pixels = readback.contents().assumingMemoryBound(to: SIMD4<Float16>.self)
                return Array(UnsafeBufferPointer(start: pixels, count: size))
            }
            let clear = try row(nil, view)
            let first = try row(rest, view)
            let extended = try row(extensionPose, view)
            // At z=-5 the sun shifts the z=-4 silhouette 1 m to the right.
            // Pixel 199 sees x=1.61, 227 sees x=2.24, outside even the stretched actor.
            XCTAssertLessThan(Float(first[199].x), Float(clear[199].x) - 0.02)
            XCTAssertEqual(first[227], clear[227])
            XCTAssertLessThan(Float(extended[227].x), Float(clear[227].x) - 0.02)
            XCTAssertEqual(extended[28], clear[28])
            XCTAssertEqual(try row(extensionPose, view), extended)
            XCTAssertEqual(try row(nil, view), clear)
            XCTAssertEqual(try row(rest, makeView(1))[227], try row(nil, makeView(1))[227])
            let up = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0,1,0],
                linearColor: [1,1,1], intensity: 3))
            XCTAssertTrue(try row(rest, makeView(1, directionalLight: up)).allSatisfy { $0.x.isFinite })
            XCTAssertEqual(try row(rest, view), first)
        }
    }

    func testSnapshotSkinShadowAdmissionAndRelease() throws {
        XCTAssertNil(SceneSnapshotSkinShadow(radiusMeters: .nan))
        XCTAssertNil(SceneSnapshotSkinShadow(radiusMeters: 8.01))
        XCTAssertNil(SceneSnapshotSkinShadow(radiusMeters: 1, centerOffsetMeters: [0,.infinity,0]))
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let skin = try stretchingSkin()
        let shadow = try XCTUnwrap(SceneSnapshotSkinShadow(radiusMeters: 2))
        let bytes = 4 * 48 + 12 + 3 * 48 + 4 * 88 + 2 * (4 * 64 + 2 * 64) + 1_048_576
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 512,
            maximumResidentEstimatedBytes: bytes, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: bytes + 512, maximumTotalLogicalBytes: bytes + 512, maximumLiveLeaseCount: 3)))
        func make(_ limit: Int, textures: Int = 1) throws -> SceneSnapshotRenderer {
            let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
                maximumResourceBytes: limit, maximumTextures: textures, maximumDrawCalls: 1))
            return try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: [],
                skinIdentifier: identifier(1), skin: skin, skinShadow: shadow, budget: budget, sharedBudget: ledger)
        }
        XCTAssertThrowsError(try make(bytes - 1))
        XCTAssertThrowsError(try make(bytes, textures: 0)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .tooManyTextures(actual: 1, limit: 0))
        }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
        try autoreleasepool {
            let renderer = try make(bytes)
            XCTAssertEqual(renderer.logicalResourceByteCount, bytes)
            XCTAssertEqual(ledger.snapshot.resident.estimatedByteCount, bytes)
            let pass = makePass(color: try XCTUnwrap(makeTarget(device: device, format: .rgba16Float, size: 64)),
                                depth: try XCTUnwrap(makeTarget(device: device, format: .depth32Float, size: 64)))
            let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [-1,0,1],
                linearColor: [1,1,1], intensity: 1))
            func draw(_ frame: SceneSnapshotFrame, _ view: SceneRenderView) throws {
                let scene = makeSnapshot(views: [view], instances: [makeInstance(1, mesh: 1, x: 0, mask: 1)])
                try renderer.encode(snapshot: scene, viewIdentifier: view.identifier, pass: pass,
                                    frame: frame, skinPose: skin.skeleton.restPose)
            }
            let denied = try renderer.beginFrame()
            XCTAssertThrowsError(try draw(denied, makeView(1, directionalLight: light))) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .tooManyDrawCalls(actual: 2, limit: 1))
            }
            denied.abandon()
            let retry = try renderer.beginFrame()
            try draw(retry, makeView(1))
            try retry.submit()
            try retry.waitUntilCompleted()
            XCTAssertEqual(retry.status, .completed)
        }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
    }

    func testSnapshotSkinBudgetAndUnsubmittedFrameRecovery() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let skin = try stretchingSkin()
        // Four bind vertices and six indices, three instance slots, then the two-slot deformation pass.
        let base = 4 * 48 + 6 * 2 + 3 * 48
        let extra = 4 * (48 + 16 + 8 + 16) + 2 * (4 * (48 + 16) + 2 * 64)
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 512,
            maximumResidentEstimatedBytes: base + extra, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 2048, maximumTotalLogicalBytes: 2048, maximumLiveLeaseCount: 3)))
        func make(_ limit: Int) throws -> SceneSnapshotRenderer {
            let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
                                                                   maximumResourceBytes: limit))
            return try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: [],
                skinIdentifier: identifier(1), skin: skin, budget: budget, sharedBudget: ledger)
        }
        XCTAssertThrowsError(try make(base + extra - 1))
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
        try autoreleasepool {
            let renderer = try make(base + extra)
            XCTAssertEqual(renderer.logicalResourceByteCount, base + extra)
            XCTAssertEqual(ledger.snapshot.resident.estimatedByteCount, base + extra)
            let view = makeView(1)
            let snapshot = makeSnapshot(views: [view], instances: [makeInstance(1, mesh: 1, x: 0, mask: 1)])
            let pose = try XCTUnwrap(skin.skeleton.pose(localTransforms: skin.skeleton.joints.map(\.restLocal)))
            let pool = try SceneSnapshotRenderTargetResidencyBudget()
            try autoreleasepool {
                let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .rgba16Float,
                    width: 64, height: 64, residencyBudget: pool)
                let frame = try renderer.beginFrame()
                try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier,
                                    pass: targets.makeRenderPassDescriptor(), frame: frame, skinPose: pose)
                XCTAssertGreaterThan(pool.reservedByteCount, 0)
                frame.abandon()
            }
            XCTAssertEqual(pool.reservedByteCount, 0)
            func texture(_ format: MTLPixelFormat) throws -> any MTLTexture {
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 64, height: 64, mipmapped: false)
                desc.usage = .renderTarget
                desc.storageMode = .private
                return try XCTUnwrap(device.makeTexture(descriptor: desc))
            }
            let pass = try makePass(color: texture(.rgba16Float), depth: texture(.depth32Float))
            let extreme = try XCTUnwrap(Skeleton.Transform(translation: [1e36, 0, 0]))
            let invalidPose = try XCTUnwrap(skin.skeleton.pose(localTransforms: [pose.locals[0], extreme]))
            let rejected = try renderer.beginFrame()
            XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier,
                pass: pass, frame: rejected, skinPose: invalidPose)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
            }
            rejected.abandon()
            func draw(_ frame: SceneSnapshotFrame) throws {
                try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                                    frame: frame, skinPose: pose)
            }
            let first = try renderer.beginFrame(), second = try renderer.beginFrame()
            XCTAssertThrowsError(try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier,
                                                      pass: pass, frame: first))
            try draw(first)
            XCTAssertThrowsError(try draw(second)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .frameResourcesBusy)
            }
            first.abandon()
            try draw(second)
            second.abandon()
            try draw(renderer.beginFrame()) // Implicit abandonment on drop.
            let gate = try XCTUnwrap(device.makeSharedEvent())
            let pending = try renderer.beginFrame()
            try pending.wait(for: gate, value: 1)
            try draw(pending)
            try pending.submit()
            do {
                defer { gate.signaledValue = 1 }
                XCTAssertThrowsError(try draw(renderer.beginFrame())) {
                    XCTAssertEqual($0 as? SceneSnapshotRendererError, .frameResourcesBusy)
                }
            }
            try pending.waitUntilCompleted()
            XCTAssertEqual(pending.status, .completed)
            let final = try renderer.beginFrame()
            try draw(final)
            try final.submit()
            try final.waitUntilCompleted()
            XCTAssertEqual(final.status, .completed)
        }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
    }

    func testTemporalSnapshotSkinMotionAndRecovery() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Temporal unavailable") }
        let skin = try stretchingSkin()
        let scaler = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
        let wall = SceneRenderMesh(identifier: identifier(2), mesh: makeOffsetQuad(color: [1, 0, 0], xOffset: -1))
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: [wall],
                                                  skinIdentifier: identifier(1), skin: skin)
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        let pass = try makePass(color: target(.rgba16Float, scaler.requiredInputUsage),
                                depth: target(.depth32Float, scaler.requiredDepthUsage))
        pass.depthAttachment.storeAction = .store
        let readback = try XCTUnwrap(device.makeBuffer(length: 640 * 16, options: .storageModeShared))
        let view = makeView(1, aspectRatio: Float(640)/360)
        let instance = makeInstance(10, mesh: 1, x: 0, mask: 1)
        let rest = try XCTUnwrap(Skeleton.Transform())
        func sample(_ tick: UInt64, _ stretch: Float, from previous: Float?, cut: UInt64 = 0,
                    covered: Bool = false, duplicate: Bool = false, wrongRig: Bool = false,
                    fallback: Bool = false, line: UInt = #line) throws {
            var items = [instance]
            if covered { items.append(makeInstance(11, mesh: 2, x: 0, mask: 1, z: -4)) }
            if duplicate { items.append(makeInstance(12, mesh: 1, x: 1, mask: 1)) }
            let snapshot = makeSnapshot(frameIdentifier: tick, views: [view], instances: items)
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let joint = try XCTUnwrap(Skeleton.Transform(translation: [stretch, 0, 0]))
            let rig = wrongRig ? try XCTUnwrap(Skeleton(id: 82, joints: skin.skeleton.joints, maximumJoints: 2)) : skin.skeleton
            let pose = try XCTUnwrap(rig.pose(localTransforms: [rest, joint]))
            if fallback {
                try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass, frame: frame, skinPose: pose)
                try frame.submit()
                try frame.waitUntilCompleted()
                XCTAssertEqual(frame.status, .completed)
                return
            }
            let jitter: SIMD2<Float> = [tick.isMultiple(of: 2) ? 0.25 : -0.25, 0.125]
            _ = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                frame: frame, scaler: scaler, cameraCutEpoch: cut, skinPose: pose, jitter: jitter)
            XCTAssertEqual(scaler.lastReset, previous == nil, line: line)
            try frame.withBlitCommandEncoder { blit in
                for (texture, offset, bytes) in [(scaler.motion, 0, 4), (pass.depthAttachment.texture!, 640*4, 4),
                                                  (pass.colorAttachments[0].texture!, 640*8, 8)] {
                    blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 180, z: 0),
                              sourceSize: MTLSize(width: 640, height: 1, depth: 1), to: readback,
                              destinationOffset: offset, destinationBytesPerRow: 640*bytes, destinationBytesPerImage: 640*bytes)
                }
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            let pixelsPerMeter = Float(180) / tan(Float.pi/6) / 5
            for x in [270, 320, 370, 390] {
                let point = (Float(x) + 0.5 - jitter.x - 320) / pixelsPerMeter
                let inside = covered || point < 1 + stretch
                let depth = readback.contents().load(fromByteOffset: (640+x)*4, as: Float.self)
                let color = readback.contents().load(fromByteOffset: (640+x)*8, as: SIMD4<Float16>.self)
                XCTAssertEqual(depth < 1, inside, line: line)
                XCTAssertEqual(color.x > 0, inside, line: line)
                let motion = SIMD2<Float>(readback.contents().load(fromByteOffset: x*4, as: SIMD2<Float16>.self))
                // The left edge stays fixed while the right joint stretches the material.
                let weight = (point + 1) / (2 + stretch)
                let dx = !covered && inside ? ((previous ?? stretch) - stretch) * weight * pixelsPerMeter : 0
                XCTAssertEqual(motion.x, dx, accuracy: 0.05, line: line)
                XCTAssertEqual(motion.y, 0, accuracy: 0.05, line: line)
            }
        }
        try sample(1, 0, from: nil)
        try sample(2, 0.25, from: 0)
        try sample(3, 0.25, from: 0.25)
        try sample(4, 0, from: 0.25)
        try sample(5, 0.25, from: nil, cut: 1)
        XCTAssertThrowsError(try sample(6, 0, from: nil, cut: 1, duplicate: true))
        try sample(6, 0, from: nil, cut: 1)
        XCTAssertThrowsError(try sample(7, 0, from: nil, cut: 1, wrongRig: true))
        try sample(7, 0.25, from: nil, cut: 1)
        try sample(8, 0, from: nil, cut: 1, fallback: true)
        try sample(8, 0, from: nil, cut: 1)
        try sample(9, 0.25, from: 0, cut: 1)
        try sample(10, 0, from: nil, cut: 1, covered: true)
        try sample(11, 0.25, from: 0, cut: 1, covered: true)
        try sample(12, 0.25, from: nil, cut: 1)
    }

    func testTemporalSnapshotObliqueSkinCoversVisibleDepth() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Temporal unavailable") }
        let skin = try stretchingSkin()
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: [],
                                                  skinIdentifier: identifier(1), skin: skin)
        let pose = try XCTUnwrap(skin.skeleton.pose(localTransforms: skin.skeleton.joints.map(\.restLocal)))
        _ = try obliqueMotion(renderer, pose: pose)
    }

    func testTemporalSnapshotObliqueMotionInRequiredLibrary() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Temporal unavailable") }
        guard let path = ProcessInfo.processInfo.environment["AEGIS_TEST_SNAPSHOT_BUNDLE"] else {
            throw XCTSkip("Set AEGIS_TEST_SNAPSHOT_BUNDLE to a staged snapshot bundle")
        }
        let bundle = try XCTUnwrap(Bundle(path: path))
        let meshes = [SceneRenderMesh(identifier: identifier(1), mesh: makeOffsetQuad(color: [1, 1, 1], xOffset: -1))]
        let source = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes)
        let staged = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes,
                                               requiredShaderLibraryBundle: bundle)
        XCTAssertEqual(source.shaderLibrarySelection, .source)
        XCTAssertEqual(staged.shaderLibrarySelection, .bundled)
        XCTAssertEqual(try obliqueMotion(staged), try obliqueMotion(source))
    }

    private func obliqueMotion(_ renderer: SceneSnapshotRenderer, pose: Skeleton.Pose? = nil) throws -> Data {
        let device = renderer.device
        let scaler = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        let depth = try target(.depth32Float, scaler.requiredDepthUsage)
        let pass = try makePass(color: target(.rgba16Float, scaler.requiredInputUsage), depth: depth)
        pass.depthAttachment.storeAction = .store
        let count = 640 * 360
        let readback = try XCTUnwrap(device.makeBuffer(length: count * 16, options: .storageModeShared))
        let pitch = simd_quatf(angle: 0.113, axis: [1, 0, 0])
        let view = makeView(1, orientation: try XCTUnwrap(SceneRenderOrientation(xyzw: pitch.vector)),
                            aspectRatio: Float(640) / 360)
        let turn = simd_quatf(angle: 0.71, axis: simd_normalize(SIMD3<Float>(0.3, 1, 0.2)))
        let rotation = try XCTUnwrap(SceneRenderOrientation(xyzw: turn.vector))
        for tick in 1...2 {
            let position = try XCTUnwrap(WorldPosition(meters: [tick == 1 ? 0.25 : 0, 0, -4.7]))
            let place = try XCTUnwrap(SceneRenderPose(position: position, orientation: rotation, scale: [1.2, 0.9, 1]))
            let actor = SceneRenderInstance(identifier: identifier(10), entityIdentifier: identifier(11),
                meshIdentifier: identifier(1), previousPose: place, currentPose: place)
            let scene = makeSnapshot(frameIdentifier: UInt64(tick), views: [view], instances: [actor])
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let jitter: SIMD2<Float> = [tick == 1 ? -0.25 : 0.25, 0.125]
            if let pose {
                _ = try renderer.encodeTemporal(snapshot: scene, viewIdentifier: view.identifier, pass: pass,
                    frame: frame, scaler: scaler, cameraCutEpoch: 0, skinPose: pose, jitter: jitter)
            } else {
                _ = try renderer.encodeTemporal(snapshot: scene, viewIdentifier: view.identifier, pass: pass,
                    frame: frame, scaler: scaler, cameraCutEpoch: 0, jitter: jitter)
            }
            XCTAssertEqual(scaler.lastReset, tick == 1)
            if tick == 2 {
                let color = try XCTUnwrap(pass.colorAttachments[0].texture)
                try frame.withBlitCommandEncoder { blit in
                    for (texture, offset, stride) in [(depth, 0, 4), (scaler.motion, count * 4, 4), (color, count * 8, 8)] {
                        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                            sourceSize: MTLSize(width: 640, height: 360, depth: 1), to: readback, destinationOffset: offset,
                            destinationBytesPerRow: 640 * stride, destinationBytesPerImage: count * stride)
                    }
                }
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
        }
        // Camera pitch leaves the actor's horizontal travel parallel to the image plane.
        // Recover distance from the actual raster depth, independent of the velocity pass.
        let focalLength = Float(180) / tan(Float.pi / 6)
        var covered = 0, wrong = 0
        for i in 0..<count {
            let z = readback.contents().load(fromByteOffset: i * 4, as: Float.self)
            let motion = SIMD2<Float>(readback.contents().load(fromByteOffset: (count + i) * 4, as: SIMD2<Float16>.self))
            let dx = z < 1 ? 0.25 * focalLength * (1 - 0.999 * z) / 0.1 : 0
            if z < 1 { covered += 1 }
            if !(abs(motion.x - dx) <= 0.05 && abs(motion.y) <= 0.05) { wrong += 1 }
        }
        XCTAssertGreaterThan(covered, 5000)
        XCTAssertEqual(wrong, 0)
        return Data(bytes: readback.contents(), count: count * 16)
    }

    func testTemporalSnapshotVertexMotionAndRecovery() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Temporal unavailable") }
        let scaler = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
        let meshes: [SceneRenderMesh] = (1...3).map { (i: Int) -> SceneRenderMesh in
            let mesh = makeOffsetQuad(color: [1, 1, 1], xOffset: Float(i) * 0.5 - 2)
            let target: SceneRenderIdentifier? = i < 3 ? identifier(UInt64(i+1)) : nil
            return SceneRenderMesh(identifier: identifier(UInt64(i)), mesh: mesh, vertexTarget: target)
        }
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes)
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360, mipmapped: false)
            info.storageMode = .private
            info.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: info))
        }
        let pass = try makePass(color: target(.rgba16Float, scaler.requiredInputUsage),
                                depth: target(.depth32Float, scaler.requiredDepthUsage))
        pass.depthAttachment.storeAction = .store
        let result = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let view = makeView(1, aspectRatio: Float(640)/360)
        func check(_ tick: UInt64, _ mesh: UInt64, _ weight: Float, _ expected: Float?,
                   cut: UInt64 = 0, covered: Bool = false, invalid: Bool = false, id: UInt64 = 10,
                   distant: Bool = false, line: UInt = #line) throws {
            var items = [try XCTUnwrap(makeInstance(id, mesh: mesh, x: 0, mask: 1, z: distant ? -50 : -5).blendingVertices(by: weight))]
            if covered { items.append(makeInstance(11, mesh: 2, x: 0, mask: 1, z: distant ? -49.995 : -4)) }
            let snapshot = makeSnapshot(frameIdentifier: tick, views: [view], instances: items)
            let frame = try renderer.beginFrame()
            let jitter: SIMD2<Float> = [invalid ? 0.6 : (tick.isMultiple(of: 2) ? 0.25 : -0.25), 0.125]
            _ = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                frame: frame, scaler: scaler, cameraCutEpoch: cut, jitter: jitter)
            XCTAssertEqual(scaler.lastReset, expected == nil, line: line)
            try frame.withBlitCommandEncoder {
                $0.copy(from: scaler.motion, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 320, y: 180, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                        to: result, destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed else { return XCTFail("Motion command failed", line: line) }
            let velocity = SIMD2<Float>(result.contents().load(as: SIMD2<Float16>.self))
            XCTAssertEqual(velocity.x, expected ?? 0, accuracy: 0.05, line: line)
            XCTAssertEqual(velocity.y, 0, accuracy: 0.05, line: line)
        }
        let step = Float(180) / tan(Float.pi/6) * 0.25 / 5
        try check(1, 1, 0.25, nil)
        try check(2, 1, 0.75, -step)
        try check(3, 2, 0.25, -step)
        try check(4, 1, 0.75, step)
        try check(5, 3, 0, nil)
        try check(7, 2, 0.5, nil)
        try check(8, 2, 0, nil, cut: 1)
        XCTAssertThrowsError(try check(9, 2, 0.5, nil, cut: 1, invalid: true))
        try check(9, 2, 0.5, nil, cut: 1)
        try check(10, 2, 0, step, cut: 1)
        try check(11, 2, 0.5, nil, cut: 1, id: 12)
        try check(12, 2, 0, nil, cut: 1, covered: true)
        try check(13, 2, 0.5, 0, cut: 1, covered: true)
        try check(14, 2, 0, nil, covered: true, distant: true)
        try check(15, 2, 0.5, 0, covered: true, distant: true)
        try check(16, 2, 0, nil, distant: true)
        try check(17, 2, 0.5, -step/10, distant: true)

        // Count every input before filtering, including instances outside the view mask.
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1025,
                                                             maximumLogicalBytes: 1_048_576))
        let restricted = makeView(1, mask: 1, aspectRatio: Float(640)/360)
        let hidden = (0..<1025).map { makeInstance(UInt64($0 + 20), mesh: 1, x: 0, mask: 2) }
        func admit(_ count: Int) throws {
            let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 18, interpolationAlpha: 0,
                views: [restricted], instances: Array(hidden.prefix(count)), budget: budget))
            let frame = try renderer.beginFrame()
            _ = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                frame: frame, scaler: scaler, cameraCutEpoch: 0)
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
        }
        XCTAssertThrowsError(try admit(1025)) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .invalidRenderTarget)
        }
        try check(18, 2, 0, nil, distant: true)
        try admit(1024)

        // A native interval can reuse the next logical frame identifier.
        try check(19, 2, 0, nil, distant: true)
        try check(20, 2, 0.5, -step/10, distant: true)
        scaler.invalidateHistory()
        scaler.invalidateHistory()
        try check(21, 2, 0, nil, distant: true)
        try check(22, 2, 0.5, -step/10, distant: true)
    }

    func testTemporalSnapshotResetsOnDiscreteSceneInputsWithoutRosterChange() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Temporal unavailable") }
        let scaler = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: [
            SceneRenderMesh(identifier: identifier(1), mesh: makeQuad(color: [1, 0, 0]))
        ])
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360, mipmapped: false)
            info.storageMode = .private
            info.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: info))
        }
        let pass = makePass(color: try target(.rgba16Float, scaler.requiredInputUsage),
                            depth: try target(.depth32Float, scaler.requiredDepthUsage))
        pass.depthAttachment.storeAction = .store
        let item = makeInstance(1, mesh: 1, x: 0, mask: 1)
        func check(_ frameID: UInt64, mask: UInt64 = 1, red: Double = 0,
                   response: SceneSpecularResponse? = nil, reset: Bool) throws {
            pass.colorAttachments[0].clearColor = MTLClearColorMake(red, 0, 0, 1)
            let view = makeView(1, mask: mask, aspectRatio: Float(640)/360).withSpecularResponse(response)
            let snapshot = makeSnapshot(frameIdentifier: frameID, views: [view], instances: [item])
            let frame = try renderer.beginFrame()
            _ = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view.identifier, pass: pass,
                frame: frame, scaler: scaler, cameraCutEpoch: 0)
            XCTAssertEqual(scaler.lastReset, reset)
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
        }
        try check(1, reset: true)
        try check(2, reset: false)
        try check(3, red: 0.5, reset: true)
        try check(4, red: 0.5, reset: false)
        // Both masks retain the same instance; semantic visibility changes nevertheless reset.
        try check(5, mask: 3, red: 0.5, reset: true)
        try check(6, mask: 3, red: 0.5, reset: false)
        XCTAssertThrowsError(try check(7, mask: 3, red: .nan, reset: true))
        try check(7, mask: 3, red: 0.5, reset: true)
        func response(_ energy: Float) throws -> SceneSpecularResponse {
            try XCTUnwrap(SceneSpecularResponse(normal: [0, 0, 1], tangent: [1, 0, 0],
                baseColor: [1, 0, 0], roughness: 0.1, center: .zero, halfExtent: [1, 1],
                radiance: .init(repeating: [energy, 0, 0], count: 25)))
        }
        try check(8, mask: 3, red: 0.5, response: response(1), reset: true)
        try check(9, mask: 3, red: 0.5, response: response(1), reset: false)
        try check(10, mask: 3, red: 0.5, response: response(2), reset: true)
        try check(11, mask: 3, red: 0.5, reset: true)
        try check(12, mask: 3, red: 0.5, reset: false)
    }

    private func makeTexturedQuad(baseColor: SceneMesh.BaseColor,
                                  metallicRoughnessMap: SceneMesh.LinearTexture? = nil,
                                  normalMap: SceneMesh.LinearTexture? = nil,
                                  scalarFactors: Bool = false) -> SceneMesh {
        let normal = SIMD3<Float>(0, 0, 1)
        let tangent: SIMD4<Float>? = normalMap == nil ? nil : [1, 0, 0, 1]
        let vertices = [
            SceneMesh.Vertex(position: [-1, -1, 0], normal: normal, uv: [0, 0], tangent: tangent),
            SceneMesh.Vertex(position: [1, -1, 0], normal: normal, uv: [1, 0], tangent: tangent),
            SceneMesh.Vertex(position: [1, 1, 0], normal: normal, uv: [1, 1], tangent: tangent),
            SceneMesh.Vertex(position: [-1, 1, 0], normal: normal, uv: [0, 1], tangent: tangent)
        ]
        let factors: SceneMesh.MetallicRoughness? = metallicRoughnessMap == nil && normalMap == nil && !scalarFactors
            ? nil : SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)
        let material = SceneMesh.Material(handle: .init(rawValue: 0), linearColor: [1, 1, 1],
                                          baseColor: baseColor, metallicRoughness: factors,
                                          metallicRoughnessMap: metallicRoughnessMap, normalMap: normalMap)!
        let submesh = SceneMesh.Submesh(indexRange: 0..<6, material: material.handle)!
        return SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                         materials: [material], submeshes: [submesh])!
    }

    private func centralMeanAbsoluteRGBDifference(_ lhs: [UInt8], _ rhs: [UInt8],
                                                 size: Int, regionSize: Int) -> Double {
        let start = (size - regionSize) / 2
        var total = 0.0
        var count = 0
        for y in start..<(start + regionSize) {
            for x in start..<(start + regionSize) {
                let offset = (y * size + x) * 4
                for channel in 0..<3 {
                    total += abs(Double(lhs[offset + channel]) - Double(rhs[offset + channel]))
                    count += 1
                }
            }
        }
        return total / Double(count)
    }

    private func makeQuad(color: SIMD3<Float>, emissiveFactor: SIMD3<Float> = .zero) -> SceneMesh {
        let normal = SIMD3<Float>(0, 0, 1)
        let vertices = [
            SceneMesh.Vertex(position: [-1, -1, 0], normal: normal, uv: [0, 0]),
            SceneMesh.Vertex(position: [1, -1, 0], normal: normal, uv: [1, 0]),
            SceneMesh.Vertex(position: [1, 1, 0], normal: normal, uv: [1, 1]),
            SceneMesh.Vertex(position: [-1, 1, 0], normal: normal, uv: [0, 1])
        ]
        let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
        return SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                         linearColor: color, metallicRoughness: factors,
                         emissiveFactor: emissiveFactor)!
    }

    private func makeOffsetQuad(color: SIMD3<Float>, xOffset: Float) -> SceneMesh {
        let normal = SIMD3<Float>(0, 0, 1)
        let vertices = [
            SceneMesh.Vertex(position: [xOffset, -1, 0], normal: normal, uv: [0, 0]),
            SceneMesh.Vertex(position: [xOffset + 2, -1, 0], normal: normal, uv: [1, 0]),
            SceneMesh.Vertex(position: [xOffset + 2, 1, 0], normal: normal, uv: [1, 1]),
            SceneMesh.Vertex(position: [xOffset, 1, 0], normal: normal, uv: [0, 1])
        ]
        let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
        return SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                         linearColor: color, metallicRoughness: factors)!
    }

    private func makeOffsetTriangle(color: SIMD3<Float>, xOffset: Float) -> SceneMesh {
        let normal = SIMD3<Float>(0, 0, 1)
        let vertices = [
            SceneMesh.Vertex(position: [xOffset, -1, 0], normal: normal),
            SceneMesh.Vertex(position: [xOffset + 2, -1, 0], normal: normal),
            SceneMesh.Vertex(position: [xOffset + 2, 1, 0], normal: normal)
        ]
        let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
        return SceneMesh(vertices: vertices, indices: [0, 1, 2],
                         linearColor: color, metallicRoughness: factors)!
    }

    private func makeTriangle(color: SIMD3<Float>) -> SceneMesh {
        let normal = SIMD3<Float>(0, 0, 1)
        let vertices = [
            SceneMesh.Vertex(position: [-1, -1, 0], normal: normal),
            SceneMesh.Vertex(position: [1, -1, 0], normal: normal),
            SceneMesh.Vertex(position: [1, 1, 0], normal: normal)
        ]
        let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
        return SceneMesh(vertices: vertices, indices: [0, 1, 2],
                         linearColor: color, metallicRoughness: factors)!
    }

    private func makeTarget(device: any MTLDevice, format: MTLPixelFormat, size: Int) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                                                                   width: size, height: size,
                                                                   mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        return device.makeTexture(descriptor: descriptor)
    }

    private func makePass(color: any MTLTexture, depth: any MTLTexture) -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        return pass
    }

    private func makeSnapshot(frameIdentifier: UInt64 = 42, views: [SceneRenderView],
                              instances: [SceneRenderInstance]) -> RenderSceneSnapshot {
        RenderSceneSnapshot(frameIdentifier: frameIdentifier, interpolationAlpha: 0.25, views: views, instances: instances,
                            budget: SceneRenderSnapshotBudget(maximumViews: 16, maximumInstances: 32,
                                                              maximumLogicalBytes: 1_048_576)!)!
    }

    private func makeView(_ id: UInt64, mask: UInt64 = .max,
                          origin: WorldPosition = WorldPosition(meters: .zero)!,
                          cameraX: Double = 0,
                          cameraZ: Double = 0,
                          maximumAxisOffsetMeters: Double = 10_000,
                          orientation: SceneRenderOrientation = .identity,
                          directionalLight: SceneRenderDirectionalLight? = nil,
                          verticalFieldOfViewRadians: Float = Float.pi / 3,
                          aspectRatio: Float = 1,
                          nearPlaneMeters: Float = 0.1) -> SceneRenderView {
        let cameraPosition = origin.offset(by: [cameraX, 0, cameraZ])!
        let camera = SceneCameraPose(position: cameraPosition, orientation: orientation)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: verticalFieldOfViewRadians,
                                                   aspectRatio: aspectRatio, nearPlaneMeters: nearPlaneMeters,
                                                   farPlaneMeters: 100)!
        return SceneRenderView(identifier: identifier(id), previousCameraPose: camera, currentCameraPose: camera,
                               projection: projection, worldOrigin: origin,
                               maximumAxisOffsetMeters: maximumAxisOffsetMeters, visibilityMask: mask,
                               directionalLight: directionalLight)!
    }

    private func makeInstance(_ id: UInt64, mesh: UInt64, x: Double, mask: UInt64,
                              scale: SIMD3<Float> = SIMD3(repeating: 1),
                              z: Double = -5) -> SceneRenderInstance {
        makeInstance(id, mesh: mesh, previousX: x, currentX: x, mask: mask, scale: scale, z: z)
    }

    private func makeInstance(_ id: UInt64, mesh: UInt64, previousX: Double,
                              currentX: Double, mask: UInt64,
                              scale: SIMD3<Float> = SIMD3(repeating: 1),
                              z: Double = -5) -> SceneRenderInstance {
        let previous = SceneRenderPose(position: WorldPosition(meters: [previousX, 0, z])!,
                                       orientation: .identity, scale: scale)!
        let current = SceneRenderPose(position: WorldPosition(meters: [currentX, 0, z])!,
                                      orientation: .identity, scale: scale)!
        return SceneRenderInstance(identifier: identifier(id), entityIdentifier: identifier(id + 100),
                                   meshIdentifier: identifier(mesh), previousPose: previous,
                                   currentPose: current, visibilityMask: mask)
    }

    private func identifier(_ rawValue: UInt64) -> SceneRenderIdentifier {
        SceneRenderIdentifier(rawValue: rawValue)!
    }

    private func makeLODGroup(full: UInt64, coarse: UInt64,
                              error: Float) -> SceneRenderLODGroup? {
        makeLODGroup(full: identifier(full), coarse: identifier(coarse), error: error)
    }

    private func makeLODGroup(full: SceneRenderIdentifier, coarse: SceneRenderIdentifier,
                              error: Float) -> SceneRenderLODGroup? {
        guard let fullLevel = SceneRenderLODLevel(meshIdentifier: full, geometricErrorMeters: 0),
              let coarseLevel = SceneRenderLODLevel(meshIdentifier: coarse, geometricErrorMeters: error) else {
            return nil
        }
        return SceneRenderLODGroup(identifier: full, levels: [fullLevel, coarseLevel])
    }

    private func compile(_ snapshot: RenderSceneSnapshot,
                         resolved: Set<SceneRenderIdentifier>,
                         submeshes: [SceneRenderIdentifier: Int],
                         lodGroups: [SceneRenderIdentifier: SceneSnapshotLODGroupConfiguration],
                         maximumError: Float?, viewportWidth: Int? = nil,
                         viewportHeight: Int) throws -> SceneSnapshotSubmissionPlan {
        try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: identifier(1), layerMask: .max,
            resolvedMeshIdentifiers: resolved, submeshCounts: submeshes,
            maximumInstances: 32, maximumDrawCalls: 32, lodGroups: lodGroups,
            maximumProjectedErrorPixels: maximumError, viewportWidth: viewportWidth,
            viewportHeight: viewportHeight
        )
    }
}

extension SceneSnapshotRendererTests {
    private func graphOutput(_ device: any MTLDevice, size: Int = 64) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: size, height: size, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .pixelFormatView]
        descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    func testMetal4SnapshotGraphSharesMaterialBindingsAndGroupOffsets() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let green = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [0, 255, 0, 255]))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [140, 128, 254, 255]))
        let quad = makeQuad(color: [1, 0, 0])
        let blue = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 9), linearColor: [0, 0, 1]))
        let split = try XCTUnwrap(SceneMesh(vertices: quad.vertices, indices: quad.indices,
            materials: [quad.materials[0], blue], submeshes: [
                try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: quad.materials[0].handle)),
                try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<6, material: blue.handle))
            ]))
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: [
            SceneRenderMesh(identifier: identifier(2), mesh: split),
            SceneRenderMesh(identifier: identifier(3), mesh: makeTexturedQuad(baseColor: green, normalMap: normal))
        ])
        let view = makeView(1, directionalLight: SceneRenderDirectionalLight(
            directionTowardLight: [0.2, 0.3, 1], linearColor: [1, 1, 1], intensity: 2))
        let snapshot = makeSnapshot(views: [view], instances: [
            makeInstance(1, mesh: 3, x: 1.25, mask: 1),
            makeInstance(2, mesh: 2, x: -1.25, mask: 1),
            makeInstance(3, mesh: 2, x: -1.25, mask: 1, z: -6)
        ])
        let graph = try Metal4SnapshotGraph(renderer: renderer)
        let clear = MTLClearColorMake(0.04, 0.04, 0.04, 1)
        for (index, size) in [64, 96, 64].enumerated() {
            let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                            width: size, height: size)
            let reference = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                              width: size, height: size)
            let expected = try graphOutput(device, size: size)
            let output = try graphOutput(device, size: size)
            let frame = try renderer.beginFrame()
            let stats = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: view.identifier,
                renderTargets: reference, pass: reference.makeRenderPassDescriptor(clearColor: clear), frame: frame)
            try renderer.encodeResolve(renderTargets: reference, to: expected, frame: frame)
            // Neither a stale copy nor a skipped resolve may reproduce the reference.
            try frame.withRenderCommandEncoder(descriptor: targets.makeRenderPassDescriptor(
                clearColor: MTLClearColorMake(1, 0, 1, 1))) { _ in }
            let sentinel = [UInt8](repeating: 0x55, count: size * size * 4)
            output.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0,
                           withBytes: sentinel, bytesPerRow: size * 4)
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            let submitted = try graph.submit(snapshot: snapshot, viewIdentifier: view.identifier,
                                              renderTargets: targets, to: output, clearColor: clear)
            XCTAssertGreaterThan(try submitted.wait(), 0)
            XCTAssertEqual(submitted.reusedStorage, index > 0)
            XCTAssertEqual(submitted.statistics, stats)
            XCTAssertEqual(stats.drawCalls, 3)
            XCTAssertEqual(stats.submittedInstances, 3)
            func pixels(_ texture: any MTLTexture) -> [UInt8] {
                var values = [UInt8](repeating: 0, count: size * size * 4)
                texture.getBytes(&values, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
                return values
            }
            let bytes = pixels(output)
            XCTAssertTrue(bytes == pixels(expected))
            XCTAssertGreaterThan(bytes[0], 0)
            XCTAssertGreaterThan(countDominant(bytes, size: size, channel: 2, leftHalf: true), 100)
            XCTAssertGreaterThan(countDominant(bytes, size: size, channel: 0, leftHalf: true), 100)
            XCTAssertGreaterThan(countDominant(bytes, size: size, channel: 1, leftHalf: false), 100)
        }
        XCTAssertEqual(graph.status.cachedSlots, 1)
        graph.stopAdmission()
        XCTAssertTrue(graph.status.isDrained)
        XCTAssertEqual(graph.status.cachedSlots, 0)
    }

    func testMetal4SnapshotGraphRefusesInvalidInputsAndRetiresFailedSubmission() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: [])
        let target = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                       width: 64, height: 64)
        let output = try graphOutput(device)
        let clear = MTLClearColorMake(1, 0, 0, 1)
        let view = makeView(1, mask: 1)
        let snapshot = makeSnapshot(views: [view], instances: [])
        let graph = try Metal4SnapshotGraph(renderer: renderer, rejectFeedback: true)
        func submit(_ output: any MTLTexture, _ color: MTLClearColor = MTLClearColorMake(0, 1, 0, 1))
            throws -> Metal4SnapshotGraph.Submission {
            try graph.submit(snapshot: snapshot, viewIdentifier: view.identifier,
                             renderTargets: target, to: output, clearColor: color)
        }
        let parentView = try XCTUnwrap(output.makeTextureView(pixelFormat: output.pixelFormat))
        for texture in [parentView, target.colorTexture, try graphOutput(device, size: 32)] {
            XCTAssertThrowsError(try submit(texture)) { error in
                XCTAssertEqual(error as? Metal4SnapshotGraph.Failure, .invalid)
            }
        }
        XCTAssertThrowsError(try submit(output, MTLClearColorMake(0, .nan, 1, 1)))
        XCTAssertEqual(graph.status.cachedSlots, 0)
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1025,
                                                              maximumLogicalBytes: 1_048_576))
        let hidden = (0..<1025).map { makeInstance(UInt64($0 + 20), mesh: 1, x: 0, mask: 2) }
        let large = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0, views: [view],
                                                       instances: hidden, budget: budget))
        XCTAssertThrowsError(try graph.submit(snapshot: large, viewIdentifier: view.identifier,
                                              renderTargets: target, to: output, clearColor: clear)) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .tooManyInstances(actual: 1025, limit: 1024))
        }
        XCTAssertTrue(graph.status.accepting)
        XCTAssertEqual(graph.status.inFlight, 0)
        let sheet = try XCTUnwrap(SceneGlazing(minimum: WorldPosition(meters: [-1, -1, -5])!,
            maximum: WorldPosition(meters: [1, 1, -5])!, absorption: 0.2, upper: [0, 0, 1], lower: [0, 0, 1]))
        let transparent = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 42, interpolationAlpha: 1,
            views: [view], instances: [], budget: budget, localLights: nil, rain: nil, glazing: sheet))
        XCTAssertThrowsError(try graph.submit(snapshot: transparent, viewIdentifier: view.identifier,
                                              renderTargets: target, to: output, clearColor: clear)) { error in
            XCTAssertEqual(error as? Metal4SnapshotGraph.Failure, .unsupported)
        }
        let refused = try submit(output)
        XCTAssertThrowsError(try refused.wait()) { error in
            XCTAssertEqual(error as? Metal4SnapshotGraph.Failure, .rejected)
        }
        XCTAssertTrue(graph.status.failed && graph.status.isDrained)
        XCTAssertEqual(graph.status.cachedSlots, 0)
        XCTAssertThrowsError(try submit(output))
        let fresh = try Metal4SnapshotGraph(renderer: renderer)
        let freshTarget = try target.resized(width: 32, height: 32)
        let next = try graphOutput(device, size: 32)
        let recovered = try fresh.submit(snapshot: snapshot, viewIdentifier: view.identifier,
                                         renderTargets: freshTarget, to: next, clearColor: clear)
        XCTAssertGreaterThan(try recovered.wait(), 0)
        XCTAssertFalse(recovered.reusedStorage)
        var rgba = SIMD4<UInt8>.zero
        next.getBytes(&rgba, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        XCTAssertEqual(rgba, [0, 0, 255, 255])
    }

    func testMetal4SnapshotGraphKeepsGenerationWhileFeedbackIsDelayed() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: [])
        let graph = try Metal4SnapshotGraph(renderer: renderer) {
            arrived.signal()
            _ = release.wait(timeout: .now() + .seconds(5))
            return false // A late rejection cannot replace an observed timeout.
        }
        let budget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 8 << 20)
        let view = makeView(1)
        let snapshot = makeSnapshot(views: [view], instances: [])
        let clear = MTLClearColorMake(0.25, 0.5, 1, 1)
        let output = try graphOutput(device)
        weak var held: SceneSnapshotRenderTargetSet?
        let submitted = try autoreleasepool {
            let target = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                           width: 64, height: 64, residencyBudget: budget)
            held = target
            let submission = try graph.submit(snapshot: snapshot, viewIdentifier: view.identifier,
                                               renderTargets: target, to: output, clearColor: clear)
            XCTAssertEqual(arrived.wait(timeout: .now() + .seconds(3)), .success)
            let replacement = try target.resized(width: 96, height: 96)
            XCTAssertGreaterThanOrEqual(budget.reservedByteCount, target.allocatedByteCount + replacement.allocatedByteCount)
            let bigger = try graphOutput(device, size: 96)
            XCTAssertThrowsError(try graph.submit(snapshot: snapshot, viewIdentifier: view.identifier,
                                                  renderTargets: replacement, to: bigger, clearColor: clear)) { error in
                XCTAssertEqual(error as? Metal4FrameScheduler.Failure, .busy)
            }
            return submission
        }
        XCTAssertNotNil(held)
        XCTAssertGreaterThan(budget.reservedByteCount, 0)
        XCTAssertThrowsError(try submitted.wait(until: .now())) { error in
            XCTAssertEqual(error as? Metal4SnapshotGraph.Failure, .timeout)
        }
        XCTAssertFalse(graph.status.accepting)
        XCTAssertEqual(graph.status.inFlight, 1)
        release.signal()
        let limit = DispatchTime.now() + .seconds(3)
        while (!graph.status.isDrained || held != nil || budget.reservedByteCount != 0), DispatchTime.now() < limit {
            Thread.sleep(forTimeInterval: 0.001)
        }
        XCTAssertTrue(graph.status.isDrained)
        XCTAssertNil(held)
        XCTAssertEqual(budget.reservedByteCount, 0)
        XCTAssertEqual(graph.status.cachedSlots, 0)
        XCTAssertTrue(graph.status.failed)
        XCTAssertThrowsError(try submitted.wait()) { error in
            XCTAssertEqual(error as? Metal4SnapshotGraph.Failure, .timeout)
        }
    }
}
