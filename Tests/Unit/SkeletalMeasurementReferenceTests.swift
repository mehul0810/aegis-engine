import AegisCore
import AegisAssets
import simd
import XCTest

final class SkeletalMeasurementReferenceTests: XCTestCase {
    typealias Reference = SkeletalBody.MeasurementReference

    // Separate numeric inputs for two intentionally asymmetric fictional
    // proportions. These are analytic fixtures, not human measurements.
    private func body(tall: Bool, shiftedMass: Bool = false,
                      reversedAxis: Bool = false, swapAttachment: Bool = false,
                      extraLandmark: Bool = false) throws -> SkeletalBody {
        let hipHeight: Float = tall ? 1.125 : 0.875
        let leftLength: Float = tall ? 0.5 : 0.375
        let rightLength: Float = tall ? 0.625 : 0.5
        let skeleton = try XCTUnwrap(Skeleton(id: tall ? 2 : 1, joints: [
            .init(id: 30, parentIndex: nil,
                  restLocal: XCTUnwrap(Skeleton.Transform(translation: [0, hipHeight, 0]))),
            .init(id: 10, parentIndex: 0,
                  restLocal: XCTUnwrap(Skeleton.Transform(translation: [-0.125, -leftLength, 0]))),
            .init(id: 20, parentIndex: 0,
                  restLocal: XCTUnwrap(Skeleton.Transform(translation: [0.125, -rightLength, 0])))
        ], maximumJoints: 3))
        let leftMass: Double = tall ? 10 : 8
        let rightMass: Double = tall ? 12 : 9
        let shift: Double = shiftedMass ? 0.5 : 0
        var markers: [SkeletalBody.Landmark] = [
            .init(id: 101, jointID: swapAttachment ? 20 : 10,
                  localPoint: [0, -0.125, 0], localAxis: reversedAxis ? [0, -1, 0] : [0, 1, 0]),
            .init(id: 102, jointID: 20, localPoint: [0, -0.25, 0], localAxis: [0, 1, 0])
        ]
        if extraLandmark {
            markers.append(.init(id: 103, jointID: 30, localPoint: .zero, localAxis: [0, 1, 0]))
        }
        return try XCTUnwrap(SkeletalBody(version: 1, skeletonID: skeleton.id, skeleton: skeleton,
            source: .authored, kilograms: tall ? 72 : 59, segments: [
                .init(jointID: 30, kilograms: tall ? 50 : 42, localCenter: [0, 0.25, 0]),
                .init(jointID: 20, kilograms: rightMass + shift, localCenter: [0, 0.125, 0]),
                .init(jointID: 10, kilograms: leftMass - shift, localCenter: [0, 0.125, 0])
            ], landmarks: markers))
    }

    private func segment(_ id: UInt32, joint: SIMD3<Float>, center: SIMD3<Float>,
                         mass: Double, tolerance: Double = 0) -> Reference.Segment {
        .init(jointID: id, jointCenterMetres: joint, massCenterMetres: center, kilograms: mass,
              jointToleranceMetres: tolerance, centerToleranceMetres: tolerance,
              massToleranceKilograms: tolerance)
    }

    private func marker(_ id: UInt32, joint: UInt32, point: SIMD3<Float>,
                        axis: SIMD3<Float> = [0, 1, 0], angle: Double = 0) -> Reference.Landmark {
        .init(id: id, jointID: joint, pointMetres: point, axis: axis,
              pointToleranceMetres: 0, axisToleranceRadians: angle)
    }

    private func reference(tall: Bool) throws -> Reference {
        let segments: [Reference.Segment]
        let markers: [Reference.Landmark]
        if tall {
            segments = [
                segment(20, joint: [0.125, 0.5, 0], center: [0.125, 0.625, 0], mass: 12),
                segment(10, joint: [-0.125, 0.625, 0], center: [-0.125, 0.75, 0], mass: 10),
                segment(30, joint: [0, 1.125, 0], center: [0, 1.375, 0], mass: 50)
            ]
            markers = [
                marker(102, joint: 20, point: [0.125, 0.25, 0]),
                marker(101, joint: 10, point: [-0.125, 0.5, 0])
            ]
        } else {
            segments = [
                segment(30, joint: [0, 0.875, 0], center: [0, 1.125, 0], mass: 42),
                segment(20, joint: [0.125, 0.375, 0], center: [0.125, 0.5, 0], mass: 9),
                segment(10, joint: [-0.125, 0.5, 0], center: [-0.125, 0.625, 0], mass: 8)
            ]
            markers = [
                marker(101, joint: 10, point: [-0.125, 0.375, 0]),
                marker(102, joint: 20, point: [0.125, 0.125, 0])
            ]
        }
        return try XCTUnwrap(Reference(version: 1, referenceID: tall ? 900 : 901,
            kilograms: tall ? 72 : 59, massToleranceKilograms: 0, segments: segments, landmarks: markers))
    }

