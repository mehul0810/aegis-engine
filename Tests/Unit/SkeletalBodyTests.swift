import AegisCore
import simd
import XCTest

final class SkeletalBodyTests: XCTestCase {
    private func rig(_ id: UInt64 = 7) throws -> Skeleton {
        let root = try XCTUnwrap(Skeleton.Transform(translation: [1, 2, 0]))
        let arm = try XCTUnwrap(Skeleton.Transform(translation: [2, 0, 0]))
        return try XCTUnwrap(Skeleton(id: id, joints: [
            .init(id: 40, parentIndex: nil, restLocal: root),
            .init(id: 20, parentIndex: 0, restLocal: arm)
        ], maximumJoints: 2))
    }

    private let base = SkeletalBody.Segment(jointID: 40, kilograms: 3, localCenter: .zero)
    private let tip = SkeletalBody.Segment(jointID: 20, kilograms: 1, localCenter: [1, 0, 0])
    private let point = SkeletalBody.Landmark(id: 90, jointID: 20, localPoint: [2, 0, 0], localAxis: [1, 0, 0])

    typealias Limit = SkeletalBody.JointLimit

    func testSegmentSamplesExposeCompensatingCenterErrors() throws {
        let skeleton = try rig()
        func profile(_ offset: Float) throws -> SkeletalBody {
            try XCTUnwrap(SkeletalBody(version: 1, skeletonID: skeleton.id, skeleton: skeleton,
                source: .authored, kilograms: 4, segments: [
                    .init(jointID: 40, kilograms: 3, localCenter: [offset,0,0]),
                    .init(jointID: 20, kilograms: 1, localCenter: [1 - 3 * offset,0,0])
                ], landmarks: [point], jointLimits: []))
        }
        let baseline = try profile(0)
        let reference = try XCTUnwrap(baseline.sampleWithSegments(skeleton.restPose))
        let candidate = try XCTUnwrap(profile(0.125).sampleWithSegments(skeleton.restPose))
        XCTAssertEqual(reference.sample.centerOfMass, candidate.sample.centerOfMass)
        XCTAssertEqual(candidate.segments.map(\.jointID), [20, 40])
        XCTAssertEqual(candidate.segments.map(\.kilograms), [1, 3])
        XCTAssertEqual(candidate.segments.map(\.centerMetres), [[3.625,2,0], [1.125,2,0]])
        XCTAssertNil(try baseline.sampleWithSegments(rig(8).restPose))
        let rotation = simd_quatf(angle: .pi / 2, axis: [0,0,1])
        var locals = skeleton.restPose.locals
        locals[0] = try XCTUnwrap(.init(translation: [1,2,0], rotationXYZW: rotation.vector))
        let posed = try XCTUnwrap(baseline.sampleWithSegments(XCTUnwrap(skeleton.pose(localTransforms: locals))))
        XCTAssertLessThan(simd_distance(posed.segments[0].centerMetres, [1,5,0]), 1e-5)
    }

    func testLandmarkErrorsRequireCompleteIDsAndMeasureDirectedAxes() throws {
        let skeleton = try rig()
        func sample(_ points: [SkeletalBody.Landmark]) throws -> SkeletalBody.Sample {
            let body = try XCTUnwrap(SkeletalBody(version: 1, skeletonID: skeleton.id, skeleton: skeleton,
                source: .authored, kilograms: 4, segments: [base, tip], landmarks: points, jointLimits: []))
            return try XCTUnwrap(body.sample(skeleton.restPose))
        }
        let root = SkeletalBody.Landmark(id: 3, jointID: 40, localPoint: .zero, localAxis: [0,1,0])
        let reference = try sample([point, root])
        let candidate = try sample([
            .init(id: 3, jointID: 40, localPoint: [0,0,0.125], localAxis: [0,-1,0]),
            .init(id: 90, jointID: 20, localPoint: [2,0,0], localAxis: [0,1,0])])
        let errors = try XCTUnwrap(candidate.landmarkErrors(from: reference))
        XCTAssertEqual(errors.map(\.id), [3, 90])
        XCTAssertEqual(errors.map(\.distanceMetres), [0.125, 0])
        XCTAssertEqual(errors[0].axisAngleRadians, .pi, accuracy: 1e-12)
        XCTAssertEqual(errors[1].axisAngleRadians, .pi / 2, accuracy: 1e-12)
        XCTAssertNil(try sample([point]).landmarkErrors(from: reference))
        XCTAssertNil(try sample([point, .init(id: 4, jointID: 40, localPoint: .zero,
                                              localAxis: [0,1,0])]).landmarkErrors(from: reference))
        let exact = try XCTUnwrap(reference.landmarkErrors(from: reference))
        XCTAssertTrue(exact.allSatisfy { $0.distanceMetres == 0 && $0.axisAngleRadians == 0 })
    }

