import CryptoKit
import Foundation
import Metal

/// A staging buffer is exclusively owned from blit encoding through the final hash update.
/// Both direct SDR observers use the same size limit, channel order and row-padding rules.
final class NativeReplayReadback: @unchecked Sendable {
    let width: Int
    let height: Int
    private let stride: Int
    private let buffer: any MTLBuffer
    var byteCount: Int { stride * height }

    init?(device: any MTLDevice, width: Int, height: Int) {
        guard (1...3840).contains(width), (1...2160).contains(height) else { return nil }
        let stride = (width * 4 + 255) & ~255
        guard let buffer = device.makeBuffer(length: stride * height, options: .storageModeShared) else { return nil }
        self.width = width
        self.height = height
        self.stride = stride
        self.buffer = buffer
    }

    func encode(output: any MTLTexture, command: any MTLCommandBuffer) -> Bool {
        guard output.width == width, output.height == height, buffer.device === command.device,
              output.pixelFormat == .bgra8Unorm_srgb, output.textureType == .type2D,
              output.sampleCount == 1, !output.isFramebufferOnly, output.storageMode != .memoryless,
              output.device === command.device, command.status == .notEnqueued, command.retainedReferences,
              let blit = command.makeBlitCommandEncoder() else { return false }
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: byteCount)
        blit.endEncoding()
        return true
    }

    /// Only after pixels(for:) converted the selected slot and before handing it back.
    func copyConvertedRGBA() -> Data {
        var pixels = Data(capacity: width * height * 4)
        for y in 0..<height {
            let source = buffer.contents().advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            pixels.append(source, count: width * 4)
        }
        return pixels
    }

    /// Decode BGRA in-place once after successful GPU completion, excluding alignment padding.
    func pixels(for frame: NativeFrameDiagnosticCollector.FrameIdentity) -> NativeFrameDiagnosticCollector.FixedPixelSample {
        var hash = SHA256()
        for y in 0..<height {
            let row = UnsafeMutableRawBufferPointer(start: buffer.contents().advanced(by: y * stride), count: width * 4)
            for x in 0..<width {
                let blue = row[4 * x]
                row[4 * x] = row[4 * x + 2]
                row[4 * x + 2] = blue
            }
            hash.update(bufferPointer: UnsafeRawBufferPointer(row))
        }
        return .init(frame: frame, width: width, height: height,
                     sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

/// One opt-in sample of direct SDR replay, where scene color and output share one surface.
/// Keep only the staging buffer, never the drawable or its command, until session closeout.
final class NativeReplayFrameObserver: @unchecked Sendable {
    private struct Pending {
        let resources: NativeReplayResourceReading
        let readback: NativeReplayReadback
    }

    let routeFrameID: UInt64
    private let lock = NSLock()
    private var attempted = false
    private var pending: Pending?

    init(routeFrameID: UInt64) { self.routeFrameID = routeFrameID }

    /// Called during admitted GPU handler installation on the exact command being observed.
    @discardableResult
    func stage(frame: NativeFrameDiagnosticCollector.FrameIdentity, output: any MTLTexture,
               command: any MTLCommandBuffer) -> NativeReplayResourceReading? {
        guard frame.routeFrameID == routeFrameID else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard !attempted else {
            pending = nil
            return nil
        }
        attempted = true
        guard let readback = NativeReplayReadback(device: command.device, width: output.width, height: output.height),
              readback.encode(output: output, command: command) else { return nil }
        let resources = NativeReplayResourceReading.sample(frame: frame, device: command.device)
        pending = Pending(resources: resources, readback: readback)
        return resources
    }

    /// Only consume the buffer after the existing bridge recorded GPU success and CPU commit settled.
    func finish(collector: NativeFrameDiagnosticCollector, routeStart: CFTimeInterval)
        -> NativeFrameDiagnosticCaptureSession.FrameResources? {
        let sample: Pending? = lock.withLock {
            defer { pending = nil }
            return pending
        }
        guard let sample, let resources = sample.resources.resolve(collector: collector, routeStart: routeStart,
                                                                    requiresNativeOutput: true)
        else { return nil }
        let pixels = sample.readback.pixels(for: sample.resources.frame)
        guard collector.recordFixedPixelPair(internalSample: pixels, outputSample: pixels) else { return nil }
        return resources
    }
}
