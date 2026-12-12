import Foundation
import Metal
import QuartzCore

/// Keep the resource clock and submission identity together until the GPU callbacks drain.
struct NativeReplayResourceReading {
    let frame: NativeFrameDiagnosticCollector.FrameIdentity
    let hostTime: CFTimeInterval
    let reading: PresentationResourceSamples.Reading

    static func sample(frame: NativeFrameDiagnosticCollector.FrameIdentity,
                       device: any MTLDevice) -> Self {
        let reading = PresentationResourceSamples.Reading(device: device)
        return Self(frame: frame, hostTime: CACurrentMediaTime(), reading: reading)
    }

    func resolve(collector: NativeFrameDiagnosticCollector, routeStart: CFTimeInterval,
                 requiresNativeOutput: Bool = false)
        -> NativeFrameDiagnosticCaptureSession.FrameResources? {
        let elapsed = hostTime - routeStart
        guard let process = reading.processBytes, process > 0, reading.metalBytes >= 0,
              collector.acceptsReplayObservation(for: frame, sampledAt: hostTime, elapsed: elapsed,
                                                  requiresNativeOutput: requiresNativeOutput) else { return nil }
        let thermal: String
        switch reading.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: return nil
        }
        return .init(frameID: frame.frameID, routeFrameID: frame.routeFrameID, elapsedSeconds: elapsed,
                     processBytes: process, metalBytes: reading.metalBytes, thermalState: thermal)
    }
}

/// Opt-in diagnostic. Sample at most once per route second, including the exact end boundary.
/// Never backfill after a stall. Check submission integrity and the report's time coverage rules.
final class NativeReplayResourceSeries: @unchecked Sendable {
    private typealias Collector = NativeFrameDiagnosticCollector
    private static let capacity = Int(Collector.measuredWindowEnd - Collector.measuredWindowStart) + 1
    private let lock = NSLock()
    private var readings: [NativeReplayResourceReading] = []
    private var lastSecond: Int?
    private var invalid = false

    init() { readings.reserveCapacity(Self.capacity) }

    func record(_ receipt: NativeFrameDiagnosticCollector.RenderReceipt,
                read: () -> NativeReplayResourceReading) {
        lock.lock()
        defer { lock.unlock() }
        let second = Int(receipt.elapsedSeconds)
        if second == lastSecond { return }
        guard !invalid, readings.count < Self.capacity,
              lastSecond.map({ second > $0 }) ?? true else {
            invalid = true
            return
        }
        let sample = read()
        guard sample.frame == receipt.frame else {
            invalid = true
            return
        }
        readings.append(sample)
        lastSecond = second
    }

    /// The session has closed registration. Validate against the settled CPU/GPU records before
    /// exposing any readings. Keep valid rows available for diagnosing an incomplete window.
    func finish(collector: NativeFrameDiagnosticCollector, routeStart: CFTimeInterval)
        -> NativeFrameDiagnosticCaptureSession.ResourceWindow {
        let (samples, failed) = lock.withLock { (readings, invalid) }
        let rows = samples.compactMap { $0.resolve(collector: collector, routeStart: routeStart) }
        let covered = !failed && rows.count == samples.count
            && Collector.coversMeasuredWindow(rows.map(\.elapsedSeconds))
            && zip(rows, rows.dropFirst()).allSatisfy { previous, current in
                previous.frameID < current.frameID && previous.routeFrameID < current.routeFrameID
                    && previous.elapsedSeconds < current.elapsedSeconds
                    && current.elapsedSeconds - previous.elapsedSeconds <= 2
            }
        return .init(rows: rows, covered: covered)
    }
}