    func testReferenceProfileAdmissionIsOrderIndependentAndPreservesWorkingBody() throws {
        let skeleton = try rig()
        let second = SkeletalBody.Landmark(id: 91, jointID: 40, localPoint: .zero, localAxis: [0,1,0])
        let parent = try XCTUnwrap(Limit(jointID: 40, localAxis: [0,1,0], twistRadians: [-1,1],
                                         maximumSwingRadians: 1))
        func child(_ ratio: Float) throws -> Limit {
            let link = try XCTUnwrap(Limit.Coupling(parentRatio: ratio, toleranceRadians: 0.1))
            return try XCTUnwrap(Limit(jointID: 20, localAxis: [1,0,0], twistRadians: [-1,1],
                                       maximumSwingRadians: 1, coupling: link))
        }
        let coupled = try child(0.5)
        func bind(_ masses: [SkeletalBody.Segment], markers: [SkeletalBody.Landmark]? = nil,
                  limits: [Limit]? = nil, source: SkeletalBody.Source = .authored) throws -> SkeletalBody {
            try XCTUnwrap(SkeletalBody(version: 1, skeletonID: skeleton.id, skeleton: skeleton, source: source,
                kilograms: 4, segments: masses, landmarks: markers ?? [point, second],
                jointLimits: limits ?? [parent, coupled]))
        }
        let approved = try bind([base, tip])
        let reordered = try bind([tip, base], markers: [second, point], limits: [coupled, parent])
        XCTAssertNil(reordered.mismatch(from: approved))
        let partial = try bind([.init(jointID: 40, kilograms: 4, localCenter: .zero)])
        XCTAssertEqual(partial.mismatch(from: approved), .segmentSet)
        let redistributed = try bind([.init(jointID: 40, kilograms: 2, localCenter: .zero),
                                      .init(jointID: 20, kilograms: 2, localCenter: [1,0,0])])
        XCTAssertEqual(redistributed.mismatch(from: approved), .mass(jointID: 20))
        let moved = try bind([tip, .init(jointID: 40, kilograms: 3, localCenter: [0.125,0,0])])
        XCTAssertEqual(moved.mismatch(from: approved), .center(jointID: 40))
        XCTAssertNil(moved.mismatch(from: approved, centerToleranceMetres: 0.125))
        XCTAssertEqual(moved.mismatch(from: approved, centerToleranceMetres: Double(0.125).nextDown),
                       .center(jointID: 40))
        for x: Double in [-1, .nan, .infinity] {
            XCTAssertEqual(approved.mismatch(from: approved, centerToleranceMetres: x), .invalidTolerance)
        }
        let missing = try bind([base, tip], markers: [point])
        XCTAssertEqual(missing.mismatch(from: approved), .landmarks)
        let changed = try bind([base, tip], limits: [parent, child(0.75)])
        XCTAssertEqual(changed.mismatch(from: approved), .jointLimits)
        let measured = try bind([base, tip], source: .measured(referenceID: 1))
        let other = try bind([base, tip], source: .measured(referenceID: 2))
        XCTAssertEqual(measured.mismatch(from: approved), .source)
        XCTAssertEqual(measured.mismatch(from: other), .source)
        XCTAssertNil(reordered.mismatch(from: approved))
        XCTAssertNotNil(approved.sample(skeleton.restPose))
    }

