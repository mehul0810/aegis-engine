import XCTest
import simd
import AegisCore

final class SceneLocalLightTests: XCTestCase {
    private func world(_ x: Double = 0, _ y: Double = 0, _ z: Double = 0) -> WorldPosition {
        WorldPosition(meters: [x, y, z])!
    }

    func testWetReflectionPanelRequiresFiniteDimensionsAndPointRange() throws {
        for size: SIMD2<Float> in [[0,1], [1,-1], [.nan,1], [1,.infinity], [17,1]] {
            XCTAssertNil(SceneLightPanel(plane: .xz, halfSizeMeters: size))
        }
        let panel = try XCTUnwrap(SceneLightPanel(plane: .xy, halfSizeMeters: [3,4]))
        func emitter(_ range: Float, cone: SceneSpotCone? = nil) -> SceneLocalLight? {
            SceneLocalLight(identifier: SceneRenderIdentifier(rawValue: 1)!, position: world(),
                            linearColor: [1,1,1], intensity: 1, rangeMeters: range,
                            spotCone: cone, reflectionPanel: panel)
        }
        XCTAssertEqual(emitter(5)?.reflectionPanel, panel)
        XCTAssertNil(emitter(4.99))
        XCTAssertNil(emitter(6, cone: SceneSpotCone(direction: [0,1,0], innerCosine: 1, outerCosine: 0)))
        XCTAssertNil(light(1).reflectionPanel)
    }

