import Foundation
import Metal

/// A setup-time choice for a group of square textures sharing one detail tier.
/// The budget counts resident texels through 1×1, excluding staging, alignment
/// and driver memory. The caller supplies a budget and owns the Metal resources.
public struct MaterialMipResidency: Sendable {
    /// R8 maps can be generated up to 16K. RGBA8 source maps must fit
    /// the snapshot texture policy before any reduction.
    public enum Format: Sendable { case r8, rgba8 }

    public struct Map: Sendable {
        public let edge: Int
        public let format: Format

        public init(edge: Int, format: Format) {
            self.edge = edge
            self.format = format
        }
    }

    private let maps: [Map]
    public let firstLevel: Int
    public let logicalByteCount: Int

    /// Select the finest complete chains that fit, or reject before allocation.
    public init?(maps: [Map], maximumBytes: Int, maximumDrop: Int) {
        guard (1...32).contains(maps.count), maximumBytes > 0,
              (0...14).contains(maximumDrop),
              maps.allSatisfy({ map in
                  guard (1...16_384).contains(map.edge), map.edge.nonzeroBitCount == 1 else { return false }
                  return map.format == .r8 || SceneSnapshotMaterialTexturePolicyV1.mipDimensions(
                      width: map.edge, height: map.edge) != nil
              })
        else { return nil }
        for level in 0...maximumDrop {
            var bytes = 0
            for map in maps {
                var edge = max(1, map.edge >> level)
                while edge > 0 {
                    bytes += edge * edge * (map.format == .r8 ? 1 : 4)
                    edge /= 2
                }
            }
            if bytes <= maximumBytes {
                self.maps = maps
                firstLevel = level
                logicalByteCount = bytes
                return
            }
        }
        return nil
    }

    public func residentEdge(at index: Int) -> Int? {
        guard maps.indices.contains(index) else { return nil }
        return max(1, maps[index].edge >> firstLevel)
    }

    /// RG is linear signed slope biased by 128, B a linear scalar, A roughness.
    /// slopeScale is the change in slope per unit change in normalized RG.
    /// Preserve unresolved slope variance as additional squared roughness.
    /// This bounded approximation is for opaque surfaces, never alpha coverage.
    public func uploadSlopeRoughness(at index: Int, device: any MTLDevice,
                                     rgba: Data, slopeScale: Float) -> (any MTLTexture)? {
        guard device.hasUnifiedMemory, let edge = residentEdge(at: index),
              let levels = slopeLevels(at: index, rgba: rgba, slopeScale: slopeScale) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: edge, height: edge, mipmapped: edge > 1)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor),
              texture.mipmapLevelCount == levels.count else { return nil }
        for (lod, level) in levels.enumerated() {
            level.rgba.withUnsafeBytes { bytes in
                texture.replace(region: MTLRegionMake2D(0, 0, level.width, level.height), mipmapLevel: lod,
                                withBytes: bytes.baseAddress!, bytesPerRow: level.width * 4)
            }
        }
        return texture
    }

    func slopeLevels(at index: Int, rgba: Data, slopeScale: Float) -> [MaterialMipChain.Level]? {
        guard maps.indices.contains(index), maps[index].format == .rgba8,
              slopeScale.isFinite, (0...2).contains(slopeScale) else { return nil }
        let edge = maps[index].edge
        guard let sizes = SceneSnapshotMaterialTexturePolicyV1.mipDimensions(width: edge, height: edge),
              rgba.count == edge * edge * 4 else { return nil }
        var levels = [MaterialMipChain.Level]()
        if firstLevel == 0 || edge == 1 {
            levels.append(.init(width: edge, height: edge, rgba: Array(rgba)))
        }
        // Only the first reduction reads source bytes. Carry the second moment
        // unquantized, including when earlier mips are omitted or saturate.
        let gain = slopeScale * slopeScale
        var previous = [SIMD4<Float>]()
        rgba.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: UInt8.self)
            func moment(_ i: Int) -> SIMD4<Float> {
                if !previous.isEmpty { return previous[i] }
                let x = Float(input[4*i]) - 128, y = Float(input[4*i+1]) - 128
                let r = Float(input[4*i+3])
                return [x, y, Float(input[4*i+2]), r*r + gain*(x*x + y*y)]
            }
            for (level, size) in sizes.enumerated().dropFirst() {
                let width = size.width
                let stride = width * 2
                var next = [SIMD4<Float>](repeating: .zero, count: width * width)
                for y in 0..<width {
                    for x in 0..<width {
                        let i = (y * stride + x) * 2
                        let a = moment(i) + moment(i+1)
                        let b = moment(i+stride) + moment(i+stride+1)
                        next[y*width+x] = (a + b) * 0.25
                    }
                }
                previous = next
                guard level >= firstLevel || width == 1 else { continue }
                var output = [UInt8](repeating: 0, count: width * width * 4)
                for (i, mean) in next.enumerated() {
                    let roughness = sqrt(max(0, mean.w - gain*(mean.x*mean.x + mean.y*mean.y)))
                    output[4*i] = UInt8((mean.x + 128).rounded())
                    output[4*i+1] = UInt8((mean.y + 128).rounded())
                    output[4*i+2] = UInt8(mean.z.rounded())
                    output[4*i+3] = UInt8(min(255, roughness.rounded()))
                }
                levels.append(.init(width: width, height: width, rgba: output))
            }
        }
        return levels
    }
}