    private func constrained(_ skeleton: Skeleton, _ limits: [Limit]) -> SkeletalBody? {
        .init(version: 1, skeletonID: skeleton.id, skeleton: skeleton, source: .authored,
              kilograms: 4, segments: [base, tip], landmarks: [point], jointLimits: limits)
    }

    func testSwingWindowReservesBothEndsAndRejectsInvalidTiming() throws {
        typealias Window = SkeletalBody.SwingWindow
        let step = try XCTUnwrap(Window(duration: 32, liftOff: 3, touchdown: 29))
        for t: Double in [-1, 0, 2.5, 3] { XCTAssertEqual(step.phase(at: t), 0) }
        for t: Double in [29, 29.5, 32, 36] { XCTAssertEqual(step.phase(at: t), 1) }
        XCTAssertEqual(step.phase(at: 3.5), 0.5 / 26)
        XCTAssertEqual(step.phase(at: 16), 0.5)
        XCTAssertEqual(step.phase(at: 28.5), 25.5 / 26)
        XCTAssertNil(step.phase(at: .nan))
        XCTAssertNil(step.phase(at: .infinity))
        XCTAssertNil(Window(duration: .infinity, liftOff: 1, touchdown: 2))
        XCTAssertNil(Window(duration: 1, liftOff: -1, touchdown: 1))
        XCTAssertNil(Window(duration: 1, liftOff: 0, touchdown: 1.1))
        XCTAssertNil(Window(duration: 1, liftOff: 0.5, touchdown: 0.5))
        XCTAssertNil(Window(duration: 1, liftOff: 0.75, touchdown: 0.25))
        XCTAssertNil(Window(duration: 1, liftOff: .nan, touchdown: 1))
        XCTAssertEqual(Window(duration: 1, liftOff: 0, touchdown: 1)?.phase(at: 0.3), 0.3)
        let fractional = try XCTUnwrap(Window(duration: 1, liftOff: 0.3, touchdown: 1))
        XCTAssertLessThan(try XCTUnwrap(fractional.phase(at: Double(1).nextDown)), 1)
        let wide = try XCTUnwrap(Window(duration: 4, liftOff: 0, touchdown: 4))
        XCTAssertGreaterThan(try XCTUnwrap(wide.phase(at: .leastNonzeroMagnitude)), 0)
    }

    func testCompressedTransferPreservesFixedTargetPulseAcceleration() throws {
        typealias Window = SkeletalBody.SwingWindow
        let full = try XCTUnwrap(Window(duration: 32, liftOff: 0, touchdown: 32))
        let short = try XCTUnwrap(Window(duration: 32, liftOff: 3, touchdown: 29))
        XCTAssertEqual(full.accelerationPreservingScale, 1)
        XCTAssertEqual(short.accelerationPreservingScale, 676.0 / 1024)
        let offset = try XCTUnwrap(Window(duration: 16, liftOff: 1, touchdown: 14))
        XCTAssertEqual(offset.accelerationPreservingScale, short.accelerationPreservingScale)
        let skeleton = try rig()
        let sample = try XCTUnwrap(constrained(skeleton, [])?.sample(skeleton.restPose))
        func acceleration(_ window: Window, phase: Double) throws -> Double {
            let span = window.touchdown - window.liftOff
            let dt = span / 16
            let time = window.liftOff + phase * span
            func x(_ t: Double) throws -> Double {
                let u = try XCTUnwrap(window.phase(at: t))
                let shift = try XCTUnwrap(sample.weightShift(toward: [3,0,0], swingPhase: Float(u),
                                                            maximumMetres: 0.045))
                return Double(shift.x) * window.accelerationPreservingScale
            }
            return try (x(time - dt) - 2 * x(time) + x(time + dt)) / (dt * dt)
        }
        for phase in [0.125, 0.5, 0.875] {
            let expected = try acceleration(full, phase: phase)
            XCTAssertNotEqual(expected, 0)
            XCTAssertEqual(try acceleration(short, phase: phase), expected, accuracy: 1e-12)
        }
    }

