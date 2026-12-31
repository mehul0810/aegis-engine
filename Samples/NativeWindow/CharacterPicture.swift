import AppKit
import Metal

extension CharacterLabInspectorState {
    var canSaveUHD: Bool { scenario == .portrait && hero.model.detailed && session.count == 1 }

    // Freeze the same session and camera. No screen capture or window access.
    func picture() throws -> Data {
        try session.picture(tick: tick, yaw: yaw, light: light, portrait: camera == 1,
                            hand: camera == 2, detail: detail, smoothMotion: smoothMotion)
    }
}

extension CharacterLabSession {
    func picture(tick: Int = 0, yaw: Float = 0, light: CharacterLabLight = .studio,
                 portrait: Bool = true, hand: Bool = false, detail: CharacterLab.Detail? = nil,
                 smoothMotion: Bool = false) throws -> Data {
        let width = CharacterLab.width, height = CharacterLab.height
        let device = hero.renderer.device
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
            guard let image = device.makeTexture(descriptor: descriptor) else { throw Failure.invalidCapture }
            return image
        }
        let pass = MTLRenderPassDescriptor()
        let color = try target(.bgra8Unorm_srgb)
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float)
        pass.depthAttachment.clearDepth = 1
        let size = width * height * 4
        guard let buffer = device.makeBuffer(length: size, options: .storageModeShared) else { throw Failure.invalidCapture }
        // On a new renderer, a first detailed portrait and the identical
        // next pose can differ by one encoded level along thin hair. Put
        // the first actor on the same footing as the rest of a page. One
        // serial setup draw, no readback, new targets or simulation step.
        // Actual presentation and benchmark paths never pass through here.
        if scenario == .portrait && hero.design.extended && hero.submittedDraws == 0 {
            try draw(tick: tick, yaw: yaw, light: light, portrait: portrait, hand: hand,
                     detail: detail, smoothMotion: smoothMotion, pass: pass) { _ in }
        }
        try draw(tick: tick, yaw: yaw, light: light, portrait: portrait, hand: hand,
                 detail: detail, smoothMotion: smoothMotion, pass: pass) { frame in
            try frame.withBlitCommandEncoder {
                $0.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                        sourceSize: MTLSize(width: width, height: height, depth: 1), to: buffer,
                        destinationOffset: 0, destinationBytesPerRow: width*4, destinationBytesPerImage: size)
            }
        }
        return try Self.picturePNG(Data(bytes: buffer.contents(), count: size), width: width, height: height)
    }

    static func picturePNG(_ bytes: Data, width: Int, height: Int) throws -> Data {
        guard (1...4096).contains(width), (1...4096).contains(height), bytes.count == width * height * 4
        else { throw Failure.invalidCapture }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width*4, space: space,
                                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw Failure.invalidCapture }
        return png
    }
}
