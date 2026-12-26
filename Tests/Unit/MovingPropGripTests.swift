import AegisCore
import simd
import XCTest

final class MovingPropGripTests: XCTestCase {
    typealias V = SIMD3<Float>
    typealias Grip = MovingPropGrip

    /// Fictional two-link arm, two digits, and an unrelated animated branch.
    private func body(scale: Float) throws -> SkeletalBody {
        var joints = [Skeleton.Joint]()
        func append(_ parent: Int?, _ offset: V) throws {
            let local = try XCTUnwrap(Skeleton.Transform(translation: offset))
            joints.append(.init(id: UInt32(joints.count), parentIndex: parent, restLocal: local))
        }
        try append(nil, [0, 1, 0])
        try append(0, .zero)
        try append(1, [0, -0.3, 0])
        try append(2, [0, -0.3, 0])
        for digit in 0..<2 {
            try append(3, [0, 0, Float(digit) * 0.02 * scale])
            try append(joints.count - 1, [0, -0.04 * scale, 0])
        }
        try append(0, [0.15, 0.1, 0])
        let skeleton = try XCTUnwrap(Skeleton(id: scale < 1 ? 1 : 2, joints: joints, maximumJoints: 9))
        return try XCTUnwrap(SkeletalBody(version: 1, skeletonID: skeleton.id, skeleton: skeleton,
            source: .authored, kilograms: 1, segments: [.init(jointID: 0, kilograms: 1, localCenter: .zero)],
            landmarks: [.init(id: 100, jointID: 3, localPoint: .zero, localAxis: [1, 0, 0])]))
    }

    private func anchors(scale: Float) throws -> [Grip.DigitAnchor] {
        try (0..<2).map {
            try XCTUnwrap(Grip.DigitAnchor(distal: 5 + $0 * 2, pad: [0, -0.03 * scale, 0],
                propPoint: [-0.03 * scale, -0.04 * scale, Float($0) * 0.02 * scale],
                palmBendDirection: [1, 0, 0], maximumAngles: [0.6, 1.6]))
        }
    }

    private func grip(_ body: SkeletalBody, anchors: [Grip.DigitAnchor]) throws -> Grip {
        try XCTUnwrap(Grip(body: body, palmLandmark: 100, propPalmPoint: .zero,
            propPalmOrientationXYZW: [0, 0, 0, 1], digits: anchors, palmToleranceMetres: 0.0005,
            padToleranceMetres: 0.0005, wristToleranceRadians: 0.001, acquireTicks: 3, releaseTicks: 3))
    }

    private func frame(id: UInt64 = 4, offset: Float = 0, rotation: Float = 0) throws -> Grip.PropFrame {
        try XCTUnwrap(Grip.PropFrame(id: id, position: [0.15, 0.55, offset],
            orientationXYZW: simd_quatf(angle: rotation, axis: [0, 1, 0]).vector))
    }

    // One three-joint finger on a rotated bind and one two-joint thumb.
    // The last joint is deliberately out of order and its ID differs from its index.
    private func mixedHand(scale: Float, limit: Float = 0.6, locked: Bool = false,
                           limitMiddle: Bool = false) throws -> SkeletalBody {
        let original = try body(scale: scale)
        // Re-normalizing the stored rotation moves the locked joint off axis.
        let rotation: SIMD4<Float> = locked ? [0, 0.1534, 0, 0.9881] : simd_quatf(angle: 0.43, axis: [0, 1, 0]).vector
        let tip = try XCTUnwrap(Skeleton.Transform(translation: [0, -0.018 * scale, 0], rotationXYZW: rotation))
        let joints = original.skeleton.joints + [Skeleton.Joint(id: 42, parentIndex: 5, restLocal: tip)]
        let skeleton = try XCTUnwrap(Skeleton(id: original.skeleton.id + 100, joints: joints, maximumJoints: 10))
        let hinge = try XCTUnwrap(SkeletalBody.JointLimit(jointID: 42, localAxis: [0, 0, 1],
            twistRadians: locked ? .zero : [-limit, 0.1], maximumSwingRadians: locked ? 0 : 0.001))
        var limits = [hinge]
        if limitMiddle {
            limits.append(try XCTUnwrap(SkeletalBody.JointLimit(jointID: 5, localAxis: [0, 0, 1],
                twistRadians: [-1.6, 1.6], maximumSwingRadians: 0.001)))
        }
        return try XCTUnwrap(SkeletalBody(version: 1, skeletonID: skeleton.id, skeleton: skeleton,
            source: .authored, kilograms: 1, segments: [.init(jointID: 0, kilograms: 1, localCenter: .zero)],
            landmarks: original.landmarks, jointLimits: limits))
    }