    func testLateralTransferOnlyDuringSingleSupport() throws {
        let swing = try XCTUnwrap(SkeletalBody.SwingWindow(duration: 32, liftOff: 4, touchdown: 24))
        func shift(_ t: Double, _ distance: Double = 0.1, _ limit: Double = 0.02) -> Double? {
            swing.lateralTransfer(at: t, stanceStart: 8, stanceEnd: 20,
                                  lateralDistanceMetres: distance, maximumMetres: limit)
        }
        for time in [0.0, 4, 6, 8, 20, 22, 24, 32] { XCTAssertEqual(shift(time), 0) }
        XCTAssertEqual(shift(14), 0.02)
        XCTAssertEqual(shift(14, -0.01), -0.01)
        XCTAssertEqual(shift(11), shift(17))
        XCTAssertEqual(shift(14, -1), -0.02)
        XCTAssertNil(shift(.nan))
        XCTAssertNil(shift(10, .infinity))
        XCTAssertNil(shift(10, 1, -1))
        XCTAssertNil(swing.lateralTransfer(at: 10, stanceStart: 12, stanceEnd: 11,
                                           lateralDistanceMetres: 0.1, maximumMetres: 0.02))
    }

    func testWeightShiftIsHorizontalBoundedAndIndependentOfPriorSamples() throws {
        let skeleton = try rig()
        let sample = try XCTUnwrap(constrained(skeleton, [])?.sample(skeleton.restPose))
        func shift(_ phase: Float, _ limit: Float = 0.05, _ target: SIMD3<Float> = [4.75,10,4]) -> SIMD3<Float>? {
            sample.weightShift(toward: target, swingPhase: phase, maximumMetres: limit)
        }
        let peak = try XCTUnwrap(shift(0.5))
        XCTAssertEqual(peak.y, 0)
        XCTAssertEqual(peak.x / peak.z, 0.75, accuracy: 0.000001)
        XCTAssertLessThan(simd_length(peak), 0.05)
        XCTAssertGreaterThan(simd_length(peak), 0.049)
        XCTAssertEqual(shift(0), .zero)
        XCTAssertEqual(shift(1), .zero)
        XCTAssertEqual(shift(0.25), shift(0.75))
        XCTAssertEqual(shift(0.5, 0), .zero)
        XCTAssertEqual(shift(0.5, 1, [1.75,100,0]), .zero)
        XCTAssertEqual(shift(0.5, 0.05, [-1.25,-2,-4]), -peak)
        XCTAssertNil(shift(-0.01))
        XCTAssertNil(shift(1.01))
        XCTAssertNil(shift(.nan))
        XCTAssertNil(shift(0.5, -1))
        XCTAssertNil(shift(0.5, .infinity))
        XCTAssertNil(shift(0.5, 1, [0,.nan,0]))
        XCTAssertEqual(shift(0.5), peak)
    }

