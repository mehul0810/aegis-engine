import AegisAssets
import AegisCore
import simd
import XCTest

final class SkeletalMappedRetargetTests: XCTestCase {
    private func rig(source: Bool, length: Float = 2, wrongHierarchy: Bool = false,
                     scaled: Bool = false) throws -> Skeleton {
        if source {
            return try XCTUnwrap(Skeleton(id: 10, joints: [
                .init(id: 11, parentIndex: nil, restLocal: XCTUnwrap(.init())),
                .init(id: 12, parentIndex: 0, restLocal: XCTUnwrap(.init(translation: [1, 0, 0]))),
                .init(id: 13, parentIndex: 0, restLocal: XCTUnwrap(.init(translation: [0, 1, 0])))
            ], maximumJoints: 3))
        }
        // Relabel and reorder siblings; bind axes differ from the source.
        let restRotation = simd_quatf(angle: .pi / 2, axis: [0, 0, 1]).vector
        return try XCTUnwrap(Skeleton(id: 20, joints: [
            .init(id: 21, parentIndex: nil, restLocal: XCTUnwrap(.init(translation: [3, 0, 0]))),
            .init(id: 23, parentIndex: 0, restLocal: XCTUnwrap(.init(translation: [0, length, 0],
                rotationXYZW: restRotation))),
            .init(id: 22, parentIndex: wrongHierarchy ? 1 : 0, restLocal: XCTUnwrap(.init(translation: [length, 0, 0],
                rotationXYZW: restRotation, scale: scaled ? [2, 1, 1] : [1, 1, 1])))
        ], maximumJoints: 3))
    }

    private let mapping: [SkeletalClip.RetargetJoint] = [
        .init(sourceID: 13, targetID: 23), .init(sourceID: 11, targetID: 21), .init(sourceID: 12, targetID: 22)
    ]