    private func finger(_ scale: Float) throws -> Grip.DigitAnchor {
        try XCTUnwrap(Grip.DigitAnchor(distal: 9, pad: [0, -0.012 * scale, 0],
            propPoint: V(-0.024, -0.052, 0.002) * scale, palmBendDirection: [1, 0, 0],
            maximumAngles: [0.6, 1.6], tipBend: XCTUnwrap(Grip.TipBend(axis: [0, 0, 1], radians: -0.38))))
    }

    func testTrackVisiblePadThroughTheLastJoint() throws {
        for scale: Float in [0.95, 1.05] {
            let hand = try mixedHand(scale: scale)
            let base = hand.skeleton.restPose
            let tip = try finger(scale)
            let thumb = try anchors(scale: scale)[1]
            var controller = try grip(hand, anchors: [tip, thumb])
            var reversed = try grip(hand, anchors: [thumb, tip])
            XCTAssertTrue(controller.begin(targetID: 4))
            XCTAssertTrue(reversed.begin(targetID: 4))
            let bind = simd_quatf(vector: base.locals[9].rotationXYZW)
            for t in 0...11 {
                let prop = try frame(offset: Float(t) / 250, rotation: Float(t) / 30)
                let target = t == 8 ? nil : prop
                let step = try XCTUnwrap(controller.advance(tick: UInt64(t), base: base, target: target,
                                                            armBendDirection: [0, 0, 1]))
                let other = try XCTUnwrap(reversed.advance(tick: UInt64(t), base: base, target: target,
                                                          armBendDirection: [0, 0, 1]))
                XCTAssertEqual(step.pose.locals, other.pose.locals)
                XCTAssertEqual(step.errors, other.errors)
                XCTAssertEqual(step.pose.locals[8], base.locals[8])
                XCTAssertEqual(step.pose.locals[9].translation, base.locals[9].translation)
                let turn = bind.inverse * simd_quatf(vector: step.pose.locals[9].rotationXYZW)
                let f = Float(min(3, t + 1, max(0, 10 - t))) / 3
                XCTAssertEqual(2 * atan2(turn.imag.z, turn.real), -0.38 * f * f * (3 - 2 * f), accuracy: 1e-5)
                if t >= 8 {
                    XCTAssertNil(step.targetID)
                    XCTAssertNil(step.errors)
                    XCTAssertEqual(step.phase, t < 10 ? .releasing : .idle)
                    if t >= 10 { XCTAssertEqual(step.pose.locals, base.locals) }
                    continue
                }
                XCTAssertEqual(step.phase, t < 2 ? .acquiring : .held)
                let errors = try XCTUnwrap(step.errors)
                let globals = try XCTUnwrap(hand.skeleton.globalMatrices(for: step.pose))
                var worst = 0.0
                for digit in [tip, thumb] {
                    let actual = globals[digit.distal] * SIMD4(digit.pad, 1)
                    let goal = prop.position + simd_quatf(vector: prop.orientationXYZW).act(digit.propPoint)
                    let residual = simd_distance(SIMD3<Double>(V(actual.x, actual.y, actual.z)), SIMD3<Double>(goal))
                    worst = max(worst, residual)
                }
                XCTAssertEqual(errors.maximumPadMetres, worst, accuracy: 1e-7)
                if t >= 2 { XCTAssertLessThan(worst, 0.0005) }
            }
            XCTAssertTrue(controller.begin(targetID: 5))
        }
    }

