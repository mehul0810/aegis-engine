import AegisMetal
import Foundation
import Metal
import simd

/// Same-camera supersampling of a sparse, fixed set of output pixels. A
/// rectangular blit limits the readback to the region exposed by the occluder.
final class MixedFXImageReference {
    let renderer: StreetRenderer
    private let color: any MTLTexture
    private let depth: any MTLTexture
    private let region: MTLRegion
    private let rowBytes: Int
    private let readback: any MTLBuffer
    private let offsets: [Int]

    init(renderer: StreetRenderer, width: Int, height: Int, pixels: [Int]) throws {
        guard (1...1280).contains(width), (1...720).contains(height),
              (1...65_536).contains(pixels.count), pixels.allSatisfy({ (0..<(width * height)).contains($0) }) else {
            throw RenderError.badCommand("Mixed MetalFX output reference exceeds fixture bounds")
        }
        self.renderer = renderer
        let x = pixels.map { $0 % width }, y = pixels.map { $0 / width }
        guard let left = x.min(), let right = x.max(), let top = y.min(), let bottom = y.max() else {
            throw RenderError.resources
        }
        region = MTLRegionMake2D(left, top, right - left + 1, bottom - top + 1)
        let stride = (region.size.width * 8 + 255) & ~255
        rowBytes = stride
        offsets = pixels.map { ($0 / width - top) * (stride / 8) + $0 % width - left }
        func texture(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                       height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
            guard let texture = renderer.device.makeTexture(descriptor: descriptor) else { throw RenderError.resources }
            return texture
        }
        color = try texture(ToneMapPass.sceneFormat)
        depth = try texture(StreetRenderer.depthFormat)
        guard let buffer = renderer.device.makeBuffer(length: stride * region.size.height, options: .storageModeShared)
        else { throw RenderError.resources }
        readback = buffer
    }

    func mean(scene: BoxSceneSnapshot, grid: Int) throws -> [SIMD3<Float>] {
        guard grid == 4 || grid == 8 else { throw RenderError.resources }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        var sums = [SIMD3<Float>](repeating: .zero, count: offsets.count)
        for y in 0..<grid {
            for x in 0..<grid {
                let shift = SIMD2((Float(x) + 0.5) / Float(grid) - 0.5, (Float(y) + 0.5) / Float(grid) - 0.5)
                guard let command = renderer.queue.makeCommandBuffer(),
                      renderer.encodeBoxRasterReference(snapshot: scene, pass: pass, command: command, rasterShiftPixels: shift),
                      let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
                copy.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: region.origin, sourceSize: region.size,
                          to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                          destinationBytesPerImage: rowBytes * region.size.height)
                copy.endEncoding()
                command.commit()
                command.waitUntilCompleted()
                guard command.status == .completed else { throw RenderError.badCommand("MetalFX supersampled reference command failed") }
                let values = readback.contents().bindMemory(to: SIMD4<Float16>.self, capacity: readback.length / 8)
                for index in offsets.indices {
                    let sample = values[offsets[index]]
                    sums[index] += SIMD3(Float(sample.x), Float(sample.y), Float(sample.z))
                }
            }
        }
        let inverse = 1 / Float(grid * grid)
        return sums.map { $0 * inverse }
    }
}

struct MixedFXImageError {
    private(set) var count = 0
    private var sum: Float = 0
    private(set) var peak: Float = 0

    mutating func add(_ error: SIMD3<Float>) {
        count += 1
        let squared = simd_length_squared(error)
        sum += squared
        peak = max(peak, sqrt(squared))
    }

    var rms: Float { count == 0 ? .infinity : sqrt(sum / Float(count * 3)) }
}

func mixedFXBilinear(_ color: [SIMD4<Float16>], width: Int, height: Int, outputPixel: Int,
                     shift: SIMD2<Float>) -> SIMD3<Float> {
    let size = SIMD2(Float(width), Float(height))
    let output = SIMD2(Float(outputPixel % (2 * width)), Float(outputPixel / (2 * width)))
    let point = simd_clamp((output + 0.5) * 0.5 - 0.5 + shift, .zero, size - 1)
    let cell = SIMD2(floor(point.x), floor(point.y))
    let fraction = point - cell
    let x = Int(cell.x), y = Int(cell.y)
    let right = min(x + 1, width - 1), bottom = min(y + 1, height - 1)
    func fetch(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let pixel = color[y * width + x]
        return SIMD3(Float(pixel.x), Float(pixel.y), Float(pixel.z))
    }
    let top = simd_mix(fetch(x, y), fetch(right, y), SIMD3(repeating: fraction.x))
    let lower = simd_mix(fetch(x, bottom), fetch(right, bottom), SIMD3(repeating: fraction.x))
    return simd_mix(top, lower, SIMD3(repeating: fraction.y))
}
