import AegisCore
import XCTest

final class WorldLocalFrameTests: XCTestCase {
    func testRenderAndQualifiedSectorUseSamePrecisionBudget() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 0, 0]))
        let point = try XCTUnwrap(WorldPosition(meters: [1e12 + 65536.00390625, 0, 0]))
        let strict = try XCTUnwrap(WorldPosition.LocalFrame(origin: origin, maximumAxisOffsetMeters: 70_000,
            maximumQuantizationErrorMeters: 0.001))
        let relaxed = try XCTUnwrap(WorldPosition.LocalFrame(origin: origin, maximumAxisOffsetMeters: 70_000,
            maximumQuantizationErrorMeters: 0.004))
        let pose = try XCTUnwrap(SceneRenderPose(position: point, orientation: .identity))
        typealias Window = WorldSectorWindow<Int, Int>
        var window = try XCTUnwrap(Window(maximumSectors: 1, maximumSectorBytes: 1, maximumResidentBytes: 1))
        let request = Window.Request(id: 1, origin: point, residentBytes: 1, generationID: 2)
        try window.reconcile([request]) { _ in 42 }
        XCTAssertNil(pose.localPosition(in: strict))
        XCTAssertNil(window.localOrigin(for: request, in: strict))
        let accepted = try XCTUnwrap(pose.localPosition(in: relaxed))
        XCTAssertEqual(window.localOrigin(for: request, in: relaxed), accepted)
        XCTAssertEqual(accepted.x, 65536)
    }

    func testPublishingLocalPositionChecksDoubleOriginAndRoundTrip() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e16, 0, -1e16]))
        let exact = try XCTUnwrap(WorldPosition.LocalFrame(origin: origin, maximumAxisOffsetMeters: 10,
            maximumQuantizationErrorMeters: 0))
        let accepted = try XCTUnwrap(exact.worldPosition(of: [2, 1, -2]))
        XCTAssertEqual(accepted.meters, [1e16 + 2, 1, -1e16 - 2])
        XCTAssertEqual(exact.localPosition(of: accepted), [2, 1, -2])
        XCTAssertNil(exact.worldPosition(of: [0.5, 0, 0]))
        XCTAssertNil(exact.worldPosition(of: [0, 0, -0.5]))
        XCTAssertNil(exact.worldPosition(of: [11, 0, 0]))
        XCTAssertNil(exact.worldPosition(of: [.nan, 0, 0]))
        XCTAssertNil(exact.worldPosition(of: [0, .infinity, 0]))
        let relaxed = try XCTUnwrap(WorldPosition.LocalFrame(origin: origin, maximumAxisOffsetMeters: 10,
            maximumQuantizationErrorMeters: 0.5))
        XCTAssertEqual(relaxed.worldPosition(of: [0.5, 0, 0]), origin)
        XCTAssertNil(relaxed.worldPosition(of: [0.75, 0, 0]))
        let overflow = try XCTUnwrap(WorldPosition(meters: [.greatestFiniteMagnitude, 0, 0]))
        let hugeOrigin = try XCTUnwrap(WorldPosition.LocalFrame(origin: overflow, maximumAxisOffsetMeters: 10,
            maximumQuantizationErrorMeters: 0))
        XCTAssertNil(hugeOrigin.worldPosition(of: [1, 0, 0]))
    }

    func testRebaseRetainsSubUlpLocalPositionAndRejectsOutOfBudget() throws {
        let a = try XCTUnwrap(WorldPosition(meters: [1e16, 0, 0]))
        let b = try XCTUnwrap(WorldPosition(meters: [1e16 + 2, 0, 0]))
        let old = try XCTUnwrap(WorldPosition.LocalFrame(origin: a, maximumAxisOffsetMeters: 10,
            maximumQuantizationErrorMeters: 0))
        let new = try XCTUnwrap(WorldPosition.LocalFrame(origin: b, maximumAxisOffsetMeters: 10,
            maximumQuantizationErrorMeters: 0))
        XCTAssertEqual(new.rebase([0.5, 1, 0], from: old), [-1.5, 1, 0])
        XCTAssertNil(new.rebase([-10, 0, 0], from: old))
        XCTAssertNil(new.rebase([.nan, 0, 0], from: old))
        XCTAssertNil(WorldPosition.LocalFrame(origin: b, maximumAxisOffsetMeters: 1,
            maximumQuantizationErrorMeters: -.infinity))
    }
}