    func testAuthoredTravelOnlyOffsetsTheAlignedPartOfWeightTransfer() throws {
        let skeleton = try rig()
        let sample = try XCTUnwrap(constrained(skeleton, [])?.sample(skeleton.restPose))
        let target: SIMD3<Float> = [4.75,10,4]
        let full = try XCTUnwrap(sample.weightShift(toward: target, swingPhase: 0.5, maximumMetres: 0.045))
        func remaining(_ offset: SIMD3<Float>, phase: Float = 0.5) -> SIMD3<Float>? {
            sample.weightShift(toward: target, swingPhase: phase, maximumMetres: 0.045, authoredOffset: offset)
        }
        XCTAssertEqual(remaining(.zero), full)
        XCTAssertEqual(remaining(-full), full)
        XCTAssertEqual(remaining([full.z,1,-full.x]), full)
        XCTAssertEqual(remaining(full * 0.5), full * 0.5)
        XCTAssertEqual(remaining(full), .zero)
        XCTAssertEqual(remaining(full * 2), .zero)
        XCTAssertEqual(remaining(-full, phase: 0), .zero)
        XCTAssertEqual(remaining(full, phase: 1), .zero)
        XCTAssertNil(remaining([.infinity,0,0]))
        XCTAssertNil(remaining([0,.nan,0]))
        XCTAssertNil(remaining(.zero, phase: -1))
        XCTAssertEqual(remaining(.zero), full)
    }

    func testExtrapolatedSupportUsesVelocityAndLegLengthWithoutMovingThePose() throws {
        let skeleton = try rig()
        let sample = try XCTUnwrap(constrained(skeleton, [])?.sample(skeleton.restPose))
        // Centre (1.75, 0) lies 0.25 m from the right edge. With l/g = 1/4,
        // a velocity of 0.5 m/s reaches that edge in the extrapolation.
        let box: [SIMD3<Float>] = [[0,0,-1],[2,0,-1],[2,0,1],[0,0,1]]
        func margins(_ v: SIMD2<Float>, length: Float = 1, gravity: Float = 4,
                     points: [SIMD3<Float>]? = nil) -> SkeletalBody.Sample.SupportMargins? {
            sample.supportMargins(contacts: points ?? box, velocityXZMetresPerSecond: v,
                                  legLengthMetres: length, gravityMetresPerSecondSquared: gravity)
        }
        let baseline = try XCTUnwrap(sample.supportMargin(contacts: box))
        XCTAssertEqual(baseline, 0.25)
        XCTAssertEqual(margins(.zero)?.extrapolated, baseline)
        XCTAssertEqual(margins([0.5,0])?.extrapolated, 0)
        XCTAssertEqual(margins([1,0])?.projected, baseline)
        XCTAssertEqual(margins([1,0])?.extrapolated, -0.25)
        XCTAssertEqual(margins([-1,0])?.extrapolated, 0.75)
        XCTAssertEqual(margins([0,-3])?.extrapolated, -0.5)
        XCTAssertEqual(margins([1,0], length: 4)?.extrapolated, -0.75)
        XCTAssertEqual(margins([1,0], gravity: 16)?.extrapolated, 0)
        XCTAssertNil(margins([.nan,0]))
        XCTAssertNil(margins([0,.infinity]))
        for invalid: Float in [0,-1,.nan,.infinity] {
            XCTAssertNil(margins(.zero, length: invalid))
            XCTAssertNil(margins(.zero, gravity: invalid))
        }
        XCTAssertNil(margins(.zero, points: []))
        XCTAssertNil(margins(.zero, points: Array(repeating: .zero, count: 65)))
        XCTAssertEqual(margins(.zero)?.projected, baseline)
        XCTAssertEqual(sample.centerOfMass, [1.75,2,0])
    }

