import AegisCore
import CryptoKit
import Foundation
import XCTest

final class ReplaySessionTests: XCTestCase {
    private let engine = [UInt8](repeating: 1, count: 20)
    private let assets = [UInt8](repeating: 2, count: 32)

    private func timeline(_ elapsed: [UInt32] = [0, 20_000, 200_000]) throws -> ReplayTimeline {
        let input = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 50, tickCount: 3,
            seed: 1, events: [.init(tick: 1, key: 1, down: true), .init(tick: 3, key: 1, down: false)])
        return try ReplayTimeline(input: input, maximumElapsedMicroseconds: 90_000,
                                  maximumSteps: 2, elapsedMicroseconds: elapsed)
    }

    private func simulate(_ timeline: ReplayTimeline) throws -> [ReplayStateCheckpoint] {
        var checkpoints: [ReplayStateCheckpoint] = []
        var value = Int64(timeline.input.seed)
        let bindings = try ActionInput<String>.Bindings([.init(.key(1), to: "walk")])
        try timeline.play(bindings: bindings) { tick, frame, snapshot in
            XCTAssertEqual(frame, tick == 1 ? 2 : 3)
            value += Int64(snapshot.values["walk"] ?? 0)
            checkpoints.append(.init(tick: tick, subsystem: "player", value: value))
        }
        return checkpoints
    }

    func testLegacyInputWithZeroStepAndOverload() throws {
        let source = try timeline()
        XCTAssertEqual(source.frames.map(\.lastTick), [0, 1, 3])
        XCTAssertEqual(source.frames[2].clampDroppedSeconds, 0.11, accuracy: 1e-9)
        XCTAssertEqual(source.frames[2].stepDroppedSeconds, 0.04, accuracy: 1e-9)
        let expected = try simulate(source)
        XCTAssertEqual(expected.map(\.value), [2, 3, 3])
        let bytes = try ReplaySession(timeline: source, checkpoints: expected).encoded()
        let session = try ReplaySession(data: bytes, expectedEngineID: engine, expectedAssetID: assets)
        XCTAssertEqual(try session.encoded(), bytes)
        XCTAssertEqual(try session.compare(actual: simulate(session.timeline)).status, "matched")
        var actual = expected
        actual[1] = .init(tick: 2, subsystem: "player", value: -123456)
        let result = try session.compare(actual: actual)
        XCTAssertEqual(result.first?.tick, 2)
        XCTAssertEqual(result.frame, 3)
        XCTAssertEqual(result.first?.kind, .stateChanged)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("123456"))
        XCTAssertEqual(try session.compare(actual: []).first?.kind, .missingFromActual)
        XCTAssertThrowsError(try session.compare(actual: actual.reversed()))
        XCTAssertThrowsError(try session.compare(actual: [.init(tick: 4, subsystem: "player", value: 0)]))
    }

    func testRoundTripAtBothArrayLimits() throws {
        let elapsed: [UInt32] = Array(repeating: 0, count: ReplayTimeline.maximumFrames - 2) + [20_000, 200_000]
        let source = try timeline(elapsed)
        let checkpoints = (0..<ReplayCheckpointComparator.maximumCheckpoints).map {
            ReplayStateCheckpoint(tick: 3, subsystem: String(format: "state.%05d", $0), value: Int64($0))
        }
        let bytes = try ReplaySession(timeline: source, checkpoints: checkpoints).encoded()
        let decoded = try ReplaySession(data: bytes, expectedEngineID: engine, expectedAssetID: assets)
        XCTAssertEqual(try decoded.encoded(), bytes)
    }

    func testArrayLimitsPrecedeElementDecoding() throws {
        let source = try timeline()
        let data = try ReplaySession(timeline: source, checkpoints: simulate(source)).encoded()
        let json = try JSONSerialization.jsonObject(with: data.dropFirst(8).dropLast(32))
        var payload = try XCTUnwrap(json as? [String: Any])
        for (key, limit) in [("frames", ReplayTimeline.maximumFrames),
                             ("checkpoints", ReplayCheckpointComparator.maximumCheckpoints)] {
            let original = payload[key]
            for count in [limit, limit + 1] {
                // Invalid first element distinguishes count rejection from element decoding.
                payload[key] = Array(repeating: NSNull(), count: count)
                var bytes = Data(data.prefix(8))
                bytes.append(try JSONSerialization.data(withJSONObject: payload))
                bytes.append(contentsOf: SHA256.hash(data: bytes))
                XCTAssertThrowsError(try ReplaySession(data: bytes, expectedEngineID: engine,
                                                       expectedAssetID: assets)) { error in
                    if count > limit {
                        XCTAssertEqual(error as? ReplayInputBundle.Failure, .bounds)
                    } else {
                        XCTAssertTrue(error is DecodingError)
                    }
                }
            }
            payload[key] = original
        }
        XCTAssertEqual(try ReplaySession(data: data, expectedEngineID: engine,
                                         expectedAssetID: assets).encoded(), data)
    }

    func testRejectsInvalidScheduleAndMissingTerminalState() throws {
        for schedule: [UInt32] in [[], [0], [200_000, 200_000], [10_000_001],
                                   Array(repeating: 0, count: ReplayTimeline.maximumFrames + 1)] {
            XCTAssertThrowsError(try timeline(schedule))
        }
        XCTAssertThrowsError(try ReplaySession(timeline: timeline(), checkpoints: []))
        XCTAssertThrowsError(try ReplaySession(timeline: timeline(), checkpoints: [
            .init(tick: 2, subsystem: "player", value: 3)]))
    }

    func testCorruptionIncompatibilityAndRecomputedInvalidDecisions() throws {
        let source = try timeline()
        let data = try ReplaySession(timeline: source, checkpoints: simulate(source)).encoded()
        func decode(_ bytes: Data) throws -> ReplaySession {
            try ReplaySession(data: bytes, expectedEngineID: engine, expectedAssetID: assets)
        }
        XCTAssertThrowsError(try decode(data.dropLast()))
        XCTAssertThrowsError(try decode(Data(count: ReplaySession.maximumEncodedBytes + 1)))
        XCTAssertThrowsError(try ReplaySession(data: data, expectedEngineID: engine, expectedAssetID: []))
        var changed = data
        changed[12] ^= 1
        XCTAssertThrowsError(try decode(changed))
        let text = String(decoding: data.dropLast(32), as: UTF8.self)
        for altered in [text.replacingOccurrences(of: #""lastTick":1"#, with: #""lastTick":2"#), text + " "] {
            XCTAssertNotEqual(altered, text)
            var forged = Data(altered.utf8)
            forged.append(contentsOf: SHA256.hash(data: forged))
            XCTAssertThrowsError(try decode(forged))
        }
        XCTAssertEqual(try decode(data).checkpoints.count, 3)
    }
}
