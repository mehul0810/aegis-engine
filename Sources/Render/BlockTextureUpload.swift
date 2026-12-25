import Metal

/// Setup-only upload of contiguous, tightly packed mip levels, largest first.
/// Supports shared-memory devices and block-aligned levels through 4×4 up to 4096×4096.
/// The caller owns the source bytes, the returned texture and its residency.
/// Keep the last valid texture on rejection. This API neither decodes files
/// nor verifies that the two cooked representations depict the same image.
public enum BlockTextureUpload {
    public static let maximumDimension = 4_096
    public static let maximumMipLevels = 13

    public enum Map: Sendable {
        case colorSRGB       // BC1 or sRGB RGBA8
        case normalXY        // BC5 or RGBA8, read linear RG and reconstruct positive Z
        case scalar          // BC4 or RGBA8, read linear R
        case colorBC7        // BC7 sRGB (16 bytes / 4×4 block) for high-quality PBR albedo/alpha
        case linearBC7       // BC7 linear (16 bytes / 4×4 block) for high-quality linear PBR maps
        case astc4x4SRGB     // ASTC 4×4 sRGB (16 bytes / 4×4 block), native on Apple Silicon
        case astc4x4Linear   // ASTC 4×4 linear (16 bytes / 4×4 block), native on Apple Silicon

        public var compressedFormat: MTLPixelFormat {
            switch self {
            case .colorSRGB: .bc1_rgba_srgb
            case .normalXY: .bc5_rgUnorm
            case .scalar: .bc4_rUnorm
            case .colorBC7: .bc7_rgbaUnorm_srgb
            case .linearBC7: .bc7_rgbaUnorm
            case .astc4x4SRGB: .astc_4x4_srgb
            case .astc4x4Linear: .astc_4x4_ldr
            }
        }

        public var blockByteCount: Int {
            switch self {
            case .colorSRGB, .scalar: 8
            case .normalXY, .colorBC7, .linearBC7, .astc4x4SRGB, .astc4x4Linear: 16
            }
        }

        public var isASTC: Bool {
            switch self {
            case .astc4x4SRGB, .astc4x4Linear: true
            default: false
            }
        }

        public var isSRGB: Bool {
            switch self {
            case .colorSRGB, .colorBC7, .astc4x4SRGB: true
            default: false
            }
        }

        /// Exact tightly packed byte count for a 4×4 block-compressed mip chain.
        public func compressedByteCount(width: Int, height: Int, levels: Int) -> Int? {
            guard (4...BlockTextureUpload.maximumDimension).contains(width),
                  (4...BlockTextureUpload.maximumDimension).contains(height),
                  (1...BlockTextureUpload.maximumMipLevels).contains(levels) else { return nil }
            var total = 0
            for level in 0..<levels {
                let w = width >> level, h = height >> level
                guard w >= 4, h >= 4, w.isMultiple(of: 4), h.isMultiple(of: 4) else { return nil }
                let (blocks, overflowBlocks) = (w / 4).multipliedReportingOverflow(by: h / 4)
                let (levelBytes, overflowBytes) = blocks.multipliedReportingOverflow(by: blockByteCount)
                let (next, overflowSum) = total.addingReportingOverflow(levelBytes)
                guard !overflowBlocks, !overflowBytes, !overflowSum else { return nil }
                total = next
            }
            return total
        }
    }

    /// Direct upload of cooked BC or ASTC mip-chain bytes without requiring a redundant
    /// RGBA8 CPU baseline array in memory. Returns nil if format is unsupported or budget is exceeded.
    public static func makeCompressed(device: any MTLDevice, map: Map, width: Int, height: Int,
                                      levels: Int, blocks: [UInt8],
                                      maximumUploadBytes: Int) -> (any MTLTexture)? {
        guard device.hasUnifiedMemory, maximumUploadBytes > 0,
              let expected = map.compressedByteCount(width: width, height: height, levels: levels),
              blocks.count == expected, blocks.count <= maximumUploadBytes else { return nil }
        if map.isASTC {
            guard device.supportsFamily(.apple2) else { return nil }
        } else {
            guard device.supportsBCTextureCompression else { return nil }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: map.compressedFormat, width: width, height: height, mipmapped: levels > 1)
        descriptor.mipmapLevelCount = levels
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        let blockBytes = map.blockByteCount
        blocks.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            for level in 0..<levels {
                let w = width >> level, h = height >> level
                let stride = (w / 4) * blockBytes
                texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: level,
                                withBytes: base.advanced(by: offset), bytesPerRow: stride)
                offset += stride * (h / 4)
            }
        }
        return texture
    }

    /// Require a valid RGBA8 baseline. Supplying no blocks selects that path.
    /// Invalid sizes reject the entire request before Metal allocation. If BC/ASTC
    /// is unavailable or cannot allocate, try the baseline within the same
    /// logical upload budget. Inspect pixelFormat to see which path was used.
    public static func make(device: any MTLDevice, map: Map, width: Int, height: Int,
                            levels: Int, rgba: [UInt8], blocks: [UInt8]?,
                            maximumUploadBytes: Int) -> (any MTLTexture)? {
        guard device.hasUnifiedMemory, maximumUploadBytes > 0,
              (4...Self.maximumDimension).contains(width), (4...Self.maximumDimension).contains(height),
              (1...Self.maximumMipLevels).contains(levels) else { return nil }
        let blockBytes = map.blockByteCount
        var pixels = 0
        for level in 0..<levels {
            let w = width >> level, h = height >> level
            guard w >= 4, h >= 4, w.isMultiple(of: 4), h.isMultiple(of: 4) else { return nil }
            pixels += w * h
        }
        guard rgba.count == pixels * 4 else { return nil }
        if let blocks, blocks.count != pixels / 16 * blockBytes { return nil }

        if let blocks, let texture = makeCompressed(device: device, map: map, width: width, height: height,
                                                    levels: levels, blocks: blocks,
                                                    maximumUploadBytes: maximumUploadBytes) {
            return texture
        }
        guard rgba.count <= maximumUploadBytes else { return nil }
        let baseline: MTLPixelFormat = map.isSRGB ? .rgba8Unorm_srgb : .rgba8Unorm
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: baseline, width: width, height: height, mipmapped: levels > 1)
        descriptor.mipmapLevelCount = levels
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            for level in 0..<levels {
                let w = width >> level, h = height >> level
                let stride = w * 4
                texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: level,
                                withBytes: base.advanced(by: offset), bytesPerRow: stride)
                offset += stride * h
            }
        }
        return texture
    }
}
