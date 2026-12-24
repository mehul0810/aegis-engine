import AegisMetal
import AppKit
import Darwin
import Foundation
import Metal
import os

/// Streaming writer for the bound session trace in ADR 0266. Use one private,
/// caller-owned directory per process. The host owns visibility, fresh frame
/// identity, GPU completion and presentation callbacks in submission order.
@MainActor
public final class NativePresentedSession {
    public enum Failure: Error, Equatable {
        case configuration, destination, invalidLap, interrupted, limit, incomplete, closed
    }

    public struct Summary: Encodable, Sendable {
        public let laps, frames: Int
        public let seconds: Double
    }

    private struct Header: Encodable {
        let schemaVersion = 1
        let candidateSHA256: String
        let session: Int
    }

    private struct Lap: Encodable {
        let lap: Int
        let timestamps: [Double]
        let residentBytes: UInt64
        let gpuBytes: Int
    }

    private let framesPerLap: Int
    private let seconds: Int
    private var output: StagedTrace?
    private var interruptions: Interruptions?
    private var bytes = 0
    private var first = 0.0
    private var previous = 0.0
    private var laps = 0
    private var complete: Bool { laps >= 2 && previous - first >= Double(seconds) }

    /// The pilot lasts 15 seconds. For release evidence, ordinals 1, 2 and 3
    /// require 1800, 1800 and 7200 seconds respectively. Use fresh processes.
    public init(directory: URL, candidateSHA256: String, session: Int,
                framesPerLap: Int, pilot: Bool) throws {
        guard candidateSHA256.utf8.count == 64,
              candidateSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (1...3).contains(session), (2...1024).contains(framesPerLap)
        else { throw Failure.configuration }
        self.framesPerLap = framesPerLap
        seconds = pilot ? 15 : (session == 3 ? 7200 : 1800)
        let trace = try StagedTrace(directory: directory)
        try write(Header(candidateSHA256: candidateSHA256, session: session), to: trace)
        output = trace
    }

    /// Arm after startup and before the first measured drawable. Even a brief
    /// interruption between two visible frames invalidates the observation.
    /// The host must still check visibility on each acquisition and callback.
    public func monitorInterruptions(in window: NSWindow) throws {
        try monitorInterruptions(in: window, center: .default, workspace: NSWorkspace.shared.notificationCenter)
    }

    func monitorInterruptions(in window: AnyObject, center: NotificationCenter, workspace: NotificationCenter) throws {
        guard output != nil else { throw Failure.closed }
        guard laps == 0 && interruptions == nil else {
            cancel()
            throw Failure.configuration
        }
        let watch = Interruptions()
        for event in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification,
                      NSWindow.didChangeBackingPropertiesNotification, NSWindow.willCloseNotification,
                      NSWindow.didMiniaturizeNotification] {
            watch.observe(center, event, object: window)
        }
        watch.observe(center, NSApplication.didChangeScreenParametersNotification)
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                      NSWorkspace.sessionDidResignActiveNotification] {
            watch.observe(workspace, event)
        }
        interruptions = watch
    }

    /// Call at a drained lap boundary after verifying every submitted frame.
    /// Supply raw positive presentedTime values, never reconstructed intervals.
    /// Returns true when the host must stop submitting and finish its checks.
    public func appendDrainedLap(timestamps: [Double], device: any MTLDevice) throws -> Bool {
        try append(timestamps: timestamps, residentBytes: MetalMemorySample.currentResidentBytes(),
                   gpuBytes: device.currentAllocatedSize)
    }

    func append(timestamps: [Double], residentBytes: UInt64?, gpuBytes: Int) throws -> Bool {
        guard let trace = output else { throw Failure.closed }
        // A rejected or partially written lap invalidates the entire run.
        output = nil
        defer { if output == nil || complete { interruptions = nil } }
        guard interruptions?.detected != true else { throw Failure.interrupted }
        guard !complete, timestamps.count == framesPerLap,
              let residentBytes, residentBytes > 0, residentBytes <= Int64.max, gpuBytes > 0
        else { throw Failure.invalidLap }
        guard (laps + 1) * framesPerLap <= (seconds + 20) * 240 else { throw Failure.limit }
        for time in timestamps {
            guard (1e-6...1e12).contains(time), time > previous else { throw Failure.invalidLap }
            if first == 0 { first = time }
            previous = time
        }
        guard previous - first <= Double(seconds + 20) else { throw Failure.limit }
        laps += 1
        try write(Lap(lap: laps, timestamps: timestamps, residentBytes: residentBytes,
                      gpuBytes: gpuBytes), to: trace)
        guard interruptions?.detected != true else { throw Failure.interrupted }
        output = trace
        return complete
    }

    /// Publish only after route validation and shutdown drain have succeeded.
    public func finish() throws -> Summary {
        guard let trace = output else { throw Failure.closed }
        cancel()
        guard complete else { throw Failure.incomplete }
        try trace.publish()
        return Summary(laps: laps, frames: laps * framesPerLap, seconds: previous - first)
    }

    public func cancel() {
        output = nil
        interruptions = nil
    }

    private func write(_ row: some Encodable, to trace: StagedTrace) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data = try encoder.encode(row)
        data.append(10)
        guard data.count <= 32768, bytes + data.count <= 96 * 1024 * 1024 else { throw Failure.limit }
        do { try trace.file.write(contentsOf: data) }
        catch { throw Failure.destination }
        bytes += data.count
    }

    private final class Interruptions {
        private let flag = OSAllocatedUnfairLock(initialState: false)
        private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
        var detected: Bool { flag.withLock { $0 } }

        func observe(_ center: NotificationCenter, _ name: Notification.Name, object: AnyObject? = nil) {
            let token = center.addObserver(forName: name, object: object, queue: nil) { [flag] _ in
                flag.withLock { $0 = true }
            }
            tokens.append((center, token))
        }

        deinit {
            for (center, token) in tokens { center.removeObserver(token) }
        }
    }

    private final class StagedTrace {
        let file: FileHandle
        private let root: Int32
        private let staging = ".aegis-session-\(UUID().uuidString)"
        private var published = false

        init(directory: URL) throws {
            guard directory.isFileURL, (directory.host ?? "").isEmpty, !directory.path.utf8.contains(0)
            else { throw Failure.destination }
            root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { throw Failure.destination }
            var info = stat()
            guard fstatat(root, "trace.jsonl", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                close(root)
                throw Failure.destination
            }
            let fd = openat(root, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                close(root)
                throw Failure.destination
            }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        func publish() throws {
            do { try file.close() }
            catch { throw Failure.destination }
            guard renameatx_np(root, staging, root, "trace.jsonl", UInt32(RENAME_EXCL)) == 0
            else { throw Failure.destination }
            published = true
        }

        deinit {
            if !published { unlinkat(root, staging, 0) }
            close(root)
        }
    }
}