    func testChecksBothProportionsInCanonicalOrder() throws {
        for tall in [false, true] {
            let candidate = try body(tall: tall)
            let expected = try reference(tall: tall)
            let report = try XCTUnwrap(candidate.compareMeasurements(to: expected))
            XCTAssertTrue(report.accepted)
            XCTAssertEqual(report.candidateSource, .authored)
            XCTAssertEqual(report.referenceID, expected.referenceID)
            XCTAssertEqual(report.skeletonID, candidate.skeleton.id)
            XCTAssertEqual(report.segmentErrors.map(\.jointID), [10, 20, 30])
            XCTAssertEqual(report.landmarkErrors.map(\.id), [101, 102])
            XCTAssertEqual(report.totalMassDifferenceKilograms, 0)
            XCTAssertFalse(try XCTUnwrap(candidate.compareMeasurements(to: reference(tall: !tall))).accepted)
        }
    }

    func testIndependentWholeBodyCenterEnforcesSeparateGate() throws {
        let candidate = try body(tall: true)
        let baseline = try reference(tall: true)
        func make(center: SIMD3<Float>, tolerance: Double) -> Reference? {
            .init(version: 1, referenceID: baseline.referenceID, kilograms: baseline.kilograms,
                  massToleranceKilograms: 0, segments: baseline.segments, landmarks: baseline.landmarks,
                  centerOfMass: .init(pointMetres: center, toleranceMetres: tolerance))
        }
        // Independently specified analytic target: x=(12-10)*0.125/72,
        // y=(50*1.375 + 10*0.75 + 12*0.625)/72.
        let expected = try XCTUnwrap(make(center: [0.25/72, 83.75/72, 0], tolerance: 1e-6))
        let accepted = try XCTUnwrap(candidate.compareMeasurements(to: expected))
        XCTAssertTrue(accepted.accepted)
        XCTAssertEqual(accepted.centerOfMassAccepted, true)
        let wrong = try XCTUnwrap(make(center: [0.1, 83.75/72, 0], tolerance: 0.01))
        let rejected = try XCTUnwrap(candidate.compareMeasurements(to: wrong))
        XCTAssertTrue(rejected.totalMassAccepted)
        XCTAssertTrue(rejected.segmentErrors.allSatisfy(\.accepted))
        XCTAssertFalse(rejected.accepted)
        XCTAssertEqual(rejected.centerOfMassAccepted, false)
        XCTAssertNil(candidate.compareMeasurements(to: baseline)?.centerOfMassAccepted)
        XCTAssertNil(make(center: [.nan,0,0], tolerance: 0))
        XCTAssertNil(make(center: .zero, tolerance: -.infinity))
    }

    func testCompensatingMassErrorsAndWrongAxisFailSeparateGates() throws {
        let report = try XCTUnwrap(body(tall: true, shiftedMass: true, reversedAxis: true)
            .compareMeasurements(to: reference(tall: true)))
        XCTAssertTrue(report.totalMassAccepted)
        XCTAssertFalse(report.accepted)
        XCTAssertEqual(report.segmentErrors.map(\.massDifferenceKilograms), [0.5, 0.5, 0])
        XCTAssertEqual(report.segmentErrors.map(\.accepted), [false, false, true])
        XCTAssertEqual(report.landmarkErrors[0].axisAngleRadians, .pi, accuracy: 1e-10)
        XCTAssertTrue(report.landmarkErrors[1].accepted)
    }

    func testWrongJointBindingAndMissingCorrespondenceDoNotProducePassingReport() throws {
        let expected = try reference(tall: false)
        XCTAssertNil(try body(tall: false, swapAttachment: true).compareMeasurements(to: expected))
        XCTAssertNil(try body(tall: false, extraLandmark: true).compareMeasurements(to: expected))
        let candidate = try body(tall: false)
        XCTAssertNil(try candidate.compareMeasurements(to: expected, pose: body(tall: true).skeleton.restPose))
        let unmatched = try XCTUnwrap(Reference(version: 1, referenceID: 1,
            kilograms: expected.kilograms, massToleranceKilograms: 0,
            segments: expected.segments,
            landmarks: [marker(201, joint: 10, point: .zero), expected.landmarks[1]]))
        XCTAssertNil(candidate.compareMeasurements(to: unmatched))
    }

