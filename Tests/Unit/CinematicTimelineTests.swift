import AegisCore
import XCTest

final class CinematicTimelineTests: XCTestCase {
    typealias Edit = CinematicTimeline
    let shots = [
        Edit.Shot(frames: 24000, camera: 4, animation: 1, audio: 2, dialogue: 3),
        Edit.Shot(frames: 24000, camera: 9)
    ]

    func testCutsInterruptAndOneShotDelivery() throws {
        var edit = try XCTUnwrap(Edit(sampleRate: 48000, shots: shots,
            markers: [.init(frame: 24000, id: 3), .init(frame: 48000, id: 7)]))
        for _ in 0..<2 {
            XCTAssertEqual(edit.sample?.shot, shots[0])
            XCTAssertTrue(try XCTUnwrap(edit.advance(to: 23999)).isEmpty)
            let held = try XCTUnwrap(edit.sample)
            XCTAssertEqual(held.localFrame, 23999)
            edit.paused = true
            XCTAssertNil(edit.advance(to: 24000))
            XCTAssertEqual(edit.sample, held)
            edit.interrupted = true
            XCTAssertNil(edit.sample)
            XCTAssertFalse(edit.seek(to: 0))
            edit.interrupted = false
            XCTAssertEqual(edit.sample, held)
            XCTAssertNil(edit.advance(to: 24000))
            edit.paused = false
            XCTAssertNil(edit.advance(to: 23998))
            XCTAssertNil(edit.advance(to: .max))
            XCTAssertFalse(edit.seek(to: 48001))
            XCTAssertEqual(edit.sample, held)
            XCTAssertEqual(edit.advance(to: 24000)?.map(\.id), [3])
            XCTAssertEqual(edit.sample?.shot, shots[1])
            XCTAssertEqual(edit.sample?.localFrame, 0)
            XCTAssertEqual(edit.advance(to: 24000)?.count, 0)
            XCTAssertTrue(edit.seek(to: 1))
            XCTAssertEqual(edit.advance(to: 48000)?.map(\.id), [7])
            XCTAssertNil(edit.sample)
            edit.restart()
        }
        XCTAssertTrue(edit.seek(to: 24000))
        XCTAssertEqual(edit.advance(to: 48000)?.map(\.id), [7])
        edit.restart()
        edit.skip()
        XCTAssertNil(edit.sample)
        XCTAssertTrue(edit.seek(to: 0))
        XCTAssertEqual(edit.advance(to: 48000)?.count, 0)
        edit.restart()
        XCTAssertEqual(edit.advance(to: 48000)?.map(\.id), [3,7])
    }

    func testBoundariesAndFullBurst() throws {
        let one = Edit.Shot(frames: 1, camera: 1)
        XCTAssertNil(Edit(sampleRate: 7999, shots: shots))
        XCTAssertNil(Edit(sampleRate: 8000, shots: []))
        XCTAssertNil(Edit(sampleRate: 8000, shots: [.init(frames: 0, camera: 1)]))
        XCTAssertNil(Edit(sampleRate: 8000, shots: [one, .init(frames: .max, camera: 1)]))
        XCTAssertNil(Edit(sampleRate: 8000, shots: [one, .init(frames: 4800000, camera: 1)]))
        XCTAssertNil(Edit(sampleRate: 8000, shots: Array(repeating: one, count: 257)))
        XCTAssertNil(Edit(sampleRate: 8000, shots: shots, markers: [.init(frame: 0, id: 1)]))
        XCTAssertNil(Edit(sampleRate: 8000, shots: shots, markers: [.init(frame: 48001, id: 1)]))
        XCTAssertNil(Edit(sampleRate: 8000, shots: shots, markers: [.init(frame: 1, id: 1), .init(frame: 2, id: 1)]))
        XCTAssertNil(Edit(sampleRate: 8000, shots: shots, markers: [.init(frame: 1, id: 1), .init(frame: 1, id: 2)]))
        let markers = (1...256).map { Edit.Marker(frame: UInt64($0), id: UInt32($0)) }
        XCTAssertNil(Edit(sampleRate: 8000, shots: shots, markers: markers + [.init(frame: 257, id: 257)]))
        var edit = try XCTUnwrap(Edit(sampleRate: 8000, shots: Array(repeating: one, count: 256), markers: markers))
        XCTAssertLessThanOrEqual(edit.logicalBytes, 65536)
        XCTAssertEqual(edit.advance(to: 256)?.map(\.id), Array(UInt32(1)...256))
    }
}
