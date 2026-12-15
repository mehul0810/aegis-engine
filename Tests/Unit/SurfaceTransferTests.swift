import AegisCore
import XCTest

final class SurfaceTransferTests: XCTestCase {
    func testTransferHasFiniteMemoryAndRejectsBadSamples() {
        var surface = SurfaceTransfer()
        surface.touch(at: .zero, heading: 0, wetness: 1)
        XCTAssertTrue(surface.marks.isEmpty)
        XCTAssertFalse(surface.touch(at: [.nan, 0], heading: 0, wetness: 0))
        XCTAssertFalse(surface.advance(seconds: -.infinity))
        surface.advance(seconds: 2)
        surface.touch(at: [1, 0], heading: 0, wetness: 0)
        XCTAssertEqual(surface.marks.first?.strength, 0.5)
        for i in 2...11 { surface.touch(at: [Float(i), 0], heading: 0, wetness: 0) }
        XCTAssertEqual(surface.marks.count, 8)
        XCTAssertEqual(surface.marks.first?.center.x, 4)
        surface.advance(seconds: 80)
        XCTAssertTrue(surface.marks.isEmpty)
    }

    func testMovingSourceAndObstructedRecovery() throws {
        func path(_ x: Float, _ obstruction: Float) -> DirectSoundPath? {
            DirectSoundPath(offsetMeters: [x,0,0], listenerRight: [1,0,0], obstruction: obstruction)
        }
        XCTAssertNil(path(.nan, 0))
        XCTAssertNil(path(1, 2))
        let dry = try XCTUnwrap(path(1,0)), wall = try XCTUnwrap(path(-1,1))
        XCTAssertEqual(wall.cutoffHz, 1000)
        var f = DirectSoundPath.Filter()
        let block = [Float](repeating: 1, count: 256)
        let right = try XCTUnwrap(f.render(block, path: dry, sampleRate: 48000))
        XCTAssertEqual(right[255].y, 1, accuracy: 0.0001)
        XCTAssertEqual(right[255].x, 0)
        var reference = f
        XCTAssertNil(f.render([.nan], path: wall, sampleRate: 48000))
        XCTAssertNil(f.render(block, path: wall, sampleRate: 0))
        let left = try XCTUnwrap(f.render(block, path: wall, sampleRate: 48000))
        XCTAssertEqual(left, reference.render(block, path: wall, sampleRate: 48000))
        XCTAssertEqual(left[255].x, 0.2, accuracy: 0.0001)
        XCTAssertEqual(left[255].y, 0)
    }
}
