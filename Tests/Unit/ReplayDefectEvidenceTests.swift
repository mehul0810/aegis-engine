import AegisCore
import CryptoKit
import Foundation
import XCTest

final class ReplayDefectEvidenceTests: XCTestCase {
    private let engine = [UInt8](repeating: 1, count: 20)
    private let assets = [UInt8](repeating: 2, count: 32)
    private typealias Evidence = ReplayDefectEvidence

    private func session() throws -> ReplaySession {
        let input = try ReplayInputBundle(engineID: engine, assetID: assets, tickRate: 50, tickCount: 3,
                                           seed: 1, events: [])
        let timeline = try ReplayTimeline(input: input, maximumElapsedMicroseconds: 90_000,
                                          maximumSteps: 2, elapsedMicroseconds: [0,20_000,200_000])
        return try ReplaySession(timeline: timeline, checkpoints: (1...3).map {
            .init(tick: UInt32($0), subsystem: "walk", value: Int64($0))
        })
    }

    private func capture(frame: UInt32, value: UInt8 = 4,
                         mode: ReplayDefectEvidence.CaptureMode = .headlessReadback) throws -> Evidence.Capture {
        let region = try XCTUnwrap(Evidence.Region(outputWidth: 8, outputHeight: 8, x: 2, y: 2, width: 1, height: 2))
        return try XCTUnwrap(Evidence.Capture(frame: frame, scope: 1, mode: mode, format: .rgba8Linear,
                                              region: region, pixels: Data(repeating: value, count: 8)))
    }

