import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class DiffuseIrradianceVolumeTests: XCTestCase {
    private typealias Volume = DiffuseIrradianceVolume
    private typealias Probe = StreetDiffuseEnvironmentProbe

    private func point(_ meters: SIMD3<Double>) throws -> WorldPosition {
        try XCTUnwrap(WorldPosition(meters: meters))
    }

    private func constant(_ rgb: SIMD3<Float>) throws -> Probe {
        try XCTUnwrap(Probe(width: 8, height: 4, linearRGB: .init(repeating: rgb, count: 32)))
    }

    func testRejectsInvalidGridAndBudgetBeforeAcceptingExactCapacity() throws {
        XCTAssertEqual(Volume.requiredCoefficientBytes(dimensions: [16, 16, 16]), 589_824)
        for bad: SIMD3<Int> in [[Int.max, 2, 2], [2, Int.min, 2], [2, 2, 17], [1, 2, 2]] {
            XCTAssertNil(Volume.requiredCoefficientBytes(dimensions: bad))
        }
        let probes = [Probe](repeating: try constant([1, 1, 1]), count: 12)
        let minimum = try point([1, 2, 3])
        let maximum = try point([3, 4, 5])
        let bytes = 12 * Probe.logicalUniformBytes
        func build(_ low: WorldPosition, _ high: WorldPosition, _ count: Int, _ budget: Int) -> Volume? {
            Volume(minimum: low, maximum: high, dimensions: [3, 2, 2],
                   probes: Array(probes.prefix(count)), coefficientBudgetBytes: budget)
        }
        XCTAssertNil(build(minimum, maximum, 11, bytes))
        XCTAssertNil(build(minimum, maximum, 12, bytes - 1))
        XCTAssertNil(build(maximum, minimum, 12, bytes))
        XCTAssertNil(build(minimum, try point([3, 2, 5]), 12, bytes))
        XCTAssertNil(build(minimum, try point([Double(1).nextUp, 4, 5]), 12, bytes))
        let limit = Double.greatestFiniteMagnitude
        XCTAssertNil(build(try point([-limit, 0, 0]), try point([limit, 1, 1]), 12, bytes))
        let volume = try XCTUnwrap(build(minimum, maximum, 12, bytes))
        XCTAssertEqual(volume.logicalCoefficientBytes, bytes)
        XCTAssertEqual(volume.sample(at: maximum), probes.last)
    }

    func testNodeIdentityAndContinuityAcrossDistantCellBoundary() throws {
        let base = try point([1e12, 12, -1e12])
        let end = try XCTUnwrap(base.offset(by: [8, 6, 2]))
        let probes = try (0..<18).map { try constant([Float($0), 1, 0]) }
        let volume = try XCTUnwrap(Volume(minimum: base, maximum: end, dimensions: [3, 3, 2],
                                          probes: probes, coefficientBudgetBytes: 18 * Probe.logicalUniformBytes))
        for i in probes.indices {
            let delta = SIMD3<Double>(4 * Double(i % 3), 3 * Double((i / 3) % 3), 2 * Double(i / 9))
            XCTAssertEqual(volume.sample(at: try XCTUnwrap(base.offset(by: delta))), probes[i])
        }
        for x in [3.75, 4, 4.25] {
            let position = try XCTUnwrap(base.offset(by: [x, 4.5, 1]))
            let sample = try XCTUnwrap(volume.sample(at: position)?.diffuseRadiance(normal: [0, 1, 0]))
            XCTAssertEqual(sample.x, Float(x / 4) + 9, accuracy: 1e-5)
        }
        for outside: SIMD3<Double> in [[-1, 0, 0], [1, 6.1, 1], [1, 1, 2.01]] {
            XCTAssertNil(volume.sample(at: try XCTUnwrap(base.offset(by: outside))))
        }
    }

    func testTrilinearCoefficientsMatchIndependentSourceImageMix() throws {
        let width = 16, height = 8
        var reference = [SIMD3<Float>](repeating: .zero, count: width * height)
        var probes: [Probe] = []
        // Cartesian product of (3/4, 1/4), (1/4, 3/4), (1/2, 1/2) at the receiver.
        let weights: [Float] = [3, 1, 9, 3, 3, 1, 9, 3]
        for i in weights.indices {
            var pixels = [SIMD3<Float>](repeating: .zero, count: reference.count)
            pixels[(13 * i + 9) % pixels.count] = [32, Float(i + 1), 3]
            for p in pixels.indices { reference[p] += pixels[p] * (weights[i] / 32) }
            probes.append(try XCTUnwrap(Probe(width: width, height: height, linearRGB: pixels)))
        }
        let oracle = try XCTUnwrap(Probe(width: width, height: height, linearRGB: reference))
        let volume = try XCTUnwrap(Volume(minimum: point([0, 0, 0]), maximum: point([8, 4, 6]),
                                          dimensions: [2, 2, 2], probes: probes, coefficientBudgetBytes: 1152))
        let sample = try XCTUnwrap(volume.sample(at: point([2, 3, 3])))
        for normal: SIMD3<Float> in [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0],
                                     [0, 0, 1], [0, 0, -1], [1, -2, 3], [4, 2, -1]] {
            let expected = try XCTUnwrap(oracle.diffuseRadiance(normal: normal))
            let actual = try XCTUnwrap(sample.diffuseRadiance(normal: normal))
            for lane in 0..<3 { XCTAssertEqual(actual[lane], expected[lane], accuracy: 1e-5) }
        }
    }

    func testVolumeSampleCreatesGenericViewCopyAndRejectsOutsidePoint() throws {
        let minimum = try point([0, 0, 0])
        let maximum = try point([2, 2, 2])
        let probes = try (0..<8).map { try constant([Float($0 + 1), 0.5, 0.25]) }
        let volume = try XCTUnwrap(Volume(minimum: minimum, maximum: maximum, dimensions: [2, 2, 2],
            probes: probes, coefficientBudgetBytes: 8 * Probe.logicalUniformBytes))
        let origin = try point([1, 1, 1])
        let camera = try XCTUnwrap(SceneCameraPose(position: origin, orientation: .identity))
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
            aspectRatio: 16.0 / 9.0, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        let sourceProbe = try constant([0.1, 0.2, 0.3])
        let oldProbe = try XCTUnwrap(sourceProbe.sceneDiffuseIrradiance)
        let view = try XCTUnwrap(SceneRenderView(identifier: .init(rawValue: 1)!,
            previousCameraPose: camera, currentCameraPose: camera, projection: projection,
            worldOrigin: origin, maximumAxisOffsetMeters: 100, diffuseIrradianceProbe: oldProbe))

        let sampled = try XCTUnwrap(view.withDiffuseIrradianceProbe(from: volume, at: origin))
        XCTAssertEqual(sampled.diffuseIrradianceProbe,
                       volume.sample(at: origin)?.sceneDiffuseIrradiance)
        XCTAssertNotEqual(sampled.diffuseIrradianceProbe, view.diffuseIrradianceProbe)
        XCTAssertEqual(view.diffuseIrradianceProbe, oldProbe, "The source view remains unchanged")
        XCTAssertEqual(sampled.identifier, view.identifier)
        XCTAssertEqual(sampled.currentCameraPose, view.currentCameraPose)
        XCTAssertEqual(sampled.projection, view.projection)
        XCTAssertNil(view.withDiffuseIrradianceProbe(from: volume, at: try point([2.01, 1, 1])))
        XCTAssertEqual(view.diffuseIrradianceProbe, oldProbe, "An outside sample cannot replace the current view")

        let noProbeView = try XCTUnwrap(SceneRenderView(identifier: view.identifier,
            previousCameraPose: camera, currentCameraPose: camera, projection: projection,
            worldOrigin: origin, maximumAxisOffsetMeters: 100))
        let selectedNoProbeView = try XCTUnwrap(noProbeView.withDiffuseIrradianceProbe(from: volume, at: origin))
        let baseBudget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 0,
                                                                  maximumLogicalBytes: 1_048_576))
        let baseSnapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [noProbeView], instances: [], budget: baseBudget))
        let selectedSnapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 2, interpolationAlpha: 1,
            views: [selectedNoProbeView], instances: [], budget: baseBudget))
        XCTAssertEqual(selectedSnapshot.logicalElementByteCount - baseSnapshot.logicalElementByteCount,
                       SceneDiffuseIrradianceProbe.logicalCoefficientBytes)
        let tightBudget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 0,
            maximumLogicalBytes: baseSnapshot.logicalElementByteCount + SceneDiffuseIrradianceProbe.logicalCoefficientBytes - 1))
        XCTAssertNil(RenderSceneSnapshot(frameIdentifier: 3, interpolationAlpha: 1,
            views: [selectedNoProbeView], instances: [], budget: tightBudget))
    }

    func testGenericViewBlendsLocalVolumesAndRejectsMissingInteriorSamples() throws {
        let receiver = try point([1, 1, 1])
        let minimum = try point([0, 0, 0])
        let maximum = try point([2, 2, 2])
        func volume(_ color: SIMD3<Float>, low: WorldPosition,
                    high: WorldPosition) throws -> Volume {
            try XCTUnwrap(Volume(minimum: low, maximum: high, dimensions: [2, 2, 2],
                probes: [Probe](repeating: try constant(color), count: 8),
                coefficientBudgetBytes: 8 * Probe.logicalUniformBytes))
        }
        let firstVolume = try volume([1, 0.5, 0.25], low: minimum, high: maximum)
        let secondVolume = try volume([3, 1.5, 0.75], low: minimum, high: maximum)
        let outsideVolume = try volume([8, 8, 8], low: try point([10, 10, 10]), high: try point([12, 12, 12]))
        let camera = try XCTUnwrap(SceneCameraPose(position: receiver, orientation: .identity))
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        let initial = try XCTUnwrap(constant([0.1, 0.2, 0.3]).sceneDiffuseIrradiance)
        let view = try XCTUnwrap(SceneRenderView(identifier: .init(rawValue: 2)!,
            previousCameraPose: camera, currentCameraPose: camera, projection: projection,
            worldOrigin: receiver, maximumAxisOffsetMeters: 64, diffuseIrradianceProbe: initial))

        let first = try XCTUnwrap(firstVolume.sample(at: receiver)?.sceneDiffuseIrradiance)
        let second = try XCTUnwrap(secondVolume.sample(at: receiver)?.sceneDiffuseIrradiance)
        let expected = try XCTUnwrap(first.interpolated(to: second, weight: 0.25))
        let blended = try XCTUnwrap(view.withBlendedDiffuseIrradianceProbe(from: firstVolume,
            to: secondVolume, at: receiver, weight: 0.25))
        XCTAssertEqual(blended.diffuseIrradianceProbe, expected)
        XCTAssertEqual(view.diffuseIrradianceProbe, initial)
        XCTAssertEqual(view.worldOrigin, receiver)
        XCTAssertEqual(view.maximumAxisOffsetMeters, blended.maximumAxisOffsetMeters)

        XCTAssertEqual(view.withBlendedDiffuseIrradianceProbe(from: firstVolume, to: outsideVolume,
            at: receiver, weight: 0)?.diffuseIrradianceProbe, first)
        XCTAssertEqual(view.withBlendedDiffuseIrradianceProbe(from: outsideVolume, to: secondVolume,
            at: receiver, weight: 1)?.diffuseIrradianceProbe, second)
        XCTAssertNil(view.withBlendedDiffuseIrradianceProbe(from: firstVolume, to: outsideVolume,
            at: receiver, weight: 0.5))
        for weight: Float in [-0.01, 1.01, .nan, .infinity] {
            XCTAssertNil(view.withBlendedDiffuseIrradianceProbe(from: firstVolume, to: secondVolume,
                at: receiver, weight: weight))
        }
        XCTAssertEqual(view.diffuseIrradianceProbe, initial)
    }

    func testStreetSelectsLocalLightingRetainsLastGoodAndRecovers() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let indoor = try constant(.zero)
        let outdoor = try constant([2, 1, 0.5])
        let doorway = try constant([1, 0.5, 0.25])
        let minimum = try point([-1, 0, 6])
        let maximum = try point([3, 4, 8])
        let volume = try XCTUnwrap(Volume(minimum: minimum, maximum: maximum, dimensions: [2, 2, 2],
                                          probes: [indoor, outdoor, indoor, outdoor, indoor, outdoor, indoor, outdoor],
                                          coefficientBudgetBytes: 1152))
        let scene = StreetSimulation(layout: .testStreet).snapshot
        let road = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7))
        func make(_ probe: Probe?) throws -> StreetRenderer {
            try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: .testStreet,
                               instancedMaterials: StreetInstancedMaterials(road: road), diffuseProbe: probe)
        }
        func read(_ renderer: StreetRenderer) throws -> Data {
            try readStreetPixels(renderer, device: device, scene: scene, elapsed: 0)
        }
        let renderer = try make(indoor)
        let first = try read(renderer)
        let receiver = try point([1, 2, 7])
        XCTAssertTrue(renderer.updateDiffuseProbe(from: volume, at: receiver))
        let middle = try read(renderer)
        XCTAssertNotEqual(first, middle)
        XCTAssertEqual(middle, try read(make(doorway)))
        XCTAssertFalse(renderer.updateDiffuseProbe(from: volume, at: try point([4, 2, 7])))
        XCTAssertEqual(try read(renderer), middle)
        XCTAssertTrue(renderer.updateDiffuseProbe(from: volume, at: maximum))
        let last = try read(renderer)
        XCTAssertNotEqual(last, middle)
        XCTAssertEqual(last, try read(make(outdoor)))
        XCTAssertTrue(renderer.updateDiffuseProbe(from: volume, at: minimum))
        XCTAssertEqual(try read(renderer), first)
        let disabled = try make(nil)
        let fallback = try read(disabled)
        XCTAssertFalse(disabled.updateDiffuseProbe(from: volume, at: receiver))
        XCTAssertEqual(try read(disabled), fallback)
    }
}