    private func clip(childTranslation: Bool = false, childScale: Bool = false) throws -> SkeletalClip {
        let skeleton = try rig(source: true)
        let root = try XCTUnwrap(Skeleton.Transform(translation: [0, 0, 0.5]))
        let child = try XCTUnwrap(Skeleton.Transform(translation: childTranslation ? [1.25, 0, 0] : [1, 0, 0],
            rotationXYZW: simd_quatf(angle: .pi / 2, axis: [1, 0, 0]).vector,
            scale: childScale ? [1, 2, 1] : [1, 1, 1]))
        return try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
            .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: skeleton.restPose.locals[0]),
                                            .init(timeSeconds: 0.75, transform: root)]),
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: skeleton.restPose.locals[1]),
                                            .init(timeSeconds: 1, transform: child)])
        ], maximumKeyframes: 4))
    }

    func testRelabelledReorderedRigPreservesRootAndCommonFrameDisplacement() throws {
        let source = try clip()
        for length in [Float(1.5), 2.5] {
            let target = try rig(source: false, length: length)
            let baked = try XCTUnwrap(source.retargeted(to: target, mapping: mapping, additionalSampleTimes: [0.5],
                maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
            XCTAssertEqual(baked.keyframeCount, 12) // 0, .5, .75, 1 on all three joints
            let end = try XCTUnwrap(baked.sample(at: 1))
            XCTAssertEqual(end.locals[0].translation, [3, 0, 0.5])
            XCTAssertEqual(end.locals[1].translation, [0, length, 0])
            XCTAssertEqual(end.locals[2].translation, [length, 0, 0])
            let matrix = try XCTUnwrap(target.globalMatrices(for: end))[2]
            let direction = matrix * SIMD4<Float>(1, 0, 0, 0)
            // Destination rest redirects x to y; source x rotation in shared
            // skeleton coordinates then redirects y to z, not local y.
            XCTAssertLessThan(simd_distance(SIMD3(direction.x, direction.y, direction.z), [0, 0, 1]), 1e-5)
            XCTAssertNotNil(baked.sample(at: 0.37))
        }
    }

    func testIncompatibleMapAndBudgetRefuseBeforeReturningClip() throws {
        let source = try clip(), target = try rig(source: false)
        XCTAssertNil(source.retargeted(to: target, mapping: Array(mapping.dropLast()),
            maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
        XCTAssertNil(source.retargeted(to: target, mapping: [mapping[0], mapping[0], mapping[2]],
            maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
        XCTAssertNil(source.retargeted(to: target, mapping: mapping,
            maximumJoints: 2, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
        XCTAssertNil(source.retargeted(to: target, mapping: mapping,
            maximumJoints: 3, maximumSourceKeyframes: 3, maximumOutputKeyframes: 12))
        XCTAssertNil(source.retargeted(to: target, mapping: mapping, additionalSampleTimes: [0.5],
            maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 11))
        XCTAssertNil(source.retargeted(to: target, mapping: mapping, additionalSampleTimes: [.nan],
            maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
        XCTAssertNil(try source.retargeted(to: rig(source: false, wrongHierarchy: true), mapping: mapping,
            maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
        XCTAssertNil(try source.retargeted(to: rig(source: false, scaled: true), mapping: mapping,
            maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
        for bad in [try clip(childTranslation: true), try clip(childScale: true)] {
            XCTAssertNil(bad.retargeted(to: target, mapping: mapping,
                maximumJoints: 3, maximumSourceKeyframes: 4, maximumOutputKeyframes: 12))
        }
    }

    func testCookChecksIndependentContactBeforeReturningPack() throws {
        let source = try clip(), target = try rig(source: false)
        let mesh = try SkinnedMeshPack.bundledLab().binding.mesh
        let weight = try XCTUnwrap(SkinBinding.Influences(jointIndices: [0, 0, 0, 0], weights: [1, 0, 0, 0]))
        let binding = try XCTUnwrap(SkinBinding(skeleton: target, mesh: mesh,
            influences: Array(repeating: weight, count: mesh.vertices.count)))
        let body = try XCTUnwrap(SkeletalBody(version: 1, skeletonID: target.id, skeleton: target,
            source: .authored, kilograms: 1, segments: [.init(jointID: 21, kilograms: 1, localCenter: .zero)],
            landmarks: [.init(id: 100, jointID: 22, localPoint: .zero, localAxis: [0, 1, 0])]))
        let accepted = SkinnedMeshPack.RetargetContactCheck(timeSeconds: 1, landmarkID: 100,
            targetMetres: [5, 0, 0.5], maximumDistanceMetres: 1e-5)
        let packed = try SkinnedMeshPack.encodeRetargeted(source: source, binding: binding, mapping: mapping,
            body: body, contactChecks: [accepted])
        let restored = try SkinnedMeshPack.decode(packed)
        XCTAssertEqual(restored.binding.skeleton.joints.map(\.id), target.joints.map(\.id))
        XCTAssertEqual(restored.binding.skeleton.joints.map { $0.restLocal.translation },
                       target.joints.map { $0.restLocal.translation })
        XCTAssertNotNil(restored.body)
        let missed = SkinnedMeshPack.RetargetContactCheck(timeSeconds: 1, landmarkID: 100,
            targetMetres: [5, 0.25, 0.5], maximumDistanceMetres: 0.01)
        XCTAssertThrowsError(try SkinnedMeshPack.encodeRetargeted(source: source, binding: binding,
            mapping: mapping, body: body, contactChecks: [missed])) {
            XCTAssertEqual($0 as? SkinnedMeshPack.RetargetRejection, .missedContact(index: 0))
        }
        let directed = SkinnedMeshPack.RetargetContactCheck(timeSeconds: 1, landmarkID: 100,
            targetMetres: [5, 0, 0.5], maximumDistanceMetres: 1e-5,
            targetAxis: [-1, 0, 0], maximumAxisAngleRadians: 1e-5)
        XCTAssertNoThrow(try SkinnedMeshPack.encodeRetargeted(source: source, binding: binding,
            mapping: mapping, body: body, contactChecks: [directed]))
        let reversed = SkinnedMeshPack.RetargetContactCheck(timeSeconds: 1, landmarkID: 100,
            targetMetres: [5, 0, 0.5], maximumDistanceMetres: 1e-5,
            targetAxis: [1, 0, 0], maximumAxisAngleRadians: 0.01)
        XCTAssertThrowsError(try SkinnedMeshPack.encodeRetargeted(source: source, binding: binding,
            mapping: mapping, body: body, contactChecks: [reversed])) {
            XCTAssertEqual($0 as? SkinnedMeshPack.RetargetRejection, .missedContact(index: 0))
        }
        for invalid in [
            SkinnedMeshPack.RetargetContactCheck(timeSeconds: 1, landmarkID: 100,
                targetMetres: [5, 0, 0.5], maximumDistanceMetres: 1e-5, targetAxis: [1, 0, 0]),
            SkinnedMeshPack.RetargetContactCheck(timeSeconds: 1, landmarkID: 100,
                targetMetres: [5, 0, 0.5], maximumDistanceMetres: 1e-5,
                targetAxis: [2, 0, 0], maximumAxisAngleRadians: 0.1),
            SkinnedMeshPack.RetargetContactCheck(timeSeconds: 1, landmarkID: 100,
                targetMetres: [5, 0, 0.5], maximumDistanceMetres: 1e-5,
                targetAxis: [1, 0, 0], maximumAxisAngleRadians: .nan)
        ] {
            XCTAssertThrowsError(try SkinnedMeshPack.encodeRetargeted(source: source, binding: binding,
                mapping: mapping, body: body, contactChecks: [invalid])) {
                XCTAssertEqual($0 as? SkinnedMeshPack.RetargetRejection, .invalidContact(index: 0))
            }
        }
        XCTAssertThrowsError(try SkinnedMeshPack.encodeRetargeted(source: source, binding: binding,
            mapping: mapping, contactChecks: [accepted])) {
            XCTAssertEqual($0 as? SkinnedMeshPack.RetargetRejection, .invalidContact(index: 0))
        }
    }
}