    private func straightFinger() throws -> Grip.DigitAnchor {
        let bend = try XCTUnwrap(Grip.TipBend(axis: [0, 0, 1], radians: 0))
        return try XCTUnwrap(Grip.DigitAnchor(distal: 9, pad: [0, -0.012, 0],
            propPoint: [-0.03, -0.04, 0], palmBendDirection: [1, 0, 0],
            maximumAngles: [0.6, 1.6], tipBend: bend))
    }

    func testLockedTipPreservesTheExactRestTransform() throws {
        let hand = try mixedHand(scale: 1, locked: true)
        let base = hand.skeleton.restPose
        var controller = try grip(hand, anchors: [straightFinger()])
        XCTAssertTrue(controller.begin(targetID: 4))
        for (i, expected) in [Grip.Phase.acquiring, .acquiring, .held, .held, .releasing, .releasing, .idle].enumerated() {
            let result = try XCTUnwrap(controller.advance(tick: UInt64(i), base: base, target: i < 4 ? frame() : nil,
                                                         armBendDirection: [0, 0, 1]))
            XCTAssertEqual(result.phase, expected)
            XCTAssertEqual(result.pose.locals[9], base.locals[9])
        }
    }

    func testLockedTipSurvivesEquivalentSignAcrossAcquireAndRelease() throws {
        let hand = try mixedHand(scale: 1, locked: true)
        let rest = hand.skeleton.restPose
        var locals = rest.locals
        locals[9] = try XCTUnwrap(Skeleton.Transform(translation: locals[9].translation,
                                                     rotationXYZW: [0, -0.1534, 0, -0.9881]))
        XCTAssertEqual(locals[9].rotationXYZW, -rest.locals[9].rotationXYZW)
        let live = try XCTUnwrap(hand.skeleton.pose(localTransforms: locals))
        XCTAssertNotNil(hand.sample(live))
        let binding = try straightFinger()
        let prop = try frame()
        for start in [live, rest] {
            var controller = try XCTUnwrap(Grip(body: hand, palmLandmark: 100, propPalmPoint: .zero,
                propPalmOrientationXYZW: [0, 0, 0, 1], digits: [binding], palmToleranceMetres: 0.0005,
                padToleranceMetres: 0.0005, wristToleranceRadians: 0.001, acquireTicks: 2, releaseTicks: 2))
            XCTAssertTrue(controller.begin(targetID: prop.id))
            for (tick, phase) in [Grip.Phase.acquiring, .held, .releasing, .idle].enumerated() {
                let result = try XCTUnwrap(controller.advance(tick: UInt64(tick), base: tick < 2 ? start : live,
                    target: tick < 2 ? prop : nil, armBendDirection: [0, 0, 1]))
                XCTAssertEqual(result.phase, phase)
                XCTAssertNotEqual(result.releaseReason, .invalidBlend)
                XCTAssertNotNil(hand.sample(result.pose))
                if tick == 3 { XCTAssertEqual(result.pose.locals, live.locals) }
            }
        }
    }

