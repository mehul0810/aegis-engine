import AegisAssets
import AegisCore
import Foundation
import XCTest

final class WardrobeAssemblyTests: XCTestCase {
    private let limits = WardrobeAssembly.Limits(maximumTotalPackBytes: 256_000, maximumVertexSamples: 4096)!

    private func parts(proportion: Int, garmentOffset: Float = 0.125,
                       movingGarment: Bool = false, invalidClip: Bool = false) throws -> [WardrobeAssembly.Part] {
        let rig = try XCTUnwrap(Skeleton(id: UInt64(proportion), joints: [
            .init(id: 1, parentIndex: nil, restLocal: XCTUnwrap(Skeleton.Transform())),
            .init(id: 2, parentIndex: 0, restLocal: XCTUnwrap(Skeleton.Transform()))
        ], maximumJoints: 2))
        let moved = try XCTUnwrap(Skeleton.Transform(translation: [0, 0, -0.25]))
        let clip = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: rig.restPose.locals[1]),
                                            .init(timeSeconds: 1, transform: moved)])
        ], maximumKeyframes: 2))
        let longerClip = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 2, tracks: [
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: rig.restPose.locals[1]),
                                            .init(timeSeconds: 1, transform: moved)])
        ], maximumKeyframes: 2))
        let width = Float(proportion) * 0.125 + 0.5
        func part(id: UInt64, role: WardrobeAssembly.Role, z: Float, child: Bool = false, badClip: Bool = false) throws -> WardrobeAssembly.Part {
            let mesh = try XCTUnwrap(SceneMesh(vertices: [
                .init(position: [0, 0, z], normal: [0, 0, 1]),
                .init(position: [width, 0, z], normal: [0, 0, 1]),
                .init(position: [0, 1, z], normal: [0, 0, 1])
            ], indices: [0, 1, 2], linearColor: [0.5, 0.5, 0.5]))
            let weights = try XCTUnwrap(SkinBinding.Influences(jointIndices: [child ? 1 : 0, 0, 0, 0],
                                                             weights: [1, 0, 0, 0]))
            let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
                influences: Array(repeating: weights, count: 3)))
            let bytes = try SkinnedMeshPack.encode(binding: binding, clip: badClip ? longerClip : clip)
            return .init(id: id, presetID: UInt64(proportion) * 10 + id, role: role, bytes: bytes)
        }
        return try [
            part(id: 4, role: .garment(slot: 2), z: 0.25),
            part(id: 3, role: .garment(slot: 1), z: garmentOffset, child: movingGarment, badClip: invalidClip),
            part(id: 2, role: .face, z: 0),
            part(id: 1, role: .body, z: 0)
        ]
    }

    private func fit(id: UInt64) -> WardrobeAssembly.Fit {
        .init(garmentID: id, referenceID: 1, triangles: [.init(garment: 0, reference: 0)],
              minimumClearanceMetres: 0.0625, maximumGapMetres: 0.375)
    }

    private let faceSeam = WardrobeAssembly.Seam(firstPart: 1, firstVertex: 0, secondPart: 2,
                                                 secondVertex: 0, maximumGapMetres: 0)

    private func admit(_ parts: [WardrobeAssembly.Part], fits: [WardrobeAssembly.Fit]? = nil,
                       seams: [WardrobeAssembly.Seam]? = nil, samples: [Double] = [0, 0.5, 1],
                       limits: WardrobeAssembly.Limits? = nil, layerFits: [WardrobeAssembly.Fit] = []) throws -> WardrobeAssembly.Result {
        try WardrobeAssembly.admit(combinationID: 42, parts: parts, fits: fits ?? [fit(id: 4), fit(id: 3)],
                                   seams: seams ?? [faceSeam], sampleTimes: samples, limits: limits ?? self.limits, layerFits: layerFits)
    }

    func testThreeStableCombinationsWithTwoGarments() throws {
        for proportion in 1...3 {
            let source = try parts(proportion: proportion)
            let original = try admit(source)
            let repeatBuild = try admit(Array(source.reversed()))
            XCTAssertEqual(original.combinationID, 42)
            XCTAssertEqual(original.parts.map(\.id), [1, 2, 3, 4])
            XCTAssertEqual(original.parts.map(\.sha256), repeatBuild.parts.map(\.sha256))
            XCTAssertEqual(original.parts.map(\.presetID), [1,2,3,4].map { UInt64(proportion * 10 + $0) })
            XCTAssertEqual(original.sampleCount, 4)
            XCTAssertEqual(original.chargedVertexSamples, 112)
        }
    }

    func testLayerFitPreservesCoverageAndRejectsInvertedOrCyclicLayers() throws {
        func layer(_ outer: UInt64, _ inner: UInt64) -> WardrobeAssembly.Fit {
            .init(garmentID: outer, referenceID: inner, triangles: [.init(garment: 0, reference: 0)],
                  minimumClearanceMetres: 0.0625, maximumGapMetres: 0.375)
        }
        let source = try parts(proportion: 1)
        let accepted = try admit(source, layerFits: [layer(4, 3)])
        XCTAssertEqual(accepted.chargedVertexSamples, 136)
        // Both garments pass their individual body fit, yet the layer has
        // reversed order relative to its independently declared inner panel.
        XCTAssertThrowsError(try admit(parts(proportion: 1, garmentOffset: 0.3125),
                                       layerFits: [layer(4, 3)])) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .fitOutsideLimits(partID: 4, sample: 0))
        }
        XCTAssertThrowsError(try admit(source, layerFits: [layer(4, 3), layer(3, 4)])) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .invalidFit(partID: 3))
        }
        XCTAssertThrowsError(try admit(source, layerFits: [layer(4, 4)]))
        XCTAssertThrowsError(try admit(source, fits: [fit(id: 3)], layerFits: [layer(4, 3)]))
        let tight = try XCTUnwrap(WardrobeAssembly.Limits(maximumTotalPackBytes: 256_000, maximumVertexSamples: 135))
        XCTAssertThrowsError(try admit(source, limits: tight, layerFits: [layer(4, 3)])) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .budgetExceeded)
        }
    }

    func testPenetrationAndMotionFailureIdentifyGarment() throws {
        XCTAssertThrowsError(try admit(parts(proportion: 1, garmentOffset: -0.125))) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .fitOutsideLimits(partID: 3, sample: 0))
        }
        XCTAssertThrowsError(try admit(parts(proportion: 1, movingGarment: true))) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .fitOutsideLimits(partID: 3, sample: 2))
        }
        XCTAssertThrowsError(try admit(parts(proportion: 1, invalidClip: true))) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .incompatibleRigOrClip(partID: 3))
        }
    }

    func testMalformedCoverageAndBudgetRejected() throws {
        let source = try parts(proportion: 1)
        XCTAssertThrowsError(try admit(source, fits: [fit(id: 4), fit(id: 4)]))
        let invalid = WardrobeAssembly.Fit(garmentID: 3, referenceID: 1,
            triangles: [.init(garment: 0, reference: Int.max)],
            minimumClearanceMetres: 0, maximumGapMetres: 1)
        XCTAssertThrowsError(try admit(source, fits: [invalid, fit(id: 4)])) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .invalidFit(partID: 3))
        }
        XCTAssertThrowsError(try admit(source, seams: []))
        XCTAssertThrowsError(try admit(source, samples: [0, 0.5]))
        let tight = try XCTUnwrap(WardrobeAssembly.Limits(maximumTotalPackBytes: 256_000, maximumVertexSamples: 111))
        XCTAssertThrowsError(try admit(source, limits: tight)) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .budgetExceeded)
        }
        let tiny = try XCTUnwrap(WardrobeAssembly.Limits(maximumTotalPackBytes: 1, maximumVertexSamples: 4096))
        XCTAssertThrowsError(try admit(source, limits: tiny)) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .budgetExceeded)
        }
    }

    func testFaceSeamAndMixedRigCannotPassAdmission() throws {
        var source = try parts(proportion: 1)
        let badSeam = WardrobeAssembly.Seam(firstPart: 1, firstVertex: 0, secondPart: 2,
                                         secondVertex: 1, maximumGapMetres: 0.01)
        XCTAssertThrowsError(try admit(source, seams: [badSeam])) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .seamOutsideLimits(index: 0, sample: 0))
        }
        source[0] = try parts(proportion: 2)[0]
        XCTAssertThrowsError(try admit(source)) {
            XCTAssertEqual($0 as? WardrobeAssembly.Rejection, .incompatibleRigOrClip(partID: 4))
        }
    }
}