    func testSupportMarginIncludesBothFeetAndUsesFiniteSegments() throws {
        let skeleton = try rig()
        let sample = try XCTUnwrap(constrained(skeleton, [])?.sample(skeleton.restPose))
        XCTAssertEqual(sample.centerOfMass, [1.75, 2, 0])
        let left: [SIMD3<Float>] = [[0,0,-1],[1,0,-1],[1,0,1],[0,0,1]]
        let right = left.map { $0 + [2.5,0.2,0] }
        let both = left + right
        XCTAssertEqual(sample.supportMargin(contacts: both), 1)
        XCTAssertEqual(sample.supportMargin(contacts: left), -0.75)
        XCTAssertEqual(sample.supportMargin(contacts: right), -0.75)
        let shuffled = Array(both.reversed()) + left + [[1.75,0,0]]
        XCTAssertEqual(sample.supportMargin(contacts: shuffled), 1)
        XCTAssertEqual(sample.supportMargin(contacts: left.map { $0 + [0.75,0,0] }), 0)
        let diagonal = left.map { $0 + [0,0,2] }
        XCTAssertEqual(sample.supportMargin(contacts: diagonal), -1.25)
        XCTAssertEqual(sample.supportMargin(contacts: [[-1e20,0,0],[1,0,0],[1,0,1]]), -0.75)
        XCTAssertEqual(sample.supportMargin(contacts: Array(repeating: left, count: 16).flatMap { $0 }), -0.75)
        XCTAssertNil(sample.supportMargin(contacts: Array(repeating: left, count: 17).flatMap { $0 }))
        XCTAssertNil(sample.supportMargin(contacts: []))
        XCTAssertNil(sample.supportMargin(contacts: [[0,0,0],[1,0,1],[2,1,2]]))
        XCTAssertNil(sample.supportMargin(contacts: Array(repeating: .zero, count: 3)))
        XCTAssertNil(sample.supportMargin(contacts: left + [[0,.nan,0]]))
        XCTAssertNil(sample.supportMargin(contacts: left + [[.infinity,0,0]]))
        XCTAssertEqual(sample.supportMargin(contacts: both), 1)
    }

    func testCouplingUsesLocalRestAxesAndRejectsIndividuallyLegalMotion() throws {
        let rest = simd_quatf(angle: .pi/2, axis: [1,0,0])
        let skeleton = try XCTUnwrap(Skeleton(id: 8, joints: [
            .init(id: 40, parentIndex: nil, restLocal: try XCTUnwrap(.init(rotationXYZW: rest.vector))),
            .init(id: 20, parentIndex: 0, restLocal: try XCTUnwrap(.init(translation: [1,0,0])))
        ], maximumJoints: 2))
        let parent = try XCTUnwrap(Limit(jointID: 40, localAxis: [0,0,1],
                                         twistRadians: [-0.1,0.8], maximumSwingRadians: 0.1))
        let inverse = try XCTUnwrap(Limit.Coupling(parentRatio: -0.5, toleranceRadians: 0.01))
        let child = try XCTUnwrap(Limit(jointID: 20, localAxis: [0,1,0], twistRadians: [-0.6,0.1],
                                        maximumSwingRadians: 0.1, coupling: inverse))
        let body = try XCTUnwrap(constrained(skeleton, [child,parent]))
        func sample(_ a: Float, _ b: Float, swing: Float = 0, sign: Float = 1) throws -> SkeletalBody.Sample? {
            let rotation = rest * simd_quatf(angle: swing, axis: [1,0,0]) * simd_quatf(angle: a, axis: [0,0,1])
            let p = try XCTUnwrap(Skeleton.Transform(rotationXYZW: rotation.vector * sign))
            let c = try XCTUnwrap(Skeleton.Transform(translation: [1,0,0],
                rotationXYZW: simd_quatf(angle: b, axis: [0,1,0]).vector))
            return body.sample(try XCTUnwrap(skeleton.pose(localTransforms: [p,c])))
        }
        XCTAssertNotNil(try sample(0.6,-0.3, swing: 0.05))
        XCTAssertNotNil(try sample(0.6,-0.3, sign: -1))
        XCTAssertNil(try sample(0.6,-0.2))
        XCTAssertNil(try sample(0.6,-0.3, swing: 0.15))
        XCTAssertNil(try sample(-0.15,0.075))
        XCTAssertNil(try sample(0.9,-0.45))
        XCTAssertNotNil(try sample(0.6,-0.3))
    }