    func testMiddleLimitRejectsOutOfRangeShortestArcDuringAcquisitionAndRelease() throws {
        let hand = try mixedHand(scale: 1, locked: true, limitMiddle: true)
        let rest = hand.skeleton.restPose
        var locals = rest.locals
        locals[5] = try XCTUnwrap(Skeleton.Transform(translation: locals[5].translation,
            rotationXYZW: simd_quatf(angle: 1.59, axis: [0, 0, 1]).vector))
        let flexed = try XCTUnwrap(hand.skeleton.pose(localTransforms: locals))
        XCTAssertNotNil(hand.sample(flexed))
        var controller = try grip(hand, anchors: [straightFinger()])
        func advance(_ tick: UInt64, _ base: Skeleton.Pose, _ target: Grip.PropFrame?) throws -> Grip.Sample {
            try XCTUnwrap(controller.advance(tick: tick, base: base, target: target, armBendDirection: [0, 0, 1]))
        }
        let prop = try frame()
        XCTAssertTrue(controller.begin(targetID: 4))
        let failed = try advance(0, flexed, prop)
        XCTAssertEqual(failed.releaseReason, .invalidBlend)
        XCTAssertNil(failed.targetID)
        XCTAssertEqual(failed.pose.locals, flexed.locals)
        XCTAssertTrue(controller.begin(targetID: 4))
        _ = try advance(1, rest, prop)
        _ = try advance(2, rest, prop)
        let held = try advance(3, rest, prop)
        XCTAssertEqual(held.phase, .held)
        let midpoint = try XCTUnwrap(hand.skeleton.blendedPose(from: flexed, to: held.pose, weight: 0.5))
        XCTAssertNil(hand.sample(midpoint))
        let released = try advance(4, flexed, nil)
        XCTAssertEqual(released.phase, .idle)
        XCTAssertNil(released.targetID)
        XCTAssertEqual(released.releaseReason, .invalidBlend)
        XCTAssertEqual(released.pose.locals, flexed.locals)
    }

    func testRejectMalformedTipAndDuplicateRoot() throws {
        for axis: V in [.zero, [0, 0, 2], [.nan, 0, 1], [.infinity, 0, 1]] {
            XCTAssertNil(Grip.TipBend(axis: axis, radians: 0))
        }
        for angle: Float in [.nan, .infinity, -.infinity, (.pi/2).nextUp, (-.pi/2).nextDown] {
            XCTAssertNil(Grip.TipBend(axis: [0, 0, 1], radians: angle))
        }
        let hand = try mixedHand(scale: 1)
        let tip = try finger(1)
        let first = try anchors(scale: 1)[0]
        func accepts(_ bindings: [Grip.DigitAnchor]) -> Bool {
            Grip(body: hand, palmLandmark: 100, propPalmPoint: .zero,
                 propPalmOrientationXYZW: [0, 0, 0, 1], digits: bindings, palmToleranceMetres: 0.001,
                 padToleranceMetres: 0.001, wristToleranceRadians: 0.01, acquireTicks: 2, releaseTicks: 2) != nil
        }
        func anchor(_ index: Int, _ pad: V, _ bend: Grip.TipBend?) throws -> Grip.DigitAnchor {
            try XCTUnwrap(Grip.DigitAnchor(distal: index, pad: pad, propPoint: tip.propPoint,
                palmBendDirection: tip.palmBendDirection, maximumAngles: tip.maximumAngles, tipBend: bend))
        }
        let flat = try XCTUnwrap(Grip.TipBend(axis: [0, 0, 1], radians: 0))
        XCTAssertTrue(try accepts([anchor(9, tip.pad, flat)]))
        XCTAssertFalse(try accepts([anchor(9, tip.pad, nil)]))
        XCTAssertFalse(try accepts([anchor(5, tip.pad, flat)]))
        XCTAssertFalse(try accepts([anchor(Int.max, tip.pad, flat)]))
        XCTAssertFalse(try accepts([anchor(9, [0, 0.018, 0], flat)]))
        XCTAssertFalse(accepts([first, tip]))
        XCTAssertFalse(accepts([tip, first]))
        XCTAssertFalse(accepts([tip, tip]))
    }

