import AegisMetal
import CryptoKit
import Foundation
import ImageIO
import Metal
import QuartzCore

extension NativeFrameDiagnosticCaptureSession {
    /// Write these bytes unchanged to pixels/visual-samples/<id>.{internal,output}.png.
    public struct VisualSample: Sendable {
        public let id: String
        public let internalPNG: Data
        public let outputPNG: Data
    }

    // One host stages during open registrations. Only the winning finalizer
    // consumes the pairs after registration closes and callbacks have drained.
    final class SnapshotSamples {
        private var attempted = Set<Int>()
        private var pending: [(NativeFrameDiagnosticCollector.RenderReceipt, AdaptiveSceneResolution.Sample)] = []

        @MainActor
        func stage(_ receipt: NativeFrameDiagnosticCollector.RenderReceipt, width: Int,
                   resolution: AdaptiveSceneResolution, frame: SceneSnapshotFrame) {
            guard attempted.count < NativeFrameDiagnosticCollector.AdaptiveCapturePolicy.maximumVisualSamples,
                  attempted.insert(width).inserted, let pair = resolution.sample(frame),
                  pair.internalImage.width == width else { return }
            pending.append((receipt, pair))
        }

        func finish(collector: NativeFrameDiagnosticCollector, routeStart: Double,
                    deadline: DispatchTime, drained: Bool) -> [VisualSample] {
            defer { pending.removeAll() }
            guard drained else { return [] }
            let cutoff = routeStart + NativeFrameDiagnosticCollector.measuredWindowEnd
                + NativeFrameDiagnosticCollector.AdaptiveCapturePolicy.maximumVisualSampleDrainSeconds
            func withinWindow() -> Bool { DispatchTime.now() < deadline && CACurrentMediaTime() <= cutoff }
            var samples = [VisualSample]()
            for (receipt, pair) in pending {
                guard withinWindow(), collector.canReadSnapshot(receipt) else { continue }
                let id = "snapshot-\(receipt.frame.frameID)"
                guard let input = autoreleasepool(invoking: { Self.encode(pair.internalImage, withinWindow) }),
                      let output = autoreleasepool(invoking: { Self.encode(pair.outputImage, withinWindow) }),
                      withinWindow(),
                      collector.recordPixelSample(for: receipt.frame, presentationToken: receipt.presentationToken,
                        sampleID: id, sampledAtSeconds: CACurrentMediaTime() - routeStart,
                        internalWidth: pair.internalImage.width, internalHeight: pair.internalImage.height,
                        outputWidth: pair.outputImage.width, outputHeight: pair.outputImage.height,
                        internalPixelSHA256: input.hash, outputPixelSHA256: output.hash) else { continue }
                samples.append(.init(id: id, internalPNG: input.png, outputPNG: output.png))
            }
            return samples
        }

        private static func encode(_ texture: any MTLTexture, _ withinWindow: () -> Bool) -> (png: Data, hash: String)? {
            let width = texture.width, height = texture.height
            guard withinWindow(), (1...3840).contains(width), (1...2160).contains(height),
                  texture.storageMode == .shared, texture.pixelFormat == .bgra8Unorm_srgb else { return nil }
            var pixels = Data(count: width * height * 4)
            pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                texture.getBytes(bytes.baseAddress!, bytesPerRow: width * 4,
                    from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                let p = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for i in stride(from: 0, to: bytes.count, by: 4) {
                    let blue = p[i]
                    p[i] = p[i + 2]
                    p[i + 2] = blue
                }
            }
            return encodeRGBA(pixels, width: width, height: height, withinWindow)
        }

        static func encodeRGBA(_ pixels: Data, width: Int, height: Int,
                               _ withinWindow: () -> Bool) -> (png: Data, hash: String)? {
            guard (1...3840).contains(width), (1...2160).contains(height),
                  pixels.count == width * height * 4 else { return nil }
            let png = NSMutableData()
            guard withinWindow(), let provider = CGDataProvider(data: pixels as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                      bytesPerRow: width * 4, space: space,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                  let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            guard withinWindow(), CGImageDestinationFinalize(destination), withinWindow(), png.length <= 64 << 20 else { return nil }
            return (png as Data, SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined())
        }
    }
}
