import AppKit
import CryptoKit
import Foundation
import Metal
import XCTest
@testable import AegisPlatform

/// Synthetic callback data exercises recording and interchange only.
@MainActor
final class NativePresentedSessionTests: XCTestCase {
    private let candidate = String(repeating: "a", count: 64)

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func pilot(_ root: URL) throws -> NativePresentedSession {
        try NativePresentedSession(directory: root, candidateSHA256: candidate,
                                   session: 1, framesPerLap: 2, pilot: true)
    }

    func testSyntheticPilotFeedsBoundEvaluatorWithOriginalTimestamps() throws {
        let root = try directory()
        let session = try NativePresentedSession(directory: root, candidateSHA256: candidate,
                                                 session: 1, framesPerLap: 5, pilot: true)
        let path = root.appendingPathComponent("trace.jsonl")
        var times = Data()
        for lap in 0..<97 {
            let stamps = (0..<5).map { 10.0 + Double(lap * 5 + $0) / 32 }
            for stamp in stamps {
                withUnsafeBytes(of: stamp.bitPattern.bigEndian) { times.append(contentsOf: $0) }
            }
            let done = try session.append(timestamps: stamps, residentBytes: UInt64(700 + lap), gpuBytes: 2000)
            XCTAssertEqual(done, lap == 96)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        }
        let summary = try session.finish()
        XCTAssertEqual(summary.laps, 97)
        XCTAssertEqual(summary.frames, 485)
        XCTAssertEqual(summary.seconds, 15.125)
        XCTAssertThrowsError(try session.finish())
        let profile = root.appendingPathComponent("limits.json")
        try Data(#"{"schemaVersion":1,"framesPerLap":5,"minimumFPS":30,"peakResidentBytes":1000,"growthBytes":96,"p99FrameMS":33.34}"#.utf8)
            .write(to: profile)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scripts/evaluate-presented-session.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-B", script.path, profile.path, path.path, "--seconds", "15",
                             "--maximum-rss", "1000", "--candidate-sha256", candidate, "--session", "1"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(report["promotion"] as? Bool, false)
        XCTAssertEqual(report["frames"] as? Int, summary.frames)
        XCTAssertEqual(report["fps"] as? Double, 32)
        XCTAssertEqual(report["growthBytes"] as? Int, 96)
        XCTAssertEqual(report["sampledPeakGPUBytes"] as? Int, 2000)
        XCTAssertEqual(report["candidateSHA256"] as? String, candidate)
        XCTAssertEqual(report["frameTimesSHA256"] as? String,
                       SHA256.hash(data: times).map { String(format: "%02x", $0) }.joined())
    }

    func testInvalidConfigurationCreatesNothing() throws {
        let root = try directory()
        for (digest, ordinal, count) in [(candidate.uppercased(), 1, 5), ("bad", 1, 5),
                                        (candidate, 0, 2), (candidate, 4, 2),
                                        (candidate, 1, 1), (candidate, 1, 1025)] {
            XCTAssertThrowsError(try NativePresentedSession(directory: root, candidateSHA256: digest,
                                                            session: ordinal, framesPerLap: count, pilot: false)) {
                XCTAssertEqual($0 as? NativePresentedSession.Failure, .configuration)
            }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testRejectedLapCancelsWholeTraceAndAllowsNewRun() throws {
        let root = try directory()
        let invalid: [([Double], UInt64?, Int)] = [
            ([3], 10, 1), ([3, 4, 5], 10, 1), ([2, 3], 10, 1), ([4, 3], 10, 1),
            ([0, 4], 10, 1), ([3, .nan], 10, 1), ([3, .infinity], 10, 1),
            ([3, 4], nil, 1), ([3, 4], 0, 1), ([3, 4], .max, 1), ([3, 4], 10, 0)
        ]
        for (stamps, rss, gpu) in invalid {
            let trace = try pilot(root)
            XCTAssertFalse(try trace.append(timestamps: [1, 2], residentBytes: 10, gpuBytes: 1))
            XCTAssertThrowsError(try trace.append(timestamps: stamps, residentBytes: rss, gpuBytes: gpu)) {
                XCTAssertEqual($0 as? NativePresentedSession.Failure, .invalidLap)
            }
            XCTAssertThrowsError(try trace.append(timestamps: [3, 16], residentBytes: 10, gpuBytes: 1))
            XCTAssertThrowsError(try trace.finish())
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
        let replacement = try pilot(root)
        try complete(replacement)
        XCTAssertEqual(try replacement.finish().frames, 4)
    }

    private func complete(_ trace: NativePresentedSession) throws {
        XCTAssertFalse(try trace.append(timestamps: [1, 2], residentBytes: 10, gpuBytes: 1))
        XCTAssertTrue(try trace.append(timestamps: [3, 16], residentBytes: 10, gpuBytes: 1))
    }

    func testIncompleteCancelledAndExcessLapsNeverPublish() throws {
        let root = try directory()
        let short = try pilot(root)
        XCTAssertFalse(try short.append(timestamps: [1, 16], residentBytes: 10, gpuBytes: 1))
        XCTAssertThrowsError(try short.finish()) {
            XCTAssertEqual($0 as? NativePresentedSession.Failure, .incomplete)
        }
        let cancelled = try pilot(root)
        try complete(cancelled)
        cancelled.cancel()
        XCTAssertThrowsError(try cancelled.finish())
        let late = try pilot(root)
        XCTAssertThrowsError(try late.append(timestamps: [1, 36.001], residentBytes: 10, gpuBytes: 1)) {
            XCTAssertEqual($0 as? NativePresentedSession.Failure, .limit)
        }
        let extra = try pilot(root)
        try complete(extra)
        XCTAssertThrowsError(try extra.append(timestamps: [17, 18], residentBytes: 10, gpuBytes: 1))
        XCTAssertThrowsError(try extra.finish())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testInterruptionBetweenLapsLatchesUntilNewSession() throws {
        let root = try directory()
        let window = NSObject()
        let center = NotificationCenter(), workspace = NotificationCenter()
        for (source, event, object) in [
            (center, NSWindow.didChangeOcclusionStateNotification, window as NSObject?),
            (center, NSWindow.didChangeScreenNotification, window),
            (center, NSApplication.didChangeScreenParametersNotification, nil),
            (workspace, NSWorkspace.willSleepNotification, nil),
            (workspace, NSWorkspace.sessionDidResignActiveNotification, nil)
        ] {
            let trace = try pilot(root)
            try trace.monitorInterruptions(in: window, center: center, workspace: workspace)
            XCTAssertFalse(try trace.append(timestamps: [1, 2], residentBytes: 1, gpuBytes: 1))
            source.post(name: event, object: object)
            source.post(name: event, object: object)
            XCTAssertThrowsError(try trace.append(timestamps: [3, 16], residentBytes: 1, gpuBytes: 1)) {
                XCTAssertEqual($0 as? NativePresentedSession.Failure, .interrupted)
            }
            XCTAssertThrowsError(try trace.finish())
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
        let replacement = try pilot(root)
        try replacement.monitorInterruptions(in: window, center: center, workspace: workspace)
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: NSObject())
        try complete(replacement)
        center.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(try replacement.finish().frames, 4)
    }

    func testSessionDurationAndFrameBounds() throws {
        for (ordinal, duration) in [(1, 1800.0), (2, 1800.0), (3, 7200.0)] {
            let root = try directory()
            let trace = try NativePresentedSession(directory: root, candidateSHA256: candidate,
                                                   session: ordinal, framesPerLap: 2, pilot: false)
            XCTAssertFalse(try trace.append(timestamps: [1, 2], residentBytes: 1, gpuBytes: 1))
            XCTAssertFalse(try trace.append(timestamps: [16, duration], residentBytes: 1, gpuBytes: 1))
            XCTAssertTrue(try trace.append(timestamps: [duration + 0.5, duration + 1], residentBytes: 1, gpuBytes: 1))
            XCTAssertEqual(try trace.finish().seconds, duration)
        }
        let root = try directory()
        let trace = try NativePresentedSession(directory: root, candidateSHA256: candidate,
                                               session: 1, framesPerLap: 1024, pilot: true)
        for lap in 0..<9 {
            let stamps = (0..<1024).map { 1.0 + Double(lap * 1024 + $0) / 1024 }
            if lap < 8 {
                XCTAssertFalse(try trace.append(timestamps: stamps, residentBytes: 1, gpuBytes: 1))
            } else {
                XCTAssertThrowsError(try trace.append(timestamps: stamps, residentBytes: 1, gpuBytes: 1)) {
                    XCTAssertEqual($0 as? NativePresentedSession.Failure, .limit)
                }
            }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testRefusesLinkedDirectoryAndRacingDestinationWithoutOverwrite() throws {
        let root = try directory()
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        XCTAssertThrowsError(try pilot(link))
        let trace = try pilot(root)
        try complete(trace)
        let path = root.appendingPathComponent("trace.jsonl")
        let original = Data("keep".utf8)
        try original.write(to: path)
        XCTAssertThrowsError(try trace.finish()) {
            XCTAssertEqual($0 as? NativePresentedSession.Failure, .destination)
        }
        XCTAssertThrowsError(try pilot(root))
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["alias", "trace.jsonl"])
    }

    func testDeviceCountersOnAllocatedMetalBufferWithoutPresentation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let buffer = try XCTUnwrap(device.makeBuffer(length: 4096, options: .storageModeShared))
        defer { withExtendedLifetime(buffer) {} }
        let root = try directory()
        let trace = try pilot(root)
        XCTAssertFalse(try trace.appendDrainedLap(timestamps: [1, 2], device: device))
        XCTAssertTrue(try trace.appendDrainedLap(timestamps: [3, 16], device: device))
        _ = try trace.finish()
        let bytes = try Data(contentsOf: root.appendingPathComponent("trace.jsonl"))
        let lap = try XCTUnwrap(bytes.split(separator: 10).last)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: lap) as? [String: Any])
        XCTAssertGreaterThan(try XCTUnwrap(fields["residentBytes"] as? Int), 0)
        XCTAssertGreaterThan(try XCTUnwrap(fields["gpuBytes"] as? Int), 0)
    }
}
