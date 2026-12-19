import AegisCore
import CryptoKit
import Foundation
import XCTest

final class ReplayInputBundleTests: XCTestCase {
    private let engine = [UInt8](repeating: 1, count: 20)
    private let assets = [UInt8](repeating: 2, count: 32)

    func testRoundTripFeedsExistingInputAndRestartRepeats() throws {
        let original = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 3,
            seed: 42, events: [.init(tick: 1, key: 7, down: true), .init(tick: 3, key: 7, down: false)])
        let bytes = original.encoded()
        let decoded = try ReplayInputBundle(data: bytes, expectedEngineID: engine, expectedAssetID: assets)
        XCTAssertEqual(decoded.encoded(), bytes)
        XCTAssertEqual(decoded.seed, 42)
        func run() throws -> [ActionInput<String>.Snapshot] {
            var input = ActionInput(bindings: try .init([.init(.key(7), to: "move")]))
            var cursor = ReplayInputBundle.Cursor(decoded)
            var results: [ActionInput<String>.Snapshot] = []
            while let next = try cursor.advance(&input) { results.append(next) }
            return results
        }
        let results = try run()
        XCTAssertEqual(results, try run())
        XCTAssertEqual(results.map(\.values), [["move": 1], ["move": 1], [:]])
        XCTAssertEqual(results[0].edges, [.pressed("move")])
        XCTAssertEqual(results[2].edges, [.released("move")])
    }

    func testMalformedIncompatibleAndBoundsFailBeforeReplay() throws {
        let bundle = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 2,
                                           seed: 0, events: [.init(tick: 1, key: 5, down: true)])
        let data = bundle.encoded()
        XCTAssertThrowsError(try ReplayInputBundle(data: data, expectedEngineID: assets, expectedAssetID: assets)) {
            XCTAssertEqual($0 as? ReplayInputBundle.Failure, .incompatible)
        }
        for invalid in [Data(data.dropLast()), data + Data([0]), Data(repeating: 0, count: 2)] {
            XCTAssertThrowsError(try ReplayInputBundle(data: invalid, expectedEngineID: engine, expectedAssetID: assets))
        }
        var badFlag = data; badFlag[76 + 6] = 2
        let checksum = Array(SHA256.hash(data: badFlag.dropLast(32)))
        badFlag.replaceSubrange((badFlag.count - 32)..<badFlag.count, with: checksum)
        XCTAssertThrowsError(try ReplayInputBundle(data: badFlag, expectedEngineID: engine, expectedAssetID: assets))
        XCTAssertThrowsError(try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 2,
            seed: 0, events: [.init(tick: 2, key: 1, down: true), .init(tick: 1, key: 1, down: false)]))
        XCTAssertThrowsError(try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 1,
            seed: 0, events: Array(repeating: .init(tick: 1, key: 1, down: true), count: 257)))
        XCTAssertNoThrow(try ReplayInputBundle(data: data, expectedEngineID: engine, expectedAssetID: assets))
    }

    func testMaximumSizeAndCorruptionRejection() throws {
        let events = (0..<ReplayInputBundle.maximumEvents).map { index in
            ReplayInputBundle.Event(tick: UInt32(index / 256 + 1), key: UInt16(index), down: true)
        }
        let original = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 240,
                                             tickCount: ReplayInputBundle.maximumTicks, seed: .max, events: events)
        let data = original.encoded()
        XCTAssertEqual(data.count, 57_452)
        XCTAssertEqual(try ReplayInputBundle(data: data, expectedEngineID: engine, expectedAssetID: assets).events, events)
        XCTAssertThrowsError(try ReplayInputBundle(data: data + Data([0]), expectedEngineID: engine, expectedAssetID: assets))
        var changed = data
        changed[changed.count - 33] = 0
        XCTAssertThrowsError(try ReplayInputBundle(data: changed, expectedEngineID: engine, expectedAssetID: assets))
    }

    func testSameTickTapPreservesOrderAndRateBounds() throws {
        let bundle = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 1, tickCount: 1,
            seed: 0, events: [.init(tick: 1, key: 7, down: true), .init(tick: 1, key: 7, down: false)])
        var cursor = ReplayInputBundle.Cursor(try ReplayInputBundle(data: bundle.encoded(),
            expectedEngineID: engine, expectedAssetID: assets))
        var input = ActionInput(bindings: try .init([.init(.key(7), to: "move")]))
        let snapshot = try XCTUnwrap(cursor.advance(&input))
        XCTAssertEqual(snapshot.edges, [.pressed("move"), .released("move")])
        XCTAssertTrue(snapshot.values.isEmpty)
        XCTAssertNil(try cursor.advance(&input))
        for rate: UInt16 in [0, 241] {
            XCTAssertThrowsError(try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: rate,
                                                       tickCount: 1, seed: 0, events: []))
        }
    }
}
