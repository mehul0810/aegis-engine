import Foundation
import Metal
import simd

/// Split-sum specular IBL metadata and deterministic GGX DFG BRDF LUT generator.
/// Supplies the `(scale, bias)` Fresnel integration table required for accurate
/// grazing and smooth-metal reflections alongside prefiltered cubemap mips.
public struct IBLSpecEnvironment: Sendable {
    public static let maximumLUTSize = 512
    public static let maximumCubeSize = 1_024
    public static let maximumMipLevels = 8

    public let lutSize: Int
    public let cubeFaceSize: Int
    public let mipLevels: Int

    public var lutByteCount: Int {
        lutSize * lutSize * 2 * MemoryLayout<Float>.stride
    }

    public var cubeLogicalBytes: Int {
        var total = 0
        for level in 0..<mipLevels {
            let side = max(1, cubeFaceSize >> level)
            // 6 faces × RGBA16F (8 bytes/texel)
            total += 6 * side * side * 8
        }
        return total
    }

    public init?(lutSize: Int = 128, cubeFaceSize: Int = 256, mipLevels: Int = 6) {
        guard (32...Self.maximumLUTSize).contains(lutSize),
              (16...Self.maximumCubeSize).contains(cubeFaceSize),
              (1...Self.maximumMipLevels).contains(mipLevels),
              lutSize & (lutSize - 1) == 0,
              cubeFaceSize & (cubeFaceSize - 1) == 0 else { return nil }
        self.lutSize = lutSize
        self.cubeFaceSize = cubeFaceSize
        self.mipLevels = mipLevels
    }

    /// Generates a bounded RG32F split-sum GGX DFG integration LUT on the CPU
    /// using Hammersley low-discrepancy importance sampling (Karis 2013).
    public func generateBRDFLUT(sampleCount: Int = 64) -> [SIMD2<Float>] {
        let samples = max(1, min(sampleCount, 512))
        var table = Array(repeating: SIMD2<Float>.zero, count: lutSize * lutSize)
        for y in 0..<lutSize {
            let roughness = max((Float(y) + 0.5) / Float(lutSize), 0.01)
            for x in 0..<lutSize {
                let nDotV = max((Float(x) + 0.5) / Float(lutSize), 0.001)
                table[y * lutSize + x] = Self.integrateBRDF(nDotV: nDotV, roughness: roughness, samples: samples)
            }
        }
        return table
    }

    /// Uploads the split-sum GGX DFG BRDF LUT into a shared `rg16Float` Metal texture
    /// ready for direct sampling in PBR fragment shaders.
    public func makeBRDFLUTTexture(device: any MTLDevice, sampleCount: Int = 64) -> (any MTLTexture)? {
        let table = generateBRDFLUT(sampleCount: sampleCount)
        let halfData = table.flatMap { [Float16($0.x), Float16($0.y)] }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg16Float, width: lutSize, height: lutSize, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.label = "AEGIS IBL BRDF LUT"
        let bytesPerRow = lutSize * 2 * MemoryLayout<Float16>.stride
        halfData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, lutSize, lutSize), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: bytesPerRow)
        }
        return texture
    }

    private static func radicalInverseVdC(_ bitsIn: UInt32) -> Float {
        var bits = bitsIn
        bits = (bits << 16) | (bits >> 16)
        bits = ((bits & 0x5555_5555) << 1) | ((bits & 0xAAAA_AAAA) >> 1)
        bits = ((bits & 0x3333_3333) << 2) | ((bits & 0xCCCC_CCCC) >> 2)
        bits = ((bits & 0x0F0F_0F0F) << 4) | ((bits & 0xF0F0_F0F0) >> 4)
        bits = ((bits & 0x00FF_00FF) << 8) | ((bits & 0xFF00_FF00) >> 8)
        return Float(bits) * 2.3283064365386963e-10
    }

    private static func integrateBRDF(nDotV: Float, roughness: Float, samples: Int) -> SIMD2<Float> {
        let v = SIMD3<Float>(sqrt(max(1 - nDotV * nDotV, 0)), 0, nDotV)
        let alpha = roughness * roughness
        let k = alpha * 0.5
        let gV = nDotV / (nDotV * (1 - k) + k)
        var scale: Float = 0
        var bias: Float = 0

        for i in 0..<samples {
            let xi1 = Float(i) / Float(samples)
            let xi2 = radicalInverseVdC(UInt32(i))
            let phi = 2 * Float.pi * xi1
            let cosTheta = sqrt((1 - xi2) / (1 + (alpha * alpha - 1) * xi2))
            let sinTheta = sqrt(max(1 - cosTheta * cosTheta, 0))
            let h = SIMD3<Float>(cos(phi) * sinTheta, sin(phi) * sinTheta, cosTheta)
            let l = 2 * simd_dot(v, h) * h - v
            let nDotL = max(l.z, 0)
            let nDotH = max(h.z, 0)
            let vDotH = max(simd_dot(v, h), 0)
            if nDotL > 0 && nDotH > 0 {
                let gL = nDotL / (nDotL * (1 - k) + k)
                let gVis = (gV * gL * vDotH) / max(nDotH * nDotV, 1e-6)
                let fc = pow(max(1 - vDotH, 0), 5)
                scale += (1 - fc) * gVis
                bias += fc * gVis
            }
        }
        return SIMD2(scale / Float(samples), bias / Float(samples))
    }
}
