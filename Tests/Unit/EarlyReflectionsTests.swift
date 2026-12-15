import AegisCore
import XCTest

final class EarlyReflectionsTests: XCTestCase {
    func testDelaysCrossChannelsAcrossBlocksAndReset() throws {
        var room = try XCTUnwrap(EarlyReflections(sampleRate: 8000, firstSeconds: 0.001, secondSeconds: 0.002))
        let quiet = [SIMD2<Float>](repeating: .zero, count: 8)
        _ = room.render(quiet, enclosure: 1)
        let dry = try XCTUnwrap(room.render([[1,0]], enclosure: 1))
        XCTAssertEqual(dry[0].x, 0.67, accuracy: 0.0001)
        XCTAssertNil(room.render([[.nan,0]], enclosure: 1))
        XCTAssertNil(room.render(quiet, enclosure: -1))
        XCTAssertEqual(room.render(quiet, enclosure: 1)?.last, [0,0.21])
        XCTAssertEqual(room.render(quiet, enclosure: 1)?.last, [0.12,0])
        _ = room.render([[1,1]], enclosure: 1)
        room.reset()
        XCTAssertEqual(room.render(quiet, enclosure: 1), quiet)
        XCTAssertEqual(room.render(quiet, enclosure: 1), quiet)
    }

    func testBoundsAndDryIdentity() throws {
        XCTAssertNil(EarlyReflections(sampleRate: 0, firstSeconds: 0.01, secondSeconds: 0.02))
        XCTAssertNil(EarlyReflections(sampleRate: 8000, firstSeconds: .nan, secondSeconds: 0.02))
        XCTAssertNil(EarlyReflections(sampleRate: 8000, firstSeconds: 0.01, secondSeconds: 0.010001))
        var room = try XCTUnwrap(EarlyReflections(sampleRate: 24000, firstSeconds: 0.01, secondSeconds: 0.02))
        let full = [SIMD2<Float>](repeating: [1,-1], count: 4096)
        XCTAssertNil(room.render(full + [.zero], enclosure: 0))
        XCTAssertEqual(room.render(full, enclosure: 0), full)
    }
}
