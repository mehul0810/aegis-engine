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
