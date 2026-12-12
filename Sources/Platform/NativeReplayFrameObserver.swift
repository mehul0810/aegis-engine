import CryptoKit
import Foundation
import Metal
import QuartzCore

/// One opt-in sample of direct SDR replay, where scene color and output share one surface.
/// Keep only the staging buffer, never the drawable or its command, until session closeout.
final class NativeReplayFrameObserver: @unchecked Sendable {
    private struct Pending {
        let frame: NativeFrameDiagnosticCollector.FrameIdentity
        let width: Int
        let height: Int
        let stride: Int
        let buffer: any MTLBuffer
        let hostTime: CFTimeInterval
        let reading: PresentationResourceSamples.Reading
    }

    let routeFrameID: UInt64
    private let lock = NSLock()
    private var attempted = false
    private var pending: Pending?

    init(routeFrameID: UInt64) { self.routeFrameID = routeFrameID }

    /// Called during admitted GPU handler installation on the exact command being observed.
    func stage(frame: NativeFrameDiagnosticCollector.FrameIdentity, output: any MTLTexture,
               command: any MTLCommandBuffer) {
        guard frame.routeFrameID == routeFrameID else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !attempted else {
            pending = nil
            return
        }
        attempted = true
        guard output.pixelFormat == .bgra8Unorm_srgb, output.textureType == .type2D,
              output.sampleCount == 1, !output.isFramebufferOnly, output.storageMode != .memoryless,
              output.device === command.device, command.status == .notEnqueued, command.retainedReferences,
              (1...3840).contains(output.width), (1...2160).contains(output.height) else { return }
        let stride = (output.width * 4 + 255) & ~255
        let length = stride * output.height
        guard let buffer = command.device.makeBuffer(length: length, options: .storageModeShared),
              let blit = command.makeBlitCommandEncoder() else { return }
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: output.width, height: output.height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: length)
        blit.endEncoding()
        let reading = PresentationResourceSamples.Reading(device: command.device)
        pending = Pending(frame: frame, width: output.width, height: output.height, stride: stride,
                          buffer: buffer, hostTime: CACurrentMediaTime(), reading: reading)
    }

    /// Only consume the buffer after the existing bridge recorded GPU success and CPU commit settled.
    func finish(collector: NativeFrameDiagnosticCollector, routeStart: CFTimeInterval)
        -> NativeFrameDiagnosticCaptureSession.FrameResources? {
        let sample: Pending? = lock.withLock {
            defer { pending = nil }
            return pending
        }
        guard let sample, let process = sample.reading.processBytes, process > 0, sample.reading.metalBytes >= 0,
              collector.acceptsReplayReadback(for: sample.frame, sampledAt: sample.hostTime,
                                               elapsed: sample.hostTime - routeStart) else { return nil }
        let thermal: String
        switch sample.reading.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: return nil
        }
        // Decode BGRA to tightly packed RGBA in-place, excluding alignment padding.
        var hash = SHA256()
        for y in 0..<sample.height {
            let row = UnsafeMutableRawBufferPointer(start: sample.buffer.contents().advanced(by: y * sample.stride),
                                                    count: sample.width * 4)
            for x in 0..<sample.width {
                let blue = row[4 * x]
                row[4 * x] = row[4 * x + 2]
                row[4 * x + 2] = blue
            }
            hash.update(bufferPointer: UnsafeRawBufferPointer(row))
        }
        let pixels = NativeFrameDiagnosticCollector.FixedPixelSample(
            frame: sample.frame, width: sample.width, height: sample.height,
            sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
        guard collector.recordFixedPixelPair(internalSample: pixels, outputSample: pixels) else { return nil }
        return .init(frameID: sample.frame.frameID, routeFrameID: sample.frame.routeFrameID,
                     elapsedSeconds: sample.hostTime - routeStart, processBytes: process,
                     metalBytes: sample.reading.metalBytes, thermalState: thermal)
    }
}
