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
        XCTAssertEqual(String(decoding: bytes.prefix(8), as: UTF8.self), "AEGRPL01")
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

    func testLegacyKeyboardV1TraceStillDecodesAndReplays() throws {
        let bytes = try XCTUnwrap(Data(base64Encoded:
            "QUVHUlBMMDEBAQEBAQEBAQEBAQEBAQEBAQEBAQICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICADwAAAADAAIAAAAAAAAAKgAAAAEABwEAAAADAAcAyiZYfSyoS1DyGF5Pd9aE82jeGS9NcnvR5x1vUM7aDEE="))
        let decoded = try ReplayInputBundle(data: bytes, expectedEngineID: engine, expectedAssetID: assets)
        XCTAssertEqual(decoded.encoded(), bytes)
        XCTAssertEqual(decoded.events, [.init(tick: 1, key: 7, down: true),
                                        .init(tick: 3, key: 7, down: false)])

        var input = ActionInput(bindings: try ActionInput<String>.Bindings([.init(.key(7), to: "move")]))
        var cursor = ReplayInputBundle.Cursor(decoded)
        var snapshots: [ActionInput<String>.Snapshot] = []
        while let snapshot = try cursor.advance(&input) { snapshots.append(snapshot) }
        XCTAssertEqual(snapshots.map(\.values), [["move": 1], ["move": 1], [:]])
        XCTAssertEqual(snapshots.map(\.edges), [[.pressed("move")], [], [.released("move")]])
    }

    func testMixedKeyboardAndControllerEventsPreserveSameTickOrder() throws {
        enum Action: Hashable, Sendable { case movement, horizontal }
        typealias Input = ActionInput<Action>
        let events: [ReplayInputBundle.InputEvent] = [
            .controllerConnection(tick: 1, device: 2, connected: true),
            .key(tick: 1, key: 7, down: true),
            .controllerButton(tick: 1, device: 2, code: 4, down: true),
            .key(tick: 1, key: 7, down: false),
            .controllerButton(tick: 1, device: 2, code: 4, down: false),
            .controllerAxis(tick: 1, device: 2, code: 0, value: -0.75),
            .controllerConnection(tick: 2, device: 2, connected: false)
        ]
        let bundle = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 2,
                                           seed: 8, inputEvents: events)
        let bytes = bundle.encoded()
        XCTAssertEqual(String(decoding: bytes.prefix(8), as: UTF8.self), "AEGRPL02")
        let decoded = try ReplayInputBundle(data: bytes, expectedEngineID: engine, expectedAssetID: assets)
        XCTAssertEqual(decoded.inputEvents, events)
        XCTAssertEqual(decoded.events, [.init(tick: 1, key: 7, down: true),
                                        .init(tick: 1, key: 7, down: false)])

        let bindings = try Input.Bindings([
            .init(.key(7), to: .movement),
            .init(.controllerButton(device: 2, code: 4), to: .movement),
            .init(.controllerAxis(device: 2, code: 0), to: .horizontal)
        ])
        func replay() throws -> [Input.Snapshot] {
            var input = Input(bindings: bindings)
            var cursor = ReplayInputBundle.Cursor(decoded)
            var result: [Input.Snapshot] = []
            while let snapshot = try cursor.advance(&input) { result.append(snapshot) }
            return result
        }
        let snapshots = try replay()
        XCTAssertEqual(snapshots, try replay())
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(snapshots[0].values, [.horizontal: -0.75])
        XCTAssertEqual(snapshots[0].edges, [.pressed(.movement), .released(.movement), .pressed(.horizontal)])
        XCTAssertEqual(snapshots[1].values, [:])
        XCTAssertEqual(snapshots[1].edges, [.released(.horizontal)])
    }

    func testVersionTwoRejectsInvalidControllerRecordsAndOrdering() throws {
        func reseal(_ data: Data) -> Data {
            var result = data
            let checksum = Array(SHA256.hash(data: result.dropLast(32)))
            result.replaceSubrange((result.count - 32)..<result.count,
                                   with: checksum)
            return result
        }
        func decodeFails(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try ReplayInputBundle(data: data, expectedEngineID: engine,
                                                       expectedAssetID: assets), file: file, line: line)
        }

        let button = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 1,
            seed: 0, inputEvents: [.controllerButton(tick: 1, device: 0, code: 1, down: true)]).encoded()
        var unknownKind = button
        unknownKind[80] = 255
        decodeFails(reseal(unknownKind))
        var invalidButtonFlag = button
        invalidButtonFlag[84] = 2
        decodeFails(reseal(invalidButtonFlag))

        let connection = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 1,
            seed: 0, inputEvents: [.controllerConnection(tick: 1, device: 0, connected: true)]).encoded()
        var invalidConnectionFlag = connection
        invalidConnectionFlag[82] = 2
        decodeFails(reseal(invalidConnectionFlag))

        let axis = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60, tickCount: 1,
            seed: 0, inputEvents: [.controllerAxis(tick: 1, device: 0, code: 2, value: 0.5)]).encoded()
        for invalid in [Float.nan, .infinity, 1.25] {
            var malformed = axis
            let bits = invalid.bitPattern.bigEndian
            withUnsafeBytes(of: bits) { malformed.replaceSubrange(84..<88, with: $0) }
            decodeFails(reseal(malformed))
        }
        var truncatedPayload = Data(axis.dropLast(33))
        truncatedPayload.append(contentsOf: SHA256.hash(data: truncatedPayload))
        decodeFails(truncatedPayload)
        decodeFails(axis + Data([0]))

        for invalid in [Float.nan, .infinity, -.infinity, -1.01, 1.01] {
            XCTAssertThrowsError(try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60,
                tickCount: 1, seed: 0,
                inputEvents: [.controllerAxis(tick: 1, device: 0, code: 0, value: invalid)])) {
                XCTAssertEqual($0 as? ReplayInputBundle.Failure, .malformed)
            }
        }
        XCTAssertThrowsError(try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60,
            tickCount: 2, seed: 0, inputEvents: [
                .controllerConnection(tick: 2, device: 0, connected: true),
                .key(tick: 1, key: 1, down: true)
            ])) {
            XCTAssertEqual($0 as? ReplayInputBundle.Failure, .malformed)
        }
        XCTAssertThrowsError(try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 60,
            tickCount: 1, seed: 0, inputEvents: Array(repeating:
                .controllerConnection(tick: 1, device: 0, connected: true), count: 257))) {
            XCTAssertEqual($0 as? ReplayInputBundle.Failure, .bounds)
        }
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

    func testVersionTwoMaximumEncodedSizeIsBounded() throws {
        let events = (0..<ReplayInputBundle.maximumEvents).map { index in
            ReplayInputBundle.InputEvent.controllerAxis(tick: UInt32(index / 256 + 1),
                device: 0, code: UInt16(index), value: 1)
        }
        let bundle = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 240,
                                           tickCount: ReplayInputBundle.maximumTicks, seed: .max,
                                           inputEvents: events)
        let data = bundle.encoded()
        XCTAssertEqual(data.count, ReplayInputBundle.maximumEncodedBytes)
        XCTAssertEqual(try ReplayInputBundle(data: data, expectedEngineID: engine,
                                             expectedAssetID: assets).inputEvents, events)
        XCTAssertThrowsError(try ReplayInputBundle(data: data + Data([0]),
                                                   expectedEngineID: engine, expectedAssetID: assets))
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
