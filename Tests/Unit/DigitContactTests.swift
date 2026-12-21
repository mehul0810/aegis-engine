import AegisCore
import simd
import XCTest

final class DigitContactTests: XCTestCase {
    typealias V = SIMD3<Float>
    typealias Contact = Skeleton.DigitContact

    private func rig(id: UInt64 = 17) throws -> Skeleton {
        let palm = try XCTUnwrap(Skeleton.Transform(translation: [1,2,3],
            rotationXYZW: simd_quatf(angle: 0.47, axis: V(0,1,0)).vector))
        var joints = [Skeleton.Joint(id: 0, parentIndex: nil, restLocal: palm)]
        for i in 0..<5 {
            let index = joints.count
            let base = try XCTUnwrap(Skeleton.Transform(translation: [0,0,Float(i)*0.02]))
            let middle = try XCTUnwrap(Skeleton.Transform(translation: [0,-0.04,0]))
            joints.append(.init(id: UInt32(index), parentIndex: 0, restLocal: base))
            joints.append(.init(id: UInt32(index+1), parentIndex: index, restLocal: middle))
        }
        return try XCTUnwrap(Skeleton(id: id, joints: joints, maximumJoints: 11))
    }

    private func request(_ i: Int, x: Float = -0.03, bend: Float = 1.6) throws -> Contact {
        try XCTUnwrap(Contact(distal: 2*i+2, pad: [0,-0.03,0], goal: [x,-0.04,Float(i)*0.02],
            bendDirection: [1,0,0], maximumAngles: [0.6,bend]))
    }

    func testFiveContactPadsUnderTurnedPalmAndRelease() throws {
        let hand = try rig()
        let targets = try (0..<5).map { try request($0) }
        let rest = hand.restPose
        let held = try XCTUnwrap(hand.fittingDigits(rest, palm: 0, contacts: targets, toleranceMetres: 0.00001))
        XCTAssertEqual(held.locals[0], rest.locals[0])
        let globals = try XCTUnwrap(hand.globalMatrices(for: held))
        for c in targets {
            let actual = globals[c.distal] * SIMD4(c.pad,1)
            let expected = globals[0] * SIMD4(c.goal,1)
            XCTAssertLessThan(simd_distance(actual, expected), 0.00001)
        }
        XCTAssertEqual(hand.fittingDigits(held, palm: 0, contacts: targets.reversed(), toleranceMetres: 0.00001)?.locals, held.locals)
        XCTAssertEqual(hand.blendedPose(from: held, to: rest, weight: 1)?.locals, rest.locals)
    }

    func testRejectsOverflowAbovePalmAndRecovers() throws {
        let rest = try XCTUnwrap(Skeleton.Transform())
        let link = try XCTUnwrap(Skeleton.Transform(translation: [0,-0.04,0]))
        let hand = try XCTUnwrap(Skeleton(id: 18, joints: [
            .init(id: 1, parentIndex: nil, restLocal: rest),
            .init(id: 2, parentIndex: 0, restLocal: rest),
            .init(id: 3, parentIndex: 1, restLocal: rest),
            .init(id: 4, parentIndex: 2, restLocal: link)
        ], maximumJoints: 4))
        let target = try XCTUnwrap(Contact(distal: 3, pad: [0,-0.03,0], goal: [-0.03,-0.04,0],
                                           bendDirection: [1,0,0], maximumAngles: [0.6,1.6]))
        let far = try XCTUnwrap(Skeleton.Transform(translation: [.greatestFiniteMagnitude,0,0]))
        let invalid = try XCTUnwrap(hand.pose(localTransforms: [far,far,rest,link]))
        XCTAssertNil(hand.globalMatrices(for: invalid))
        XCTAssertNil(hand.fittingDigits(invalid, palm: 1, contacts: [target], toleranceMetres: 0.001))
        XCTAssertNotNil(hand.fittingDigits(hand.restPose, palm: 1, contacts: [target], toleranceMetres: 0.001))
    }

    func testAtomicMissLimitsInvalidAnchorsAndRecovery() throws {
        let hand = try rig()
        let rest = hand.restPose
        let good = try request(0)
        for requests in [[], [good,good], [good,try request(1,x: -1)], [good,try request(5)],
                         [good,try request(1,bend: 1)], Array(repeating: good,count: 6)] {
            XCTAssertNil(hand.fittingDigits(rest, palm: 0, contacts: requests, toleranceMetres: 0.001))
        }
        for bad: Float in [-1,.infinity,.nan] {
            XCTAssertNil(hand.fittingDigits(rest, palm: 0, contacts: [good], toleranceMetres: bad))
            XCTAssertNil(Contact(distal: 2, pad: good.pad, goal: good.goal, bendDirection: [1,0,0], maximumAngles: [bad,1]))
        }
        XCTAssertNil(Contact(distal: 2, pad: .zero, goal: good.goal, bendDirection: [1,0,0], maximumAngles: [1,1]))
        XCTAssertNil(Contact(distal: 2, pad: good.pad, goal: [.nan,0,0], bendDirection: [1,0,0], maximumAngles: [1,1]))
        XCTAssertNil(hand.fittingDigits(rest, palm: 1, contacts: [good], toleranceMetres: 1))
        XCTAssertNil(hand.fittingDigits(try rig(id: 11).restPose, palm: 0, contacts: [good], toleranceMetres: 1))
        var scaled = rest.locals
        scaled[0] = try XCTUnwrap(Skeleton.Transform(scale: [1,2,1]))
        XCTAssertNil(hand.fittingDigits(try XCTUnwrap(hand.pose(localTransforms: scaled)), palm: 0,
                                       contacts: [good], toleranceMetres: 1))
        let recovered = try XCTUnwrap(hand.fittingDigits(rest, palm: 0, contacts: [good], toleranceMetres: 0.001))
        XCTAssertEqual(recovered.locals.dropFirst(3), rest.locals.dropFirst(3))
    }
}