    func testRoundTripAndFirstDivergenceAcrossChannels() throws {
        let session = try session()
        let frames = [try capture(frame: 1), try capture(frame: 3)]
        let events: [Evidence.Trace] = [
            .init(frame: 1, tick: 0, ordinal: 0, subsystem: 1, code: 1, phase: .presentation),
            .init(frame: 2, tick: 1, ordinal: 0, subsystem: 2, code: 2, phase: .simulation),
            .init(frame: 3, tick: 2, ordinal: 0, subsystem: 3, code: 3, phase: .simulation)
        ]
        let record = try Evidence(session: session, captures: frames, traces: events)
        let bytes = try record.encoded()
        let decoded = try Evidence(data: bytes, expectedEngineID: engine, expectedAssetID: assets)
        XCTAssertEqual(try decoded.encoded(), bytes)
        XCTAssertEqual(try decoded.compare(actualCheckpoints: session.checkpoints, actualCaptures: frames,
                                           actualTraces: events).status, "matched")

        var changed = session.checkpoints
        changed[2] = .init(tick: 3, subsystem: "walk", value: -987654321)
        let image = try decoded.compare(actualCheckpoints: changed,
            actualCaptures: [capture(frame: 1, value: 5),frames[1]], actualTraces: events)
        XCTAssertEqual(image.first?.family, .image)
        XCTAssertEqual(image.first?.frame, 1)
        XCTAssertEqual(image.first?.tick, 0)
        XCTAssertEqual(image.first?.numericScope, 1)

        let trace = try decoded.compare(actualCheckpoints: changed, actualCaptures: frames,
                                        actualTraces: [events[0],events[2]])
        XCTAssertEqual(trace.first?.family, .trace)
        XCTAssertEqual(trace.first?.kind, .missing)
        XCTAssertEqual(trace.first?.tick, 1)
        XCTAssertEqual(trace.first?.numericScope, 2)
        let state = try decoded.compare(actualCheckpoints: changed, actualCaptures: frames, actualTraces: events)
        XCTAssertEqual(state.first?.family, .state)
        XCTAssertEqual(state.first?.tick, 3)
        XCTAssertEqual(state.first?.frame, 3)
        XCTAssertEqual(state.first?.stateSubsystem, "walk")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(state), as: UTF8.self).contains("987654321"))

        let incompatible = try decoded.compare(actualCheckpoints: session.checkpoints,
            actualCaptures: [capture(frame: 1, mode: .displayedReadback),frames[1]], actualTraces: events)
        XCTAssertEqual(incompatible.first?.kind, .incompatible)
    }

    func testMalformedAndBoundedInputs() throws {
        let session = try session()
        let frame = try capture(frame: 2)
        XCTAssertNil(Evidence.Region(outputWidth: 8, outputHeight: 8, x: 8, y: 0, width: 1, height: 1))
        XCTAssertNil(Evidence.Region(outputWidth: 1024, outputHeight: 1024, x: 0, y: 0, width: 1024, height: 1024))
        XCTAssertNil(Evidence.Capture(frame: 2, scope: 1, mode: .headlessReadback,
                                     format: .rgba8Linear, region: frame.region, pixels: Data()))
        XCTAssertThrowsError(try Evidence(session: session, captures: [frame,frame], traces: []))
        XCTAssertThrowsError(try Evidence(session: session, captures: [capture(frame: 4)], traces: []))
        XCTAssertThrowsError(try Evidence(session: session, captures: [], traces: []))
        XCTAssertThrowsError(try Evidence(session: session, captures: [], traces: [
            .init(frame: 1, tick: 0, ordinal: 0, subsystem: 1, code: 1, phase: .simulation)]))
        XCTAssertThrowsError(try Evidence(session: session, captures: [], traces: [
            .init(frame: 2, tick: 1, ordinal: 1, subsystem: 1, code: 1, phase: .simulation)]))
        let record = try Evidence(session: session, captures: [frame], traces: [])
        let bytes = try record.encoded()
        XCTAssertThrowsError(try Evidence(data: Data(bytes.dropLast()), expectedEngineID: engine, expectedAssetID: assets))
        XCTAssertThrowsError(try Evidence(data: bytes, expectedEngineID: assets, expectedAssetID: assets))
        var altered = Data(bytes.dropLast(32))
        altered.append(0) // valid checksum cannot disguise trailing metadata
        altered.append(contentsOf: SHA256.hash(data: altered))
        XCTAssertThrowsError(try Evidence(data: altered, expectedEngineID: engine, expectedAssetID: assets))
    }

    func testRecordingAdmissionFailureAndRetry() throws {
        let session = try session()
        let region = try capture(frame: 1).region
        func request(_ frame: UInt32, _ scope: UInt16 = 1) -> Evidence.CaptureRequest {
            .init(frame: frame, scope: scope, mode: .headlessReadback, format: .rgba8Linear, region: region)
        }
        let schedule = [request(1), request(2), request(3)]
        var calls = [UInt32]()
        let pixels = Data(repeating: 4, count: 8)
        func read(_ item: Evidence.CaptureRequest) -> Data? {
            calls.append(item.frame)
            return pixels
        }
        XCTAssertNil(try Evidence.record(enabled: false, session: session, requests: schedule,
                                         traces: [], readback: read))
        for invalid in [[request(0)], [request(1, 0)], [request(2), request(1)],
                        [request(1), request(1)], [request(1), request(4)]] {
            XCTAssertThrowsError(try Evidence.record(enabled: true, session: session, requests: invalid,
                                                      traces: [], readback: read))
        }
        let atLimit = (1...Evidence.maximumCaptures).map { request(1, UInt16($0)) }
        XCTAssertThrowsError(try Evidence.record(enabled: true, session: session,
                                                  requests: atLimit + [request(2)], traces: [], readback: read)) {
            XCTAssertEqual($0 as? Evidence.Failure, .bounds)
        }
        let bad = Evidence.Trace(frame: 1, tick: 0, ordinal: 1, subsystem: 1, code: 1, phase: .presentation)
        XCTAssertThrowsError(try Evidence.record(enabled: true, session: session, requests: schedule,
                                                  traces: [bad], readback: read))
        XCTAssertTrue(calls.isEmpty)
        for failure in [nil, Data(), Data(count: 9)] {
            calls.removeAll()
            XCTAssertThrowsError(try Evidence.record(enabled: true, session: session, requests: schedule,
                                                      traces: []) { item in
                calls.append(item.frame)
                return item.frame == 2 ? failure : pixels
            }) { XCTAssertEqual($0 as? Evidence.RecordingFailure, .readback) }
            XCTAssertEqual(calls, [1, 2])
        }
        calls.removeAll()
        let maximum = try Evidence.record(enabled: true, session: session, requests: atLimit,
                                          traces: [], readback: read)
        XCTAssertEqual(maximum?.captures.count, Evidence.maximumCaptures)
        XCTAssertEqual(calls.count, Evidence.maximumCaptures)
        calls.removeAll()
        let retry = try XCTUnwrap(Evidence.record(enabled: true, session: session, requests: schedule,
                                                   traces: [], readback: read))
        XCTAssertEqual(calls, [1, 2, 3])
        let direct = try Evidence(session: session, captures: [capture(frame: 1), capture(frame: 2),
                                                              capture(frame: 3)], traces: [])
        XCTAssertEqual(try retry.encoded(), try direct.encoded())
    }

    func testRecordingAggregateBudgetAndCancellationBeforePartialReturn() throws {
        let session = try session()
        let region = try capture(frame: 1).region
        let requests = (1...3).map {
            Evidence.CaptureRequest(frame: UInt32($0), scope: 1, mode: .headlessReadback,
                                    format: .rgba8Linear, region: region)
        }
        var calls = 0
        let pixels = Data(repeating: 4, count: 8)
        XCTAssertThrowsError(try Evidence.record(enabled: true, session: session, requests: requests,
                                                  traces: [], maximumReadbackBytes: 23) { _ in
            calls += 1; return pixels
        }) { XCTAssertEqual($0 as? Evidence.RecordingFailure, .readbackBudget) }
        XCTAssertEqual(calls, 0)
        XCTAssertThrowsError(try Evidence.record(enabled: true, session: session, requests: requests,
                                                  traces: [], maximumReadbackBytes: 24,
                                                  cancelled: { calls >= 2 }) { _ in
            calls += 1; return pixels
        }) { XCTAssertEqual($0 as? Evidence.RecordingFailure, .cancelled) }
        XCTAssertEqual(calls, 2)
        calls = 0
        let result = try Evidence.record(enabled: true, session: session, requests: requests,
                                         traces: [], maximumReadbackBytes: 24) { _ in
            calls += 1; return pixels
        }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(result?.captures.count, 3)
    }
}