    func testInvalidJointBindingsCannotReplaceAWorkingProfile() throws {
        let skeleton = try rig()
        let pair = try XCTUnwrap(Limit.Coupling(parentRatio: 1, toleranceRadians: 0))
        func limit(_ id: UInt32, paired: Bool = false) throws -> Limit {
            try XCTUnwrap(.init(jointID: id, localAxis: [0,0,1], twistRadians: [-.pi,.pi],
                                maximumSwingRadians: .pi, coupling: paired ? pair : nil))
        }
        let root = try limit(40), child = try limit(20, paired: true)
        let original = try XCTUnwrap(constrained(skeleton, [root,child]))
        XCTAssertNil(constrained(skeleton, [child]))
        XCTAssertNil(constrained(skeleton, [try limit(40, paired: true)]))
        XCTAssertNil(constrained(skeleton, [root,root]))
        XCTAssertNil(constrained(skeleton, [try limit(99)]))
        XCTAssertNil(constrained(skeleton, Array(repeating: root, count: 257)))
        for axis: SIMD3<Float> in [.zero, [0,0,2], [.nan,0,0]] {
            XCTAssertNil(Limit(jointID: 40, localAxis: axis, twistRadians: [-1,1], maximumSwingRadians: 1))
        }
        for bad: Float in [.nan,.infinity,-1] {
            XCTAssertNil(Limit.Coupling(parentRatio: 0.7, toleranceRadians: bad))
            XCTAssertNil(Limit(jointID: 40, localAxis: [0,1,0], twistRadians: [-1,bad], maximumSwingRadians: 1))
            XCTAssertNil(Limit(jointID: 40, localAxis: [0,1,0], twistRadians: [-1,1], maximumSwingRadians: bad))
        }
        XCTAssertNil(Limit.Coupling(parentRatio: .nan, toleranceRadians: 0))
        var locals = skeleton.restPose.locals
        locals[1] = try XCTUnwrap(.init(translation: [2.001,0,0]))
        XCTAssertNil(original.sample(try XCTUnwrap(skeleton.pose(localTransforms: locals))))
        locals[1] = try XCTUnwrap(.init(translation: [2,0,0], rotationXYZW: [1,0,0,0]))
        XCTAssertNil(original.sample(try XCTUnwrap(skeleton.pose(localTransforms: locals))))
        locals[1] = try XCTUnwrap(.init(translation: [2,0,0],
            rotationXYZW: simd_quatf(angle: .pi, axis: [1,0,0]).vector))
        XCTAssertNil(original.sample(try XCTUnwrap(skeleton.pose(localTransforms: locals))))
        XCTAssertNotNil(original.sample(skeleton.restPose))
    }

    func testMaximumCoupledChainBindsInSkeletonOrder() throws {
        let identity = try XCTUnwrap(Skeleton.Transform())
        let joints = (0..<256).map { i in
            Skeleton.Joint(id: UInt32(i), parentIndex: i == 0 ? nil : i-1, restLocal: identity)
        }
        let skeleton = try XCTUnwrap(Skeleton(id: 19, joints: joints, maximumJoints: 256))
        let pair = try XCTUnwrap(Limit.Coupling(parentRatio: 1, toleranceRadians: 0.001))
        let limits = try joints.reversed().map { joint in
            try XCTUnwrap(Limit(jointID: joint.id, localAxis: [0,0,1], twistRadians: [-1,1],
                                maximumSwingRadians: 0.1, coupling: joint.id == 0 ? nil : pair))
        }
        let body = try XCTUnwrap(constrained(skeleton, limits))
        let bent = try XCTUnwrap(Skeleton.Transform(rotationXYZW: simd_quatf(angle: 0.01, axis: [0,0,1]).vector))
        var locals = Array(repeating: bent, count: 256)
        XCTAssertNotNil(body.sample(try XCTUnwrap(skeleton.pose(localTransforms: locals))))
        locals[255] = identity
        XCTAssertNil(body.sample(try XCTUnwrap(skeleton.pose(localTransforms: locals))))
        XCTAssertNotNil(body.sample(skeleton.restPose))
    }