    func testTipLimitAndChangedLengthReleaseInsteadOfAttaching() throws {
        for changedLength in [false, true] {
            let hand = try mixedHand(scale: 1, limit: changedLength ? 0.6 : 0.15)
            let original = hand.skeleton.restPose
            var controller = try grip(hand, anchors: [finger(1)])
            XCTAssertTrue(controller.begin(targetID: 4))
            var locals = original.locals
            if changedLength {
                // A two-millimetre change already invalidates the limited
                // body. It must not consume tick zero or the pending grip.
                let rotation = locals[9].rotationXYZW
                locals[9] = try XCTUnwrap(Skeleton.Transform(translation: [0, -0.02, 0], rotationXYZW: rotation))
                let invalid = try XCTUnwrap(hand.skeleton.pose(localTransforms: locals))
                XCTAssertNil(hand.sample(invalid))
                XCTAssertNil(controller.advance(tick: 0, base: invalid, target: try frame(),
                                                armBendDirection: [0, 0, 1]))
                XCTAssertEqual(controller.phase, .acquiring)
                // The body admits one ULP of drift. An authored rigid link
                // must still have its exact length for the digit solve.
                let y = original.locals[9].translation.y.nextUp
                locals[9] = try XCTUnwrap(Skeleton.Transform(translation: [0, y, 0], rotationXYZW: rotation))
            }
            let base = try XCTUnwrap(hand.skeleton.pose(localTransforms: locals))
            XCTAssertNotNil(hand.sample(base))
            let sample = try XCTUnwrap(controller.advance(tick: 0, base: base, target: frame(),
                                                         armBendDirection: [0, 0, 1]))
            XCTAssertEqual(sample.phase, .idle)
            XCTAssertEqual(sample.pose.locals, base.locals)
            XCTAssertNil(sample.targetID)
            XCTAssertNil(sample.errors)
            XCTAssertEqual(sample.releaseReason, .infeasibleContact)
            XCTAssertTrue(controller.begin(targetID: 4))
        }
    }

    func testMovingPropMaintainsAuthoredContactsOnTwoHandSizes() throws {
        for scale: Float in [0.95, 1.05] {
            let body = try body(scale: scale)
            let anchors = try anchors(scale: scale)
            var controller = try grip(body, anchors: anchors)
            XCTAssertTrue(controller.begin(targetID: 4))
            XCTAssertFalse(controller.begin(targetID: 5))
            for tick in 0...24 {
                var locals = body.skeleton.restPose.locals
                locals[8] = try XCTUnwrap(Skeleton.Transform(translation: [0.15, 0.1, 0],
                    rotationXYZW: simd_quatf(angle: Float(tick) / 40, axis: [0, 0, 1]).vector))
                let base = try XCTUnwrap(body.skeleton.pose(localTransforms: locals))
                let prop = try frame(offset: Float(tick) / 200, rotation: Float(tick) / 80)
                let sample = try XCTUnwrap(controller.advance(tick: UInt64(tick), base: base, target: prop,
                                                               armBendDirection: [0, 0, 1]))
                XCTAssertEqual(sample.targetID, 4)
                XCTAssertEqual(sample.phase, tick < 2 ? .acquiring : .held)
                XCTAssertEqual(sample.pose.locals[8], base.locals[8])
                XCTAssertEqual(sample.pose.locals[0], base.locals[0])
                XCTAssertNotNil(sample.errors)
                if tick >= 2 {
                    let error = try XCTUnwrap(sample.errors)
                    XCTAssertLessThanOrEqual(error.palmMetres, 0.0005)
                    XCTAssertLessThanOrEqual(error.maximumPadMetres, 0.0005)
                    XCTAssertLessThanOrEqual(error.wristRadians, 0.001)
                    // Independent skeletal-space endpoint measurement.
                    let globals = try XCTUnwrap(body.skeleton.globalMatrices(for: sample.pose))
                    for anchor in anchors {
                        let value = globals[anchor.distal] * SIMD4(anchor.pad, 1)
                        let expected = prop.position + simd_quatf(vector: prop.orientationXYZW).act(anchor.propPoint)
                        XCTAssertLessThan(simd_distance(V(value.x, value.y, value.z), expected), 0.0005)
                    }
                }
            }
        }
    }

