import Foundation
import Metal

/// Synchronous, bounded upload of tightly packed RGBA8 cube-array faces.
public enum CubeArrayTexture {
    public enum Encoding: Sendable { case sRGB, linear }
    public enum Failure: Error, Equatable {
        case invalidDimensions, invalidLength, allocation, commandBuffer, mipGeneration
    }
    public struct Upload {
        public let texture: any MTLTexture
        /// Sum of unaligned texel bytes for every face at every mip level.
        /// Driver alignment and physical residency are not included.
        public let logicalBytes: Int
    }

    public static let maximumSide = 256
    public static let maximumCubes = 16
    public static let maximumLogicalBytes = 32 * 1024 * 1024

    /// Faces use cube-major Metal slice order: +X, -X, +Y, -Y, +Z, -Z.
    /// Each face has `side * side * 4` row-major bytes, with no row padding.
    /// The returned texture and all mip levels are ready for subsequent use.
    /// Power-of-two mip generation waits for the supplied queue and throws if
    /// it fails. Other sizes use area-weighted CPU mips so edge texels contribute.
    public static func make(queue: any MTLCommandQueue, side: Int, cubes: Int,
                            rgba: Data, encoding: Encoding) throws -> Upload {
        guard (1...maximumSide).contains(side), (1...maximumCubes).contains(cubes)
        else { throw Failure.invalidDimensions }
        let slices = cubes * 6
        let faceBytes = side * side * 4
        guard rgba.count == slices * faceBytes else { throw Failure.invalidLength }
        var dimension = side, mipLevels = 0, logicalBytes = 0
        while true {
            logicalBytes += slices * dimension * dimension * 4
            mipLevels += 1
            if dimension == 1 { break }
            dimension = max(1, dimension / 2)
        }
        guard logicalBytes <= maximumLogicalBytes else { throw Failure.invalidDimensions }

        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .typeCubeArray
        descriptor.pixelFormat = encoding == .sRGB ? .rgba8Unorm_srgb : .rgba8Unorm
        descriptor.width = side
        descriptor.height = side
        descriptor.mipmapLevelCount = mipLevels
        descriptor.arrayLength = cubes
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = queue.device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
        let cpuMipChain = side.nonzeroBitCount != 1
        try rgba.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.invalidLength }
            for slice in 0..<slices {
                let face = base.advanced(by: slice * faceBytes)
                if cpuMipChain {
                    let raw = Array(UnsafeBufferPointer(start: face.assumingMemoryBound(to: UInt8.self), count: faceBytes))
                    let space: MaterialMipChain.Encoding = encoding == .sRGB ? .sRGB : .linear
                    guard let levels = MaterialMipChain.make(width: side, height: side, rgba: raw, encoding: space),
                          levels.count == mipLevels else { throw Failure.mipGeneration }
                    for (index, level) in levels.enumerated() {
                        level.rgba.withUnsafeBytes {
                            texture.replace(region: MTLRegionMake2D(0, 0, level.width, level.height), mipmapLevel: index,
                                            slice: slice, withBytes: $0.baseAddress!,
                                            bytesPerRow: level.width * 4, bytesPerImage: level.width * level.height * 4)
                        }
                    }
                } else {
                    texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, slice: slice,
                                    withBytes: face, bytesPerRow: side * 4, bytesPerImage: faceBytes)
                }
            }
        }
        if mipLevels > 1 && !cpuMipChain {
            guard let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder()
            else { throw Failure.commandBuffer }
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw Failure.mipGeneration }
        }
        return Upload(texture: texture, logicalBytes: logicalBytes)
    }
}