    private func view(_ id: UInt64, origin: WorldPosition, mask: UInt64 = .max,
                      maximumOffset: Double = 100) -> SceneRenderView {
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
                                                    aspectRatio: 1, nearPlaneMeters: 0.1,
                                                    farPlaneMeters: 100)!
        return SceneRenderView(identifier: SceneRenderIdentifier(rawValue: id)!,
                               previousCameraPose: camera, currentCameraPose: camera,
                               projection: projection, worldOrigin: origin,
                               maximumAxisOffsetMeters: maximumOffset, visibilityMask: mask)!
    }

    private func light(_ id: UInt64, position: WorldPosition = WorldPosition(meters: .zero)!,
                       mask: UInt64 = .max, cone: SceneSpotCone? = nil) -> SceneLocalLight {
        SceneLocalLight(identifier: SceneRenderIdentifier(rawValue: id)!, position: position,
                        linearColor: [1, 0.5, 0.25], intensity: 4, rangeMeters: 2,
                        visibilityMask: mask, spotCone: cone)!
    }

    func testViewMasksOrderOriginAndBudgetRejection() throws {
        let origin = world(1_000_000_000_000)
        let first = light(8, position: world(1_000_000_000_002), mask: 1)
        let second = light(3, position: world(1_000_000_000_003), mask: 1)
        let other = light(5, position: world(1_000_000_000_004), mask: 2)
        let set = try XCTUnwrap(SceneLocalLightSet([first, other, second]))
        let a = try XCTUnwrap(set.selected(in: view(1, origin: origin, mask: 1), maximumLights: 2))
        XCTAssertEqual(a.map(\.light.identifier.rawValue), [3, 8])
        XCTAssertEqual(a.map(\.localPosition), [[3, 0, 0], [2, 0, 0]])
        let b = try XCTUnwrap(set.selected(in: view(2, origin: origin, mask: 2), maximumLights: 1))
        XCTAssertEqual(b.map(\.light.identifier.rawValue), [5])
        XCTAssertNil(set.selected(in: view(1, origin: origin, mask: 1), maximumLights: 1))
        XCTAssertNil(set.selected(in: view(1, origin: origin), maximumLights: 33))
        XCTAssertNil(set.selected(in: view(1, origin: origin), maximumLights: -1))
        XCTAssertEqual(try XCTUnwrap(set.selected(in: view(1, origin: origin, mask: 0), maximumLights: 0)).count, 0)
        let shifted = try XCTUnwrap(set.selected(in: view(1, origin: world(1_000_000_000_001), mask: 1), maximumLights: 2))
        XCTAssertEqual(shifted[1].localPosition, [1, 0, 0])
        XCTAssertEqual(try XCTUnwrap(a[1].radiance(at: [3, 0, 0])),
                       try XCTUnwrap(shifted[1].radiance(at: [2, 0, 0])))
        XCTAssertNil(set.selected(in: view(1, origin: origin, mask: 1, maximumOffset: 1), maximumLights: 2))
        XCTAssertNotNil(set.selected(in: view(1, origin: origin, mask: 0, maximumOffset: 1), maximumLights: 0))
    }

    func testPointFalloffAndSpotCutoff() throws {
        let point = try XCTUnwrap(SceneLocalLightSet([light(1)])?.selected(in: view(1, origin: world()), maximumLights: 1)?.first)
        XCTAssertEqual(try XCTUnwrap(point.radiance(at: .zero)), [4, 2, 1])
        let atOne = try XCTUnwrap(point.radiance(at: [1, 0, 0]))
        XCTAssertEqual(atOne.x, 1.125, accuracy: 0.00001)
        XCTAssertEqual(atOne.y, 0.5625, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(point.radiance(at: [2, 0, 0])), .zero)
        XCTAssertEqual(try XCTUnwrap(point.radiance(at: [3, 0, 0])), .zero)
        XCTAssertNil(point.radiance(at: [.nan, 0, 0]))
        let cone = try XCTUnwrap(SceneSpotCone(direction: [0, 0, 8], innerCosine: 1, outerCosine: 0.5))
        let spot = try XCTUnwrap(SceneLocalLightSet([light(2, cone: cone)])?.selected(in: view(1, origin: world()), maximumLights: 1)?.first)
        XCTAssertEqual(try XCTUnwrap(spot.radiance(at: .zero)).x, 4, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(spot.radiance(at: [0, 0, 1])).x, 1.125, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(spot.radiance(at: [1, 0, 0])).x, 0, accuracy: 0.00001)
        // An off-midpoint witness distinguishes cubic smoothstep from a linear ramp.
        let oneQuarter = SIMD3<Float>(sqrt(39.0) / 8, 0, 0.625)
        XCTAssertEqual(try XCTUnwrap(spot.radiance(at: oneQuarter)).x, 1.125 * 0.15625, accuracy: 0.00001)
        let halfway = SIMD3<Float>(sqrt(7.0) / 4, 0, 0.75)
        XCTAssertEqual(try XCTUnwrap(spot.radiance(at: halfway)).x, 0.5625, accuracy: 0.00001)
    }

    func testFullViewBudgetAccepts32AndRejects33WithoutTruncation() throws {
        let camera = view(1, origin: world())
        let lights = (1...32).map { light(UInt64($0)) }
        let fullSet = try XCTUnwrap(SceneLocalLightSet(lights.reversed()))
        let selected = try XCTUnwrap(fullSet.selected(in: camera, maximumLights: 32))
        XCTAssertEqual(selected.map(\.light.identifier.rawValue), (1...32).map(UInt64.init))
        let overflowing = try XCTUnwrap(SceneLocalLightSet(lights + [light(33)]))
        XCTAssertNil(overflowing.selected(in: camera, maximumLights: 32))
        XCTAssertEqual(SceneLocalLightSet([])?.selected(in: camera, maximumLights: 0), [])
    }

    func testInvalidValuesAndLightSetBounds() throws {
        let id = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        XCTAssertNil(SceneRenderIdentifier(rawValue: 0))
        XCTAssertNil(SceneSpotCone(direction: .zero, innerCosine: 1, outerCosine: 0))
        XCTAssertNil(SceneSpotCone(direction: [0, .infinity, 0], innerCosine: 1, outerCosine: 0))
        XCTAssertNil(SceneSpotCone(direction: [0, 0, 1], innerCosine: 0.5, outerCosine: 0.5))
        XCTAssertNil(SceneSpotCone(direction: [0, 0, 1], innerCosine: 1, outerCosine: -0.1))
        XCTAssertNil(SceneLocalLight(identifier: id, position: world(), linearColor: [1, .nan, 0], intensity: 1, rangeMeters: 1))
        XCTAssertNil(SceneLocalLight(identifier: id, position: world(), linearColor: [1, 1, 1], intensity: -1, rangeMeters: 1))
        XCTAssertNil(SceneLocalLight(identifier: id, position: world(), linearColor: [1, 1, 1], intensity: 65, rangeMeters: 1))
        XCTAssertNil(SceneLocalLight(identifier: id, position: world(), linearColor: [1, 1, 1], intensity: 1, rangeMeters: 0))
        XCTAssertNil(SceneLocalLight(identifier: id, position: world(), linearColor: [1, 1, 1], intensity: 1, rangeMeters: 4097))
        XCTAssertNotNil(SceneLocalLight(identifier: id, position: world(), linearColor: [0, 1, 0], intensity: 64, rangeMeters: 4096))
        XCTAssertNil(SceneLocalLightSet([light(1), light(1)]))
        XCTAssertNotNil(SceneLocalLightSet((1...256).map { light(UInt64($0)) }))
        XCTAssertNil(SceneLocalLightSet((1...257).map { light(UInt64($0)) }))
    }
    func testSnapshotSelectsAndAccountsForEachViewIndependently() throws {
        let a = view(1, origin: world(100), mask: 1)
        let b = view(2, origin: world(105), mask: 2)
        let first = light(8, position: world(102), mask: 1)
        let second = light(3, position: world(103), mask: 1)
        let both = light(5, position: world(104), mask: 3)
        let set = try XCTUnwrap(SceneLocalLightSet([first, both, second]))
        let aID = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        let bID = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let atmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [0.2, 0.3, 0.4],
                                                      extinctionPerMeter: 0.02, wetness: 0.5))
        let keyBytes = MemoryLayout<SceneRenderIdentifier>.stride
        let expected = 2 * MemoryLayout<SceneRenderView>.stride
            + keyBytes + MemoryLayout<SceneAtmosphere>.stride
            + 2 * keyBytes + 4 * MemoryLayout<SceneViewLocalLight>.stride
        let exact = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 2, maximumInstances: 0,
                                                            maximumLogicalBytes: expected))
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 10, interpolationAlpha: 1,
            views: [a, b], instances: [], budget: exact, localLights: set, atmospheres: [bID: atmosphere],
            maximumLightsPerView: 3))
        XCTAssertEqual(snapshot.lightsByView[aID]?.map(\.light.identifier.rawValue), [3, 5, 8])
        XCTAssertEqual(snapshot.lightsByView[aID]?.map(\.localPosition), [[3, 0, 0], [4, 0, 0], [2, 0, 0]])
        XCTAssertEqual(snapshot.lightsByView[bID]?.map(\.light.identifier.rawValue), [5])
        XCTAssertEqual(snapshot.lightsByView[bID]?.first?.localPosition, [-1, 0, 0])
        XCTAssertEqual(snapshot.atmospheres[bID], atmosphere)
        XCTAssertNil(snapshot.atmospheres[aID])
        XCTAssertEqual(snapshot.logicalElementByteCount, expected)
        let short = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 2, maximumInstances: 0,
                                                            maximumLogicalBytes: expected - 1))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 10, interpolationAlpha: 1, views: [a, b],
            instances: [], budget: short, localLights: set, atmospheres: [bID: atmosphere], maximumLightsPerView: 3))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 10, interpolationAlpha: 1, views: [a, b],
            instances: [], budget: exact, localLights: set, maximumLightsPerView: 2))
        let narrow = view(2, origin: world(105), mask: 2, maximumOffset: 0.5)
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 10, interpolationAlpha: 1, views: [a, narrow],
            instances: [], budget: exact, localLights: set, maximumLightsPerView: 3))
    }

    func testSnapshotRejectsUnknownAtmosphereAndInvalidLightLimits() throws {
        let a = view(1, origin: world())
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 0,
                                                              maximumLogicalBytes: 4096))
        let unknown = try XCTUnwrap(SceneRenderIdentifier(rawValue: 99))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0, views: [a], instances: [],
            budget: budget, localLights: nil, atmospheres: [unknown: .neutral]))
        for invalid in [-1, SceneLocalLightSet.maximumLightsPerView + 1] {
            XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0, views: [a], instances: [],
                budget: budget, localLights: nil, maximumLightsPerView: invalid))
        }
        let unselected = try XCTUnwrap(SceneLocalLightSet([light(1, mask: 2)]))
        let masked = view(1, origin: world(), mask: 1)
        let empty = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0, views: [masked],
            instances: [], budget: budget, localLights: unselected, maximumLightsPerView: 0))
        let legacy = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0, views: [masked],
                                                        instances: [], budget: budget))
        XCTAssertEqual(empty.lightsByView, [:])
        XCTAssertEqual(empty.atmospheres, [:])
        XCTAssertEqual(empty.logicalElementByteCount, MemoryLayout<SceneRenderView>.stride)
        XCTAssertEqual(empty, legacy)
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0, views: [a], instances: [],
            budget: budget, localLights: unselected, maximumLightsPerView: 0))
    }

}
