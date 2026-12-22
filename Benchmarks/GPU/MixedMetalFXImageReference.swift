import AegisMetal
import Foundation
import Metal
import simd

/// One midpoint per cell. Interleaving the subcell coordinates gives
/// grid² distinct positions along each axis for the same raster cost.
enum MixedFXPattern {
    case cartesian, interleaved, reflected

    func shift(_ x: Int, _ y: Int, grid: Int) -> SIMD2<Float> {
        let center = SIMD2<Float>(repeating: 0.5)
        let cell = SIMD2(Float(x), Float(y))
        if self == .cartesian { return (cell + center) / Float(grid) - center }
        let subcell = SIMD2(Float(y), Float(grid - 1 - x))
        let offset = (subcell + center) / Float(grid)
        return (cell + (self == .interleaved ? offset : 1 - offset)) / Float(grid) - center
    }

    // Midpoints in all fine bins bound the coverage error of any
    // horizontal or vertical half-plane by half a bin, before rasterization.
    func coversAxes(grid: Int) -> Bool {
        guard [4, 8, 16, 32].contains(grid) else { return false }
        let count = grid * grid
        var columns = Set<Float>(), rows = Set<Float>()
        for y in 0..<grid {
            for x in 0..<grid {
                let p = shift(x, y, grid: grid) + 0.5
                guard floor(p.x * Float(grid)) == Float(x), floor(p.y * Float(grid)) == Float(y) else { return false }
                columns.insert(p.x)
                rows.insert(p.y)
            }
        }
        let expected = Set((0..<count).map { (Float($0) + 0.5) / Float(count) })
        return columns == expected && rows == expected
    }
}

/// Same-camera supersampling of a sparse, fixed set of output pixels. A
/// rectangular blit limits the readback to the region exposed by the occluder.
final class MixedFXImageReference {
    let renderer: StreetRenderer
    let textureFootprintScale: SIMD2<Float>
    private let color: any MTLTexture
    private let depth: any MTLTexture
    private let region: MTLRegion
    private let rowBytes: Int
    private let readback: any MTLBuffer
    private let offsets: [Int]

