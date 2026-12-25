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

    /// Generates a deterministic 6-face mipmapped `rgba16Float` prefiltered sky specular cubemap
    /// from zenith/horizon/ground linear radiance plus a directional solar lobe so reflective
    /// metals, car paint, water, glass, and clearcoats mirror the live sky without external HDRIs.
    public static func makeSkySpecularCube(
        device: any MTLDevice,
        zenith: SIMD3<Float>,
        horizon: SIMD3<Float>,
        ground: SIMD3<Float>,
        sunDirection: SIMD3<Float>,
        sunColor: SIMD3<Float>,
        sunIntensity: Float,
        size: Int = 64,
        mipLevels: Int = 6
    ) -> (any MTLTexture)? {
        guard (16...256).contains(size), size & (size - 1) == 0, (1...8).contains(mipLevels) else { return nil }
        let levels = min(mipLevels, Int(log2(Double(size))) + 1)
        let desc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba16Float, size: size, mipmapped: true)
        desc.mipmapLevelCount = levels
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let cube = device.makeTexture(descriptor: desc) else { return nil }
        cube.label = "AEGIS Prefiltered Sky Specular Cube"

        let sunDir = simd_length_squared(sunDirection) > 1e-6 ? simd_normalize(sunDirection) : SIMD3<Float>(0, 1, 0)

        func faceDir(face: Int, u: Float, v: Float) -> SIMD3<Float> {
            switch face {
            case 0: return simd_normalize(SIMD3(1, -v, -u))   // +X
            case 1: return simd_normalize(SIMD3(-1, -v, u))   // -X
            case 2: return simd_normalize(SIMD3(u, 1, v))     // +Y
            case 3: return simd_normalize(SIMD3(u, -1, -v))   // -Y
            case 4: return simd_normalize(SIMD3(u, -v, 1))    // +Z
            default: return simd_normalize(SIMD3(-u, -v, -1)) // -Z
            }
        }

        func evalSky(_ d: SIMD3<Float>, roughness: Float) -> SIMD3<Float> {
            let up = d.y
            var sky: SIMD3<Float>
            if up >= 0 {
                let t = pow(min(max(up, 0), 1), 0.55)
                sky = horizon * (1 - t) + zenith * t
            } else {
                let t = pow(min(max(-up, 0), 1), 0.65)
                sky = horizon * (1 - t) + ground * t
            }
            // Broaden solar lobe cleanly with roughness mip level.
            let cosSun = max(simd_dot(d, sunDir), 0)
            let exponent = max(2.0, 220.0 * pow(max(1.0 - roughness, 0.04), 3.2))
            let lobeScale = sunIntensity * (0.04 + 0.55 * pow(max(1.0 - roughness, 0.0), 2.0))
            sky += sunColor * (pow(cosSun, exponent) * lobeScale)
            // Soft horizon atmospheric glow when sun is low or moderate.
            let horizonBand = exp(-abs(up) * (4.0 + 4.0 * (1.0 - roughness)))
            sky += horizon * (horizonBand * 0.22)
            return simd_clamp(sky, .zero, SIMD3(repeating: 16.0))
        }

        for level in 0..<levels {
            let dim = max(1, size >> level)
            let roughness = levels > 1 ? Float(level) / Float(levels - 1) : 0
            var pixels = [Float16](repeating: 0, count: dim * dim * 4)
            let bytesPerRow = dim * 4 * MemoryLayout<Float16>.stride
            let bytesPerImage = bytesPerRow * dim

            for face in 0..<6 {
                for y in 0..<dim {
                    let v = (Float(y) + 0.5) / Float(dim) * 2 - 1
                    for x in 0..<dim {
                        let u = (Float(x) + 0.5) / Float(dim) * 2 - 1
                        let dir = faceDir(face: face, u: u, v: v)
                        // Fast 5-tap spherical blur on rougher mips to soften zenith/ground seam.
                        var col = evalSky(dir, roughness: roughness)
                        if roughness > 0.15 {
                            let spread = roughness * 0.45
                            let refUp = abs(dir.y) > 0.9 ? SIMD3<Float>(1, 0, 0) : SIMD3<Float>(0, 1, 0)
                            let t1 = simd_normalize(simd_cross(refUp, dir)) * spread
                            let t2 = simd_normalize(simd_cross(dir, t1)) * spread
                            col = col * 0.36
                                + evalSky(simd_normalize(dir + t1), roughness: roughness) * 0.16
                                + evalSky(simd_normalize(dir - t1), roughness: roughness) * 0.16
                                + evalSky(simd_normalize(dir + t2), roughness: roughness) * 0.16
                                + evalSky(simd_normalize(dir - t2), roughness: roughness) * 0.16
                        }
                        let i = (y * dim + x) * 4
                        pixels[i] = Float16(col.x)
                        pixels[i + 1] = Float16(col.y)
                        pixels[i + 2] = Float16(col.z)
                        pixels[i + 3] = 1
                    }
                }
                pixels.withUnsafeBytes { raw in
                    cube.replace(region: MTLRegionMake2D(0, 0, dim, dim), mipmapLevel: level, slice: face,
                                 withBytes: raw.baseAddress!, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage)
                }
            }
        }
        return cube
    }
}