    func testRejectsMalformedReferenceBeforeComparison() throws {
        let expected = try reference(tall: true)
        func make(_ segments: [Reference.Segment], _ markers: [Reference.Landmark],
                  version: Int = 1, tolerance: Double = 0) -> Reference? {
            Reference(version: version, referenceID: 2, kilograms: expected.kilograms,
                      massToleranceKilograms: tolerance, segments: segments, landmarks: markers)
        }
        XCTAssertNil(make(expected.segments, expected.landmarks, version: 2))
        XCTAssertNil(make(expected.segments, expected.landmarks, tolerance: -.infinity))
        XCTAssertNil(make(expected.segments, expected.landmarks, tolerance: -.leastNonzeroMagnitude))
        XCTAssertNil(make(expected.segments, []))
        XCTAssertNil(make(expected.segments, Array(repeating: expected.landmarks[0], count: 257)))
        XCTAssertNil(make(expected.segments, [expected.landmarks[0], expected.landmarks[0]]))
        XCTAssertNil(make([expected.segments[0], expected.segments[0]], expected.landmarks))
        XCTAssertNil(make([expected.segments[0]], expected.landmarks)) // inconsistent declared mass
        var segments = expected.segments
        segments[0] = segment(10, joint: [.nan, 0, 0], center: .zero, mass: 10)
        XCTAssertNil(make(segments, expected.landmarks))
        segments[0] = segment(10, joint: .zero, center: .zero, mass: 10, tolerance: .infinity)
        XCTAssertNil(make(segments, expected.landmarks))
        XCTAssertNil(make(expected.segments, [marker(101, joint: 10, point: .zero, axis: .zero)]))
        XCTAssertNil(make(expected.segments, [marker(101, joint: 10, point: .zero, angle: 4)]))
    }

    func testPerRowToleranceIsInclusiveAndNotBorrowedFromOtherRows() throws {
        let candidate = try body(tall: true)
        let baseline = try reference(tall: true)
        // Move an independent reference's measured joint and center by
        // exactly 0.125 m. A separate row must not borrow that tolerance.
        let rows = [
            segment(10, joint: [-0.125, 0.75, 0], center: [-0.125, 0.875, 0], mass: 10, tolerance: 0.125),
            segment(20, joint: [0.125, 0.625, 0], center: [0.125, 0.625, 0], mass: 12),
            baseline.segments[2]
        ]
        let expected = try XCTUnwrap(Reference(version: 1, referenceID: 1,
            kilograms: 72, massToleranceKilograms: 0, segments: rows, landmarks: baseline.landmarks))
        let report = try XCTUnwrap(candidate.compareMeasurements(to: expected))
        XCTAssertFalse(report.accepted)
        XCTAssertEqual(report.segmentErrors.map(\.jointDistanceMetres), [0.125, 0.125, 0])
        XCTAssertEqual(report.segmentErrors.map(\.accepted), [true, false, true])
    }

    func testMeasuredAssetGatePreservesPackAndRejectsUnqualifiedReplacement() throws {
        let mesh = try SkinnedMeshPack.bundledLab().binding.mesh
        for tall in [false, true] {
            let profile = try body(tall: tall)
            let rig = profile.skeleton
            let root = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1, 0, 0, 0]))
            let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
                influences: Array(repeating: root, count: mesh.vertices.count)))
            let rest = rig.restPose.locals[0]
            let clip = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
                .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: rest),
                                                .init(timeSeconds: 1, transform: rest)])
            ], maximumKeyframes: 2))
            let expected = try reference(tall: tall)
            let original = try SkinnedMeshPack.encode(binding: binding, clip: clip, body: profile)
            let qualified = try SkinnedMeshPack.encode(binding: binding, clip: clip, body: profile,
                                                       measurementReference: expected)
            XCTAssertEqual(qualified, original)
            let restored = try SkinnedMeshPack.decode(qualified, measurementReference: expected)
            XCTAssertTrue(try XCTUnwrap(restored.body?.compareMeasurements(to: expected)).accepted)

            // The unmeasured/other-proportion candidate is not admitted even
            // though it may pass the original pack's structural validation.
            let v1 = try SkinnedMeshPack.encode(binding: binding, clip: clip)
            XCTAssertThrowsError(try SkinnedMeshPack.decode(v1, measurementReference: expected)) {
                guard let error = $0 as? SkinnedMeshPack.MeasurementRejection, case .missingBody = error else {
                    return XCTFail("Expected missing body")
                }
            }
            let other = try reference(tall: !tall)
            XCTAssertThrowsError(try SkinnedMeshPack.encode(binding: binding, clip: clip, body: profile,
                                                            measurementReference: other)) {
                guard let error = $0 as? SkinnedMeshPack.MeasurementRejection,
                      case .outsideTolerance(let residuals) = error else {
                    return XCTFail("Expected outside-tolerance report")
                }
                XCTAssertFalse(residuals.accepted)
            }
            XCTAssertThrowsError(try SkinnedMeshPack.decode(original, measurementReference: other))
        }
    }

}