    init(renderer: StreetRenderer, width: Int, height: Int, inputWidth: Int, inputHeight: Int,
         pixels: [Int]) throws {
        guard (1...1280).contains(width), (1...720).contains(height),
              (1...1280).contains(inputWidth), (1...720).contains(inputHeight),
              (1...32_768).contains(pixels.count), pixels.allSatisfy({ (0..<(width * height)).contains($0) }) else {
            throw RenderError.badCommand("Mixed MetalFX output reference exceeds fixture bounds")
        }
        textureFootprintScale = SIMD2(Float(width) / Float(inputWidth), Float(height) / Float(inputHeight))
        guard textureFootprintScale.x.isFinite, textureFootprintScale.y.isFinite,
              (1...8).contains(textureFootprintScale.x), (1...8).contains(textureFootprintScale.y) else {
            throw RenderError.badCommand("Mixed MetalFX reference footprint scale exceeds fixture bounds")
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
        guard logicalTransientBytes <= 32 * 1024 * 1024,
              readback.length <= 1280 * 8 * 720 else {
            throw RenderError.badCommand("Mixed MetalFX reference exceeded its temporary-memory or readback budget")
        }
    }

    var logicalTransientBytes: Int {
        let textureBytes = width * height * (8 + 4)
        // Four reference arrays can overlap at peak, alongside up to four
        // bounded integer arrays for the reveal and frozen sample indices.
        let sampleBytes = offsets.count * (MemoryLayout<SIMD3<Float>>.stride * 4
                                           + MemoryLayout<Int>.stride * 4)
        return textureBytes + readback.length + sampleBytes
    }

    private var width: Int { color.width }
    private var height: Int { color.height }

    func mean(scene: BoxSceneSnapshot, grid: Int,
              pattern: MixedFXPattern = .cartesian, textureFootprintScale: SIMD2<Float>? = nil) throws -> [SIMD3<Float>] {
        guard [1, 2, 4, 8, 16, 32].contains(grid) else { throw RenderError.resources }
        let footprintScale = textureFootprintScale ?? self.textureFootprintScale
        guard footprintScale.x.isFinite, footprintScale.y.isFinite,
              (1...8).contains(footprintScale.x), (1...8).contains(footprintScale.y) else {
            throw RenderError.badCommand("Mixed MetalFX reference footprint scale is invalid")
        }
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
                let shift = pattern.shift(x, y, grid: grid)
                guard let command = renderer.queue.makeCommandBuffer(),
                      renderer.encodeBoxRasterReference(snapshot: scene, pass: pass, command: command,
                                                        rasterShiftPixels: shift,
                                                        textureFootprintScale: footprintScale),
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

    func difference(_ lhs: [SIMD3<Float>], _ rhs: [SIMD3<Float>],
                    selected: [Int]? = nil) -> MixedFXImageError {
        var result = MixedFXImageError()
        let indices = selected ?? Array(offsets.indices)
        for index in indices where lhs.indices.contains(index) && rhs.indices.contains(index) {
            result.add(lhs[index] - rhs[index])
        }
        return result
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

struct MixedFXReferenceVerdict {
    let footprintMatched: Bool
    let convergenceRMS: [Float]
    let convergenceTolerance: Float

    var usable: Bool {
        footprintMatched && convergenceTolerance.isFinite && convergenceTolerance >= 0
            && !convergenceRMS.isEmpty
            && convergenceRMS.allSatisfy { $0.isFinite && $0 <= convergenceTolerance }
    }
}

struct MixedFXAnalyticFootprintControl {
    let inputAverage: Double
    let correctedOutputAverage: Double
    let mismatchedOutputAverage: Double
    let coarseAverage: Double
    let mediumAverage: Double
    let fineAverage: Double
    let expectedLOD: Double
    let gpuInputSample: Double
    let gpuCorrectedOutputSample: Double
    let gpuMismatchedSample: Double
    let gpuExpectedInputSample: Double
    let gpuExpectedMismatchedSample: Double
    let gpuControlMilliseconds: Double
    let matchedMaximumError: Double
    let mismatchedPeakError: Double
    let obliqueMaximumError: Double
    let obliqueMismatchedPeakError: Double

    private struct Capture {
        let width: Int
        let pixels: [SIMD4<Float16>]
        let gpuMilliseconds: Double
    }

    static func run(renderer: StreetRenderer) throws -> MixedFXAnalyticFootprintControl {
        let device = renderer.device
        // A known-frequency cosine is used as a texture signal. Its exact box
        // average is independent of MetalFX and the rendered image reference.
        let frequency = 8.0 // cycles per normalized texture width
        let center = 0.125
        let inputFootprint = 1.0 / 32.0
        let outputFootprint = 1.0 / 64.0
        func sinc(_ value: Double) -> Double { abs(value) < 1e-12 ? 1 : sin(value) / value }
        func analyticAverage(_ footprint: Double) -> Double {
            0.5 + 0.5 * cos(2 * Double.pi * frequency * center) * sinc(Double.pi * frequency * footprint)
        }
        func midpointAverage(_ footprint: Double, grid: Int) -> Double {
            let sum = (0..<grid).reduce(0.0) { partial, index in
                let uv = center + ((Double(index) + 0.5) / Double(grid) - 0.5) * footprint
                return partial + 0.5 + 0.5 * cos(2 * Double.pi * frequency * uv)
            }
            return sum / Double(grid)
        }
        let input = analyticAverage(inputFootprint)
        let corrected = analyticAverage(outputFootprint * 2)
        let mismatched = analyticAverage(outputFootprint)
        let coarse = midpointAverage(inputFootprint, grid: 1)
        let medium = midpointAverage(inputFootprint, grid: 2)
        let fine = midpointAverage(inputFootprint, grid: 16)
        let lodInput = log2(64 * inputFootprint)
        let lodOutputCorrected = log2(64 * outputFootprint * 2)
        let tolerance: Float = 0.001
        let mismatch = abs(mismatched - input)
        let unconverged = abs(coarse - medium)

        // Every mip stores the analytic area average of a two-axis, known-frequency
        // signal. The GPU reads it through Street.metal's actual frontage sampler.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float,
                                                                   width: 64, height: 64, mipmapped: true)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor), texture.mipmapLevelCount == 7 else {
            throw RenderError.resources
        }
        func mipTexel(_ level: Int, _ x: Int, _ y: Int) -> Double {
            let levelWidth = max(1, 64 >> level)
            let u = (Double(x) + 0.5) / Double(levelWidth)
            let v = (Double(y) + 0.5) / Double(levelWidth)
            let attenuation = sinc(Double.pi * frequency / Double(levelWidth))
            return 0.5 + 0.25 * attenuation * cos(2 * Double.pi * frequency * u)
                + 0.25 * attenuation * cos(2 * Double.pi * frequency * v)
        }
        for level in 0..<texture.mipmapLevelCount {
            let levelWidth = max(1, 64 >> level)
            let values = (0..<levelWidth * levelWidth).map { index in
                Float(mipTexel(level, index % levelWidth, index / levelWidth))
            }
            values.withUnsafeBytes { raw in
                texture.replace(region: MTLRegionMake2D(0, 0, levelWidth, levelWidth), mipmapLevel: level,
                                withBytes: raw.baseAddress!, bytesPerRow: levelWidth * MemoryLayout<Float>.stride)
            }
        }
        func filteredMip(_ level: Int, _ uv: SIMD2<Double>) -> Double {
            let levelWidth = max(1, 64 >> level)
            let coordinate = uv * Double(levelWidth) - 0.5
            let lower = SIMD2<Int>(Int(floor(coordinate.x)), Int(floor(coordinate.y)))
            let fraction = coordinate - SIMD2(Double(lower.x), Double(lower.y))
            func wrapped(_ x: Int, _ y: Int) -> Double {
                let wrappedX = (x % levelWidth + levelWidth) % levelWidth
                let wrappedY = (y % levelWidth + levelWidth) % levelWidth
                return mipTexel(level, wrappedX, wrappedY)
            }
            let top = wrapped(lower.x, lower.y) * (1 - fraction.x)
                + wrapped(lower.x + 1, lower.y) * fraction.x
            let bottom = wrapped(lower.x, lower.y + 1) * (1 - fraction.x)
                + wrapped(lower.x + 1, lower.y + 1) * fraction.x
            return top * (1 - fraction.y) + bottom * fraction.y
        }
        func capture(width: Int, height: Int, scale: SIMD2<Float>, origin: SIMD2<Float>,
                     dx: SIMD2<Float>, dy: SIMD2<Float>) throws -> Capture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                 width: width, height: height, mipmapped: false)
            info.storageMode = .private
            info.usage = .renderTarget
            let rowBytes = (width * 8 + 255) & ~255
            guard let color = device.makeTexture(descriptor: info),
                  let readback = device.makeBuffer(length: rowBytes * height, options: .storageModeShared),
                  let command = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
            guard renderer.encodeTextureFootprintProbe(texture: texture, pass: pass, command: command,
                                                        textureFootprintScale: scale, uvOrigin: origin,
                                                        uvGradientX: dx, uvGradientY: dy) else {
                throw RenderError.badCommand("Known-frequency texture probe did not encode")
            }
            guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            copy.copy(from: color, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                      destinationBytesPerImage: rowBytes * height)
            copy.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed, command.gpuEndTime > command.gpuStartTime else {
                throw RenderError.badCommand("Known-frequency Street sampler control failed")
            }
            let storage = readback.contents().bindMemory(to: SIMD4<Float16>.self, capacity: rowBytes * height / 8)
            let pixels = (0..<height).flatMap { y in
                (0..<width).map { x in storage[y * (rowBytes / 8) + x] }
            }
            return Capture(width: width, pixels: pixels,
                           gpuMilliseconds: (command.gpuEndTime - command.gpuStartTime) * 1000)
        }
        func captureSet(dx: SIMD2<Float>, dy: SIMD2<Float>) throws -> (Capture, Capture, Capture, Double, Double) {
            let lowWidth = 32, lowHeight = 32
            let target = SIMD2<Float>(Float(center), Float(center))
            let targetPixel = SIMD2<Float>(16.5, 16.5)
            // Clip-space +Y maps to the top of the Metal viewport.
            let origin = target - dx * targetPixel.x - dy * (Float(lowHeight) - targetPixel.y)
            let input = try capture(width: lowWidth, height: lowHeight, scale: .one,
                                    origin: origin, dx: dx, dy: dy)
            let outputDX = dx * 0.5, outputDY = dy * 0.5
            // Even output pixels coincide with the input pixel centers when the
            // output UV origin includes the quarter-input-pixel center offset;
            // viewport Y runs opposite clip-space Y.
            let outputOrigin = origin + dx * 0.25 - dy * 0.25
            let corrected = try capture(width: lowWidth * 2, height: lowHeight * 2, scale: [2, 2],
                                        origin: outputOrigin, dx: outputDX, dy: outputDY)
            let wrong = try capture(width: lowWidth * 2, height: lowHeight * 2, scale: .one,
                                    origin: outputOrigin, dx: outputDX, dy: outputDY)
            var matchedPeak = 0.0, wrongPeak = 0.0
            for y in 2..<(lowHeight - 2) {
                for x in 2..<(lowWidth - 2) {
                    let low = Float(input.pixels[y * lowWidth + x].x)
                    let good = Float(corrected.pixels[(y * 2) * corrected.width + x * 2].x)
                    let bad = Float(wrong.pixels[(y * 2) * wrong.width + x * 2].x)
                    matchedPeak = max(matchedPeak, Double(abs(low - good)))
                    wrongPeak = max(wrongPeak, Double(abs(low - bad)))
                }
            }
            return (input, corrected, wrong, matchedPeak, wrongPeak)
        }
        let frontDX = SIMD2<Float>(2.0 / 64.0, 0)
        let frontDY = SIMD2<Float>(0, 2.0 / 64.0)
        let obliqueDX = SIMD2<Float>(4.0 / 64.0, 1.0 / 64.0)
        let obliqueDY = SIMD2<Float>(-0.5 / 64.0, 1.5 / 64.0)
        let (frontInput, frontCorrected, frontWrong, frontMatched, frontMismatch) =
            try captureSet(dx: frontDX, dy: frontDY)
        let (obliqueInput, obliqueCorrected, obliqueWrong, obliqueMatched, obliqueMismatch) =
            try captureSet(dx: obliqueDX, dy: obliqueDY)
        let frontSampleIndex = 16 * 32 + 16
        let outputSampleIndex = 32 * 64 + 32
        let gpuInput = Double(frontInput.pixels[frontSampleIndex].x)
        let gpuCorrected = Double(frontCorrected.pixels[outputSampleIndex].x)
        let gpuMismatch = Double(frontWrong.pixels[outputSampleIndex].x)
        let expectedInput = filteredMip(1, [center, center])
        let expectedMismatch = filteredMip(0, [center, center])
        let allMatched = max(frontMatched, obliqueMatched)
        let allMismatched = min(frontMismatch, obliqueMismatch)
        let gpuMilliseconds = frontInput.gpuMilliseconds + frontCorrected.gpuMilliseconds
            + frontWrong.gpuMilliseconds + obliqueInput.gpuMilliseconds
            + obliqueCorrected.gpuMilliseconds + obliqueWrong.gpuMilliseconds
        let mismatchVerdict = MixedFXReferenceVerdict(footprintMatched: allMismatched <= Double(tolerance),
                                                     convergenceRMS: [0], convergenceTolerance: tolerance)
        let matchedVerdict = MixedFXReferenceVerdict(footprintMatched: allMatched <= Double(tolerance),
                                                     convergenceRMS: [Float(abs(fine - input)),
                                                                      Float(abs(gpuInput - expectedInput)),
                                                                      Float(abs(gpuCorrected - expectedInput)),
                                                                      Float(abs(gpuMismatch - expectedMismatch))],
                                                     convergenceTolerance: tolerance)
        let unconvergedVerdict = MixedFXReferenceVerdict(footprintMatched: true,
                                                         convergenceRMS: [Float(unconverged)],
                                                         convergenceTolerance: tolerance)
        guard abs(input - corrected) <= 1e-12, abs(lodInput - lodOutputCorrected) <= 1e-12,
              mismatch > Double(tolerance), abs(fine - input) <= Double(tolerance),
              abs(gpuInput - expectedInput) <= Double(tolerance),
              abs(gpuCorrected - expectedInput) <= Double(tolerance),
              abs(gpuMismatch - expectedMismatch) <= Double(tolerance),
              frontMatched <= Double(tolerance), obliqueMatched <= Double(tolerance),
              frontMismatch > 0.01, obliqueMismatch > 0.01,
              matchedVerdict.usable, !mismatchVerdict.usable, !unconvergedVerdict.usable else {
            throw RenderError.badCommand(String(format: "Known-frequency Street footprint control did not fail closed: analytic input/corrected/wrong %.6f/%.6f/%.6f, GPU input/corrected/wrong %.6f/%.6f/%.6f vs numerical %.6f/%.6f, front match/mismatch %.6f/%.6f, oblique %.6f/%.6f, 16-sample error %.6f, verdicts %@/%@/%@.",
                                                 input, corrected, mismatched, gpuInput, gpuCorrected, gpuMismatch,
                                                 expectedInput, expectedMismatch, frontMatched, frontMismatch,
                                                 obliqueMatched, obliqueMismatch, abs(fine - input),
                                                 matchedVerdict.usable ? "usable" : "rejected",
                                                 mismatchVerdict.usable ? "usable" : "rejected",
                                                 unconvergedVerdict.usable ? "usable" : "rejected"))
        }
        return MixedFXAnalyticFootprintControl(inputAverage: input, correctedOutputAverage: corrected,
                                               mismatchedOutputAverage: mismatched, coarseAverage: coarse,
                                               mediumAverage: medium, fineAverage: fine,
                                               expectedLOD: lodInput, gpuInputSample: gpuInput,
                                               gpuCorrectedOutputSample: gpuCorrected,
                                               gpuMismatchedSample: gpuMismatch,
                                               gpuExpectedInputSample: expectedInput,
                                               gpuExpectedMismatchedSample: expectedMismatch,
                                               gpuControlMilliseconds: gpuMilliseconds,
                                               matchedMaximumError: allMatched,
                                               mismatchedPeakError: allMismatched,
                                               obliqueMaximumError: obliqueMatched,
                                               obliqueMismatchedPeakError: obliqueMismatch)
    }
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
