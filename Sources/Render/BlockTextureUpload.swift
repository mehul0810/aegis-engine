import Metal

/// Setup-only upload of contiguous, tightly packed mip levels, largest first.
/// Supports shared-memory devices and block-aligned levels through 4×4.
/// The caller owns the source bytes, the returned texture and its residency.
/// Keep the last valid texture on rejection. This API neither decodes files
/// nor verifies that the two cooked representations depict the same image.
public enum BlockTextureUpload {
    public enum Map: Sendable {
        case colorSRGB       // BC1 or sRGB RGBA8
        case normalXY        // BC5 or RGBA8, read linear RG and reconstruct positive Z
        case scalar          // BC4 or RGBA8, read linear R

        fileprivate var compressedFormat: MTLPixelFormat {
            switch self {
            case .colorSRGB: .bc1_rgba_srgb
            case .normalXY: .bc5_rgUnorm
            case .scalar: .bc4_rUnorm
            }
        }
    }

    /// Require a valid RGBA8 baseline. Supplying no blocks selects that path.
    /// Invalid sizes reject the entire request before Metal allocation. If BC
    /// is unavailable or cannot allocate, try the baseline within the same
    /// logical upload budget. Inspect pixelFormat to see which path was used.
    public static func make(device: any MTLDevice, map: Map, width: Int, height: Int,
                            levels: Int, rgba: [UInt8], blocks: [UInt8]?,
                            maximumUploadBytes: Int) -> (any MTLTexture)? {
        guard device.hasUnifiedMemory, maximumUploadBytes > 0,
              (4...1024).contains(width), (4...1024).contains(height),
              (1...9).contains(levels) else { return nil }
        let blockBytes = map == .normalXY ? 16 : 8
        var pixels = 0
        for level in 0..<levels {
            let w = width >> level, h = height >> level
            guard w >= 4, h >= 4, w.isMultiple(of: 4), h.isMultiple(of: 4) else { return nil }
            pixels += w * h
        }
        guard rgba.count == pixels * 4 else { return nil }
        if let blocks, blocks.count != pixels / 16 * blockBytes { return nil }

        func upload(_ bytes: [UInt8], compressed: Bool) -> (any MTLTexture)? {
            guard bytes.count <= maximumUploadBytes else { return nil }
            let baseline: MTLPixelFormat = map == .colorSRGB ? .rgba8Unorm_srgb : .rgba8Unorm
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: compressed ? map.compressedFormat : baseline,
                width: width, height: height, mipmapped: levels > 1)
            descriptor.mipmapLevelCount = levels
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            bytes.withUnsafeBytes { raw in
                var offset = 0
                for level in 0..<levels {
                    let w = width >> level, h = height >> level
                    let stride = compressed ? w / 4 * blockBytes : w * 4
                    texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: level,
                                    withBytes: raw.baseAddress!.advanced(by: offset), bytesPerRow: stride)
                    offset += stride * (compressed ? h / 4 : h)
                }
            }
            return texture
        }
        if let blocks, device.supportsBCTextureCompression,
           let texture = upload(blocks, compressed: true) { return texture }
        return upload(rgba, compressed: false)
    }
}