    func testInterruptedReachUnloadAndWrongIdentityClearBindingWithoutReattachment() throws {
        let body = try body(scale: 1.05)
        let base = body.skeleton.restPose
        let anchors = try anchors(scale: 1.05)
        for failure in [0, 1, 2] {
            var controller = try grip(body, anchors: anchors)
            XCTAssertTrue(controller.begin(targetID: 4))
            _ = try XCTUnwrap(controller.advance(tick: 0, base: base, target: frame(),
                                                 armBendDirection: [0, 0, 1]))
            let unavailable: Grip.PropFrame?
            if failure == 0 { unavailable = nil }
            else if failure == 1 { unavailable = try frame(id: 5) }
            else { unavailable = try frame(offset: 2) }
            let first = try XCTUnwrap(controller.advance(tick: 1, base: base, target: unavailable,
                                                         armBendDirection: [0, 0, 1]))
            XCTAssertEqual(first.phase, .releasing)
            XCTAssertNil(first.targetID)
            XCTAssertNil(first.errors)
            XCTAssertEqual(first.releaseReason, failure == 2 ? .infeasibleContact : .targetUnavailable)
            XCTAssertFalse(controller.begin(targetID: 5))
            // Returning the old object cannot reset release or silently reattach.
            let second = try XCTUnwrap(controller.advance(tick: 2, base: base, target: frame(),
                                                          armBendDirection: [0, 0, 1]))
            XCTAssertEqual(second.phase, .releasing)
            XCTAssertNil(second.targetID)
            let last = try XCTUnwrap(controller.advance(tick: 3, base: base, target: frame(),
                                                        armBendDirection: [0, 0, 1]))
            XCTAssertEqual(last.phase, .idle)
            XCTAssertEqual(last.pose.locals, base.locals)
            XCTAssertNil(last.targetID)
            let idle = try XCTUnwrap(controller.advance(tick: 4, base: base, target: frame(),
                                                        armBendDirection: [0, 0, 1]))
            XCTAssertEqual(idle.phase, .idle)
            XCTAssertTrue(controller.begin(targetID: 5))
            XCTAssertEqual(controller.advance(tick: 5, base: base, target: try frame(id: 5),
                                               armBendDirection: [0, 0, 1])?.targetID, 5)
        }
    }

    func testMalformedBindingAndTickRefusalsLeaveValidStateAvailable() throws {
        let body = try body(scale: 0.95)
        let base = body.skeleton.restPose
        let anchors = try anchors(scale: 0.95)
        XCTAssertNil(Grip.PropFrame(id: 4, position: [.nan, 0, 0], orientationXYZW: [0, 0, 0, 1]))
        XCTAssertNil(Grip.PropFrame(id: 4, position: .zero, orientationXYZW: .zero))
        XCTAssertNil(Grip.DigitAnchor(distal: 5, pad: .zero, propPoint: .zero,
                                      palmBendDirection: [1, 0, 0], maximumAngles: [1, 1]))
        XCTAssertNil(Grip(body: body, palmLandmark: 100, propPalmPoint: .zero,
            propPalmOrientationXYZW: [0, 0, 0, 1], digits: [anchors[0], anchors[0]],
            palmToleranceMetres: 0.001, padToleranceMetres: 0.001, wristToleranceRadians: 0.001,
            acquireTicks: 1, releaseTicks: 1))
        var controller = try grip(body, anchors: anchors)
        XCTAssertTrue(controller.begin(targetID: 4))
        XCTAssertNotNil(controller.advance(tick: 0, base: base, target: try frame(),
                                           armBendDirection: [0, 0, 1]))
        let foreign = try self.body(scale: 1.05).skeleton.restPose
        XCTAssertNil(controller.advance(tick: 1, base: foreign, target: try frame(),
                                        armBendDirection: [0, 0, 1]))
        XCTAssertNil(controller.advance(tick: 1, base: base, target: try frame(),
                                        armBendDirection: [.infinity, 0, 1]))
        XCTAssertNil(controller.advance(tick: 2, base: base, target: try frame(),
                                        armBendDirection: [0, 0, 1]))
        XCTAssertEqual(controller.phase, .acquiring)
        XCTAssertNotNil(controller.advance(tick: 1, base: base, target: try frame(),
                                           armBendDirection: [0, 0, 1]))
        XCTAssertEqual(controller.advance(tick: 2, base: base, target: try frame(),
                                           armBendDirection: [0, 0, 1])?.phase, .held)
    }
}