    func testOffsetRotationAndUnequalMassHaveIndependentAnalyticResults() throws {
        let skeleton = try rig()
        let body = try XCTUnwrap(SkeletalBody(version: 1, skeletonID: 7, skeleton: skeleton, source: .authored,
                                             kilograms: 4, segments: [base, tip], landmarks: [point]))
        let rest = try XCTUnwrap(body.sample(skeleton.restPose))
        XCTAssertEqual(rest.centerOfMass, [1.75, 2, 0])
        XCTAssertEqual(rest.landmarks[90]?.point, [5, 2, 0])
        var locals = skeleton.restPose.locals
        locals[1] = try XCTUnwrap(.init(translation: [2, 0, 0],
                                         rotationXYZW: simd_quatf(angle: .pi / 2, axis: [0, 0, 1]).vector))
        let sample = try XCTUnwrap(body.sample(XCTUnwrap(skeleton.pose(localTransforms: locals))))
        let mark = try XCTUnwrap(sample.landmarks[90])
        XCTAssertLessThan(simd_distance(mark.point, [3, 4, 0]), 1e-5)
        XCTAssertLessThan(simd_distance(mark.axis, [0, 1, 0]), 1e-5)
        XCTAssertLessThan(simd_distance(sample.centerOfMass, [1.5, 2.25, 0]), 1e-5)
        XCTAssertNil(body.sample(try rig(8).restPose))
        locals[1] = try XCTUnwrap(.init(scale: [2, 1, 1]))
        XCTAssertNil(body.sample(try XCTUnwrap(skeleton.pose(localTransforms: locals))))
        XCTAssertEqual(body.sample(skeleton.restPose)?.centerOfMass, rest.centerOfMass)
    }

    func testRejectsBadIdentityMissingJointsMassAndAxes() throws {
        let skeleton = try rig()
        func bind(_ segments: [SkeletalBody.Segment], _ markers: [SkeletalBody.Landmark],
                  version: Int = 1, id: UInt64 = 7, total: Double = 4) -> SkeletalBody? {
            .init(version: version, skeletonID: id, skeleton: skeleton, source: .authored,
                  kilograms: total, segments: segments, landmarks: markers)
        }
        let parts = [tip, base]
        XCTAssertNil(bind(parts, [point], version: 2))
        XCTAssertNil(bind(parts, [point], id: 1))
        XCTAssertNil(bind(parts, [point], total: 3))
        XCTAssertNil(bind(parts, [point], total: .infinity))
        XCTAssertNil(bind([tip, tip], [point], total: 2))
        XCTAssertNil(bind([.init(jointID: 40, kilograms: 4, localCenter: [.nan, 0, 0])], [point]))
        XCTAssertNil(bind([.init(jointID: 1, kilograms: 4, localCenter: .zero)], [point]))
        XCTAssertNil(bind([.init(jointID: 20, kilograms: -1, localCenter: .zero),
                           .init(jointID: 40, kilograms: 5, localCenter: .zero)], [point]))
        XCTAssertNil(bind(parts, []))
        XCTAssertNil(bind(parts, [point, point]))
        XCTAssertNil(bind(parts, [.init(id: 10, jointID: 1, localPoint: .zero, localAxis: [0, 1, 0])]))
        for axis: SIMD3<Float> in [.zero, [0, 2, 0], [.infinity, 0, 0], [0, 0, .nan]] {
            XCTAssertNil(bind(parts, [.init(id: 1, jointID: 40, localPoint: .zero, localAxis: axis)]))
        }
        let markers: [SkeletalBody.Landmark] = (0...256).map {
            .init(id: UInt32($0), jointID: 20, localPoint: .zero, localAxis: [0, 1, 0])
        }
        XCTAssertNil(bind(parts, markers))
        XCTAssertNotNil(bind(parts, Array(markers.dropLast())))
    }
}
