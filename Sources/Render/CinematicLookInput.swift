import AegisCore
import Metal

/// Prepare a bounded CPU-authored radiance image for the existing Metal
/// ToneMapPass. No GPU readback, custom shader, or implicit native route
/// change. Use for opt-in previews and authored comparison images.
public enum CinematicLookInput {
    /// The budget covers logical CPU scratch, packed RGBA16F staging, and
    /// logical texture bytes. Metal's actual allocation and resident memory
    /// remain separate device measurements.
    public static func prepare(device: any MTLDevice, look: CinematicLook,
                               pixels: [SIMD3<Float>], width: Int, height: Int,
                               exposure: ToneMapPass.Exposure, amount: Float,
                               maximumAdditionalBytes: Int) -> (any MTLTexture)? {
        guard let count = CinematicLook.pixelCount(width: width, height: height),
              let working = look.requiredWorkingBytes(width: width, height: height, amount: amount)
        else { return nil }
        let storage = count * MemoryLayout<SIMD4<Float16>>.stride
        guard maximumAdditionalBytes >= working + 2 * storage,
              let prepared = look.process(pixels, width: width, height: height,
                  exposureStops: exposure.stops, amount: amount, maximumWorkingBytes: working)
        else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        let packed = prepared.map { SIMD4<Float16>(Float16($0.x), Float16($0.y), Float16($0.z), 1) }
        packed.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                withBytes: bytes.baseAddress!, bytesPerRow: width * MemoryLayout<SIMD4<Float16>>.stride)
        }
        return texture
    }
}
