import AegisCore
import simd
import XCTest

final class PoseCorrectivesTests: XCTestCase {
    private func rotation(_ radians: Float) throws -> Skeleton.Transform {
        try XCTUnwrap(Skeleton.Transform(rotationXYZW: [0, 0, sin(radians / 2), cos(radians / 2)]))
    }

    private func fixture(id: UInt64 = 17) throws -> SkinBinding {
        let rest = try XCTUnwrap(Skeleton.Transform())
        let rig = try XCTUnwrap(Skeleton(id: id, joints: [
            .init(id: 2, parentIndex: nil, restLocal: rest),
            .init(id: 9, parentIndex: 0, restLocal: rest),
        ], maximumJoints: 2))
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [0,0,0], normal: [0,0,1], tangent: [1,0,0,1]),
            .init(position: [1,0,0], normal: [0,0,1], tangent: [1,0,0,1]),
            .init(position: [0,1,0], normal: [0,0,1], tangent: [1,0,0,1]),
        ], indices: [0,1,2], linearColor: [1,1,1]))
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: [1,0,0,0], weights: [1,0,0,0]))
        return try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
                                         influences: Array(repeating: row, count: 3)))
    }

    private func face(smile: Float = 0, brow: Float = 0) throws -> FacialPerformance.Sample {
        let take = try XCTUnwrap(FacialPerformance(expressions: [.init(tick: 0, smile: smile, brow: brow)],
                                                   visemes: [], maximumKeys: 1))
        return try XCTUnwrap(take.sample(at: 0))
    }

    func testBodyAndFaceCombinationFadeAndReturnToNeutral() throws {
        let skin = try fixture()
        let peak = try rotation(1.5)
        let shape = PoseCorrectives.Target(id: 20, drivers: [
            .rotation(jointID: 9, peakLocalXYZW: peak.rotationXYZW, radiusRadians: 1),
        ], deltas: [.init(vertexIndex: 1, position: [0, 0, 0.1], normal: [0, 0.1, 0])],
           wrinkleStrength: 0.3)
        let smile = PoseCorrectives.Target(id: 9, drivers: [
            .rotation(jointID: 9, peakLocalXYZW: peak.rotationXYZW, radiusRadians: 1),
            .expression(channel: .smile, peak: 1, radius: 1)
        ], deltas: [.init(vertexIndex: 1, position: [0, 0, 0.2])], wrinkleStrength: 0.8)
        let brow = PoseCorrectives.Target(id: 3, drivers: [
            .expression(channel: .brow, peak: -1, radius: 0.5)
        ], geometryStrength: 0, wrinkleStrength: 0.7)
        let model = try XCTUnwrap(PoseCorrectives(skin: skin, targets: [shape, smile, brow],
                                                 maximumTargets: 3, maximumDeltaEntries: 2,
                                                 maximumPositionDeltaMetres: 0.4))
        let rig = skin.skeleton
        let bend = try XCTUnwrap(rig.pose(localTransforms: [rig.joints[0].restLocal, peak]))
        let neutral = try XCTUnwrap(model.sample(for: rig.restPose))
        XCTAssertEqual(neutral.binding.mesh, skin.mesh)
        XCTAssertEqual(neutral.weights.map(\.id), [3,9,20])
        XCTAssertTrue(neutral.weights.allSatisfy { $0.geometry == 0 && $0.wrinkle == 0 })
        let bent = try XCTUnwrap(model.sample(for: bend, facial: face(smile: 1, brow: -1)))
        XCTAssertEqual(bent.weights.map(\.geometry), [0,1,1])
        XCTAssertEqual(bent.weights.map(\.wrinkle), [0.7,0.8,0.3])
        XCTAssertEqual(bent.binding.mesh.vertices[1].position.z, 0.3, accuracy: 1e-6)
        XCTAssertEqual(bent.binding.mesh.vertices[0], skin.mesh.vertices[0])
        XCTAssertEqual(bent.binding.influences, skin.influences)
        XCTAssertEqual(bent.binding.mesh.indices, skin.mesh.indices)
        XCTAssertEqual(bent.binding.mesh.materials, skin.mesh.materials)
        XCTAssertEqual(bent.binding.mesh.submeshes, skin.mesh.submeshes)
        let normal = bent.binding.mesh.vertices[1].normal
        let tangent = try XCTUnwrap(bent.binding.mesh.vertices[1].tangent)
        XCTAssertEqual(simd_length(normal), 1, accuracy: 1e-6)
        XCTAssertEqual(simd_dot(normal, [tangent.x,tangent.y,tangent.z]), 0, accuracy: 1e-6)
        let palette = try XCTUnwrap(bent.binding.palette(for: bend))
        let source = bent.binding.mesh.vertices[1].position
        let world = palette[1] * SIMD4(source, 1)
        XCTAssertEqual(world.z, 0.3, accuracy: 1e-6)

        for amount: Float in [0.75,0.5,0.25,0] {
            let faded = try XCTUnwrap(model.sample(for: bend, facial: face(smile: 1, brow: -1),
                                                   detailWeight: amount))
            XCTAssertEqual(faded.weights[1].geometry, amount)
            XCTAssertEqual(faded.weights[1].wrinkle, amount * 0.8, accuracy: 1e-6)
            XCTAssertEqual(faded.binding.mesh.vertices[1].position.z, 0.3 * amount, accuracy: 1e-6)
            if amount == 0 { XCTAssertEqual(faded.binding.mesh, skin.mesh) }
        }
        let cut = try XCTUnwrap(model.sample(for: rig.restPose))
        XCTAssertEqual(cut.binding.mesh, skin.mesh)
        XCTAssertEqual(cut.weights, neutral.weights)
        let missingFace = try XCTUnwrap(model.weights(for: bend))
        XCTAssertEqual(missingFace.map(\.geometry), [0,0,1])
        XCTAssertEqual(missingFace.map(\.wrinkle), [0,0,0.3])
        let opposedFace = try XCTUnwrap(model.weights(for: bend, facial: face(brow: 1)))
        XCTAssertEqual(opposedFace[0].wrinkle, 0)
    }

    func testQuaternionSignAndShortestArcWindow() throws {
        let skin = try fixture()
        let peak = try rotation(1.5)
        let model = try XCTUnwrap(PoseCorrectives(skin: skin, targets: [
            .init(id: 1, drivers: [.rotation(jointID: 9, peakLocalXYZW: peak.rotationXYZW, radiusRadians: 1)],
                  geometryStrength: 0, wrinkleStrength: 1)
        ], maximumTargets: 1, maximumDeltaEntries: 0, maximumPositionDeltaMetres: 0.1))
        let rig = skin.skeleton
        func weight(_ radians: Float, sign: Float = 1) throws -> Float {
            let q = try rotation(radians)
            let adjusted = try XCTUnwrap(Skeleton.Transform(rotationXYZW: q.rotationXYZW * sign))
            let pose = try XCTUnwrap(rig.pose(localTransforms: [rig.joints[0].restLocal, adjusted]))
            return try XCTUnwrap(model.weights(for: pose)?.first).wrinkle
        }
        XCTAssertEqual(try weight(1.5), 1, accuracy: 1e-6)
        XCTAssertEqual(try weight(1.5, sign: -1), 1, accuracy: 1e-6)
        XCTAssertEqual(try weight(1), 0.5, accuracy: 1e-6)
        XCTAssertEqual(try weight(2), 0.5, accuracy: 1e-6)
        XCTAssertEqual(try weight(0.1), 0)
        XCTAssertEqual(try weight(-1.5), 0)
        XCTAssertNil(model.sample(for: try fixture(id: 18).skeleton.restPose))
        XCTAssertNil(model.weights(for: rig.restPose, detailWeight: .nan))
    }

    func testRejectsInvalidOrOverBudgetAuthoringBeforeSample() throws {
        let skin = try fixture()
        let peak = try rotation(1.5)
        let driver = PoseCorrectives.Driver.rotation(jointID: 9, peakLocalXYZW: peak.rotationXYZW, radiusRadians: 1)
        let delta = PoseCorrectives.Delta(vertexIndex: 1, position: [0,0,0.1])
        func model(_ targets: [PoseCorrectives.Target], entries: Int = 2) -> PoseCorrectives? {
            PoseCorrectives(skin: skin, targets: targets, maximumTargets: 2, maximumDeltaEntries: entries,
                            maximumPositionDeltaMetres: 0.15)
        }
        let valid = PoseCorrectives.Target(id: 1, drivers: [driver], deltas: [delta])
        XCTAssertNotNil(model([valid]))
        XCTAssertNil(model([valid, valid]))
        XCTAssertNil(model([valid], entries: 0))
        XCTAssertNil(model([valid, .init(id: 2, drivers: [driver], deltas: [delta])]))
        XCTAssertNil(model([.init(id: 1, drivers: [driver, driver], deltas: [delta])]))
        XCTAssertNil(model([.init(id: 1, drivers: [driver], deltas: [delta, delta])]))
        for bad: PoseCorrectives.Driver in [
            .rotation(jointID: 99, peakLocalXYZW: peak.rotationXYZW, radiusRadians: 1),
            .rotation(jointID: 9, peakLocalXYZW: [.nan,0,0,1], radiusRadians: 1),
            .rotation(jointID: 9, peakLocalXYZW: peak.rotationXYZW, radiusRadians: 2),
            .expression(channel: .brow, peak: 0, radius: 1),
            .expression(channel: .smile, peak: -1, radius: 1),
            .expression(channel: .smile, peak: 1, radius: .infinity),
        ] {
            XCTAssertNil(model([.init(id: 1, drivers: [bad], deltas: [delta])]))
        }
        for bad: PoseCorrectives.Delta in [
            .init(vertexIndex: -1, position: .zero),
            .init(vertexIndex: 3, position: .zero),
            .init(vertexIndex: 1, position: [.infinity,0,0]),
            .init(vertexIndex: 1, position: [0.2,0,0]),
            .init(vertexIndex: 1, position: .zero, normal: [0,0,-1]),
        ] {
            XCTAssertNil(model([.init(id: 1, drivers: [driver], deltas: [bad])]))
        }
        XCTAssertNil(model([.init(id: 1, drivers: [driver], deltas: [delta], geometryStrength: .nan)]))
    }

    func testInvalidCorrectedTopologyDoesNotChangeSourceBinding() throws {
        let skin = try fixture()
        let peak = try rotation(1.5)
        // Collapse a tiny triangle with an otherwise finite, admitted delta.
        let v = skin.mesh.vertices.map {
            SceneMesh.Vertex(position: $0.position * 0.1, normal: $0.normal, uv: $0.uv, tangent: $0.tangent)
        }
        let tiny = try XCTUnwrap(SceneMesh(vertices: v, indices: skin.mesh.indices,
                                            materials: skin.mesh.materials, submeshes: skin.mesh.submeshes))
        let binding = try XCTUnwrap(SkinBinding(skeleton: skin.skeleton, mesh: tiny, influences: skin.influences))
        let model = try XCTUnwrap(PoseCorrectives(skin: binding, targets: [
            .init(id: 1, drivers: [.rotation(jointID: 9, peakLocalXYZW: peak.rotationXYZW, radiusRadians: 1)],
                  deltas: [.init(vertexIndex: 1, position: [-0.1,0,0])])
        ], maximumTargets: 1, maximumDeltaEntries: 1, maximumPositionDeltaMetres: 0.15))
        let pose = try XCTUnwrap(skin.skeleton.pose(localTransforms: [skin.skeleton.joints[0].restLocal, peak]))
        XCTAssertNil(model.sample(for: pose))
        XCTAssertEqual(model.skin.mesh, tiny)
        XCTAssertEqual(model.sample(for: pose, detailWeight: 0)?.binding.mesh, tiny)
    }
}
