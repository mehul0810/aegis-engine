import AegisCore
import AegisMetal
import Foundation
import Metal
import MetalFX
import simd

struct MixedFXCapture {
    let color: [SIMD4<Float16>]
    let engineMotion: [SIMD4<Float>]
    let scalerMotion: [SIMD2<Float16>]
    let reactive: [UInt8]
    let reconstructed: [SIMD4<Float16>]
    let resolved: [SIMD4<Float16>]?
    let resetControl: [SIMD4<Float16>]
    let gpuMilliseconds: Double
}

@available(macOS 14.4, *)
final class MixedFXHarness {
    static let width = 640, height = 360
    let renderer: StreetRenderer
    private let probe: RegisteredMeshMotionDiagnostic
    private let scaler: any MTLFXTemporalScaler
    private let reveal: HDRTemporalRevealPass?
    private let fresh: any MTLFXTemporalScaler
    private let bridge: any MTLComputePipelineState
    private let color: any MTLTexture
    private let depth: any MTLTexture
    private let motion: any MTLTexture
    private let reactive: any MTLTexture
    private let output: any MTLTexture
    private let resetOutput: any MTLTexture
    private let readbacks: [any MTLBuffer]
    static let reactiveStride = 768
    private var previous: RegisteredMeshMotionDiagnostic.Frame?
    private var previousShift: SIMD2<Float>?

    init(device: any MTLDevice, layout: StreetLayout, material: StreetFrontageMaterial, table: SceneMeshResourceTable, localReveal: Bool) throws {
        let width = Self.width, height = Self.height
        // Input textures, both output images, and host readbacks are bounded.
        // Opaque scaler allocation and scene resources are separate.
        let pixels = width * height
        let diagnosticBytes = pixels * RegisteredMeshMotionDiagnostic.SurfaceEncoding.packed.logicalBytesPerPixel
        let inputsAndReadbacks = pixels * (8 + 4 + 4 + 1 + 8 + 16 + 4)
        let outputAndReadbacks = pixels * (2 * 4 * 8 * 2)
        let correctionBytes = localReveal ? pixels * (33 + 32) : 0
        let bytes = correctionBytes + diagnosticBytes + inputsAndReadbacks + outputAndReadbacks + Self.reactiveStride * height
        guard MTLFXTemporalScalerDescriptor.supportsDevice(device), bytes <= 64 * 1024 * 1024,
              device.recommendedMaxWorkingSetSize == 0 || UInt64(bytes) <= device.recommendedMaxWorkingSetSize / 8
        else { throw RenderError.badCommand("Mixed MetalFX temporal scaler or resource budget unavailable") }
        reveal = localReveal ? try HDRTemporalRevealPass(device: device, inputWidth: width, inputHeight: height,
                                                          maximumTextureBytes: pixels * 33) : nil
        renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout,
                                      frontageMaterial: material, meshTable: table)
        probe = try RegisteredMeshMotionDiagnostic(device: device, width: width, height: height, encoding: .packed,
                                                    includeStaticProjections: true, validateStaticHistory: true,
                                                    staticHistorySampling: .conservativeSubpixel)
        let request = MTLFXTemporalScalerDescriptor()
        request.inputWidth = width; request.inputHeight = height
        request.outputWidth = width * 2; request.outputHeight = height * 2
        request.colorTextureFormat = .rgba16Float; request.depthTextureFormat = .depth32Float
        request.motionTextureFormat = .rg16Float; request.outputTextureFormat = .rgba16Float
        request.isReactiveMaskTextureEnabled = true; request.reactiveMaskTextureFormat = .r8Unorm
        request.isAutoExposureEnabled = false
        request.requiresSynchronousInitialization = true
        guard let effect = request.makeTemporalScaler(device: device),
              let control = request.makeTemporalScaler(device: device) else { throw RenderError.resources }
        scaler = effect; fresh = control
        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage, scale: Int = 1) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width * scale,
                                                                height: height * scale, mipmapped: false)
            info.storageMode = .private
            info.hazardTrackingMode = .tracked
            info.usage = usage
            guard let value = device.makeTexture(descriptor: info) else { throw RenderError.resources }
            return value
        }
        let read: MTLTextureUsage = localReveal ? .shaderRead : []
        color = try texture(.rgba16Float, [read, .renderTarget, effect.colorTextureUsage, control.colorTextureUsage])
        depth = try texture(.depth32Float, [read, .renderTarget, effect.depthTextureUsage, control.depthTextureUsage])
        motion = try texture(.rg16Float, [read, .shaderWrite, effect.motionTextureUsage, control.motionTextureUsage])
        reactive = try texture(.r8Unorm, [read, .shaderWrite, effect.reactiveTextureUsage, control.reactiveTextureUsage])
        output = try texture(.rgba16Float, [read, effect.outputTextureUsage], scale: 2)
        resetOutput = try texture(.rgba16Float, control.outputTextureUsage, scale: 2)
        var sizes = [width * height * 8, width * height * 16, width * height * 4, Self.reactiveStride * height,
                     width * height * 32, width * height * 32]
        if localReveal { sizes.append(pixels * 32) }
        readbacks = try sizes.map { bytes in
            guard let value = device.makeBuffer(length: bytes, options: .storageModeShared) else { throw RenderError.resources }
            return value
        }
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        kernel void prepare_mixed_fx(texture2d<float, access::read> source [[texture(0)]],
                                     texture2d<half, access::write> motion [[texture(1)]],
                                     texture2d<half, access::write> reactive [[texture(2)]],
                                     constant float2 &rasterDelta [[buffer(0)]],
                                     uint2 pixel [[thread_position_in_grid]]) {
            if (pixel.x >= motion.get_width() || pixel.y >= motion.get_height()) return;
            float4 sample = source.read(pixel);
            bool projected = sample.z == 1.0f && all(isfinite(sample));
            float2 velocity = projected ? sample.xy - rasterDelta : float2(0.0f);
            bool finiteVelocity = all(isfinite(velocity)) && all(abs(velocity) < 65500.0f);
            if (!finiteVelocity) velocity = float2(0.0f);
            bool valid = projected && sample.w == 1.0f && finiteVelocity;
            motion.write(half4(half2(velocity), 0.0h, 1.0h), pixel);
            reactive.write(half4(valid ? 0.0h : 1.0h), pixel);
        }
        """, options: nil)
        guard let function = library.makeFunction(name: "prepare_mixed_fx") else { throw RenderError.resources }
        bridge = try device.makeComputePipelineState(function: function)
    }

    func draw(_ scene: BoxSceneSnapshot, shift: SIMD2<Float>, cut: Bool = false) throws -> MixedFXCapture {
        let width = Self.width, height = Self.height
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        guard let command = renderer.queue.makeCommandBuffer(),
              let frame = renderer.encodeRegisteredMeshMotion(snapshot: scene, pass: pass, command: command,
                                                               diagnostic: probe, previous: cut ? nil : previous,
                                                               rasterShiftPixels: shift),
              let compute = command.makeComputeCommandEncoder() else { throw RenderError.resources }
        compute.setComputePipelineState(bridge)
        compute.setTexture(probe.texture, index: 0)
        compute.setTexture(motion, index: 1)
        compute.setTexture(reactive, index: 2)
        var delta = frame.hasPreviousFrame ? (previousShift ?? shift) - shift : .zero
        compute.setBytes(&delta, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        compute.dispatchThreads(.init(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        compute.endEncoding()
        // Capture the motion and reactive inputs before MetalFX consumes them so
        // the CPU bridge check observes the exact values submitted to the scaler.
        guard let inputCopy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        copyTexture(probe.texture, to: readbacks[1], stride: width * 16, using: inputCopy)
        copyTexture(motion, to: readbacks[2], stride: width * 4, using: inputCopy)
        copyTexture(reactive, to: readbacks[3], stride: Self.reactiveStride, using: inputCopy)
        inputCopy.endEncoding()
        encodeScaler(scaler, to: output, shift: shift, reset: !frame.hasPreviousFrame, command: command)
        let resolved = reveal?.encode(source: color, reconstructed: output, motion: motion,
                                      reactive: reactive, depth: depth, jitter: shift, reset: !frame.hasPreviousFrame, command: command)
        guard reveal == nil || resolved != nil else { throw RenderError.badCommand("Reveal correction rejected input") }
        guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        copyTexture(color, to: readbacks[0], stride: width * 8, using: copy)
        copyTexture(output, to: readbacks[4], stride: width * 16, using: copy)
        if let resolved { copyTexture(resolved, to: readbacks[6], stride: width * 16, using: copy) }
        copy.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed, command.gpuEndTime > command.gpuStartTime,
              let resetCommand = renderer.queue.makeCommandBuffer() else { throw RenderError.badCommand("Mixed MetalFX command failed") }
        encodeScaler(fresh, to: resetOutput, shift: shift, reset: true, command: resetCommand)
        guard let resetCopy = resetCommand.makeBlitCommandEncoder() else { throw RenderError.resources }
        copyTexture(resetOutput, to: readbacks[5], stride: width * 16, using: resetCopy)
        resetCopy.endEncoding()
        resetCommand.commit()
        resetCommand.waitUntilCompleted()
        guard resetCommand.status == .completed else { throw RenderError.badCommand("Mixed MetalFX reset control failed") }
        previous = frame
        previousShift = shift
        func read<T>(_ buffer: Int, _ type: T.Type) -> [T] {
            let count = readbacks[buffer].length / MemoryLayout<T>.stride
            let values = readbacks[buffer].contents().bindMemory(to: type, capacity: count)
            return Array(UnsafeBufferPointer(start: values, count: count))
        }
        return MixedFXCapture(color: read(0, SIMD4<Float16>.self), engineMotion: read(1, SIMD4<Float>.self),
                              scalerMotion: read(2, SIMD2<Float16>.self), reactive: read(3, UInt8.self),
                              reconstructed: read(4, SIMD4<Float16>.self),
                              resolved: resolved == nil ? nil : read(6, SIMD4<Float16>.self), resetControl: read(5, SIMD4<Float16>.self),
                              gpuMilliseconds: (command.gpuEndTime - command.gpuStartTime) * 1000)
    }

    private func encodeScaler(_ effect: any MTLFXTemporalScaler, to target: any MTLTexture, shift: SIMD2<Float>,
                              reset: Bool, command: any MTLCommandBuffer) {
        effect.colorTexture = color; effect.depthTexture = depth; effect.motionTexture = motion
        effect.reactiveMaskTexture = reactive; effect.outputTexture = target
        effect.inputContentWidth = Self.width; effect.inputContentHeight = Self.height
        effect.motionVectorScaleX = 1; effect.motionVectorScaleY = 1
        effect.jitterOffsetX = shift.x; effect.jitterOffsetY = shift.y
        effect.isDepthReversed = false; effect.preExposure = 1; effect.reset = reset
        effect.encode(commandBuffer: command)
    }

    private func copyTexture(_ texture: any MTLTexture, to buffer: any MTLBuffer, stride: Int,
                             using copy: any MTLBlitCommandEncoder) {
        copy.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: texture.width, height: texture.height, depth: 1), to: buffer,
                  destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: stride * texture.height)
    }
}

func mixedFXRGB(_ value: SIMD4<Float16>) -> SIMD3<Float> {
    SIMD3(Float(value.x), Float(value.y), Float(value.z))
}

private func mixedFXReferenceFootprintVerdict(matchedControl: MixedFXReferenceVerdict,
                                               wrongScaleControl: MixedFXReferenceVerdict,
                                               actualWrongScaleError: MixedFXImageError,
                                               tolerance: Float) -> MixedFXReferenceVerdict {
    let actualMismatchWasMeasured = actualWrongScaleError.count > 0
        && actualWrongScaleError.rms.isFinite && actualWrongScaleError.peak.isFinite
    let actualWrongScaleChangedOutput = actualMismatchWasMeasured
        && actualWrongScaleError.rms > tolerance
    return MixedFXReferenceVerdict(
        footprintMatched: matchedControl.usable && !wrongScaleControl.usable && actualWrongScaleChangedOutput,
        convergenceRMS: [0], convergenceTolerance: tolerance)
}

private func verifyDroppedFootprintScaleFailsClosed() throws {
    let tolerance: Float = 0.001
    let matched = MixedFXReferenceVerdict(footprintMatched: true, convergenceRMS: [0],
                                          convergenceTolerance: tolerance)
    let wrongScale = MixedFXReferenceVerdict(footprintMatched: false, convergenceRMS: [0],
                                             convergenceTolerance: tolerance)
    var droppedScaleError = MixedFXImageError()
    droppedScaleError.add(.zero)
    let droppedScaleVerdict = mixedFXReferenceFootprintVerdict(matchedControl: matched,
                                                               wrongScaleControl: wrongScale,
                                                               actualWrongScaleError: droppedScaleError,
                                                               tolerance: tolerance)
    let missingMeasurementVerdict = mixedFXReferenceFootprintVerdict(matchedControl: matched,
                                                                     wrongScaleControl: wrongScale,
                                                                     actualWrongScaleError: MixedFXImageError(),
                                                                     tolerance: tolerance)
    guard !droppedScaleVerdict.usable, !missingMeasurementVerdict.usable else {
        throw RenderError.badCommand("Dropped or missing actual reference scale control did not fail closed")
    }
}

struct MixedFXReferencePathFootprintControl {
    let error: MixedFXImageError
    let sampleCount: Int
    let logicalTransientBytes: Int
    let generationMilliseconds: Double
}

func mixedFXScaleControls(scaleMatches: Bool, footprintControl: MixedFXAnalyticFootprintControl,
                          pathControl: MixedFXReferencePathFootprintControl) -> (MixedFXReferenceVerdict, MixedFXReferenceVerdict) {
    let probeMatched = MixedFXReferenceVerdict(
        footprintMatched: scaleMatches && footprintControl.matchedMaximumError <= 0.001,
        convergenceRMS: [Float(footprintControl.matchedMaximumError)], convergenceTolerance: 0.001)
    let wrongScale = MixedFXReferenceVerdict(
        footprintMatched: footprintControl.mismatchedPeakError <= 0.001,
        convergenceRMS: [0], convergenceTolerance: 0.001)
    let actualFootprintVerdict = mixedFXReferenceFootprintVerdict(
        matchedControl: probeMatched, wrongScaleControl: wrongScale,
        actualWrongScaleError: pathControl.error, tolerance: 0.001)
    return (actualFootprintVerdict, wrongScale)
}

@available(macOS 14.4, *)
func measureReferencePathFootprint(device: any MTLDevice, layout: StreetLayout,
                                           material: StreetFrontageMaterial,
                                           table: SceneMeshResourceTable,
                                           snapshot: BoxSceneSnapshot,
                                           revealed: [Int]) throws -> MixedFXReferencePathFootprintControl {
    let started = ProcessInfo.processInfo.systemUptime
    // Increase only the control material's repetition rate so this tiny render
    // crosses a known mip boundary through encodeBoxRasterReference itself.
    guard let controlMaterial = StreetFrontageMaterial(
        buildingIndex: material.buildingIndex, baseColor: material.baseColor,
        metallicRoughnessMap: material.metallicRoughnessMap, factors: material.factors,
        metersPerTile: 1.0, tile: material.tile) else { throw RenderError.resources }
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout,
                                      frontageMaterial: controlMaterial, meshTable: table)
    let width = 256, height = 144, sourceWidth = MixedFXHarness.width * 2
    let pixels = Array(Set(revealed.map { index in
        let x = (index % sourceWidth) * width / sourceWidth
        let y = (index / sourceWidth) * height / (MixedFXHarness.height * 2)
        return y * width + x
    })).sorted()
    guard pixels.count > 100 else { throw RenderError.badCommand("Actual reference-path footprint control lost its reveal mask") }
    let oracle = try MixedFXImageReference(renderer: renderer, width: width, height: height,
                                            inputWidth: width / 2, inputHeight: height / 2,
                                            pixels: pixels)
    var matched = try oracle.mean(scene: snapshot, grid: 1)
    var mismatched = try oracle.mean(scene: snapshot, grid: 1, textureFootprintScale: .one)
    let error = oracle.difference(matched, mismatched, selected: Array(pixels.indices))
    matched.removeAll(keepingCapacity: false)
    mismatched.removeAll(keepingCapacity: false)
    guard error.count == pixels.count else {
        throw RenderError.badCommand("Actual reference-path footprint control returned incomplete samples")
    }
    return MixedFXReferencePathFootprintControl(
        error: error, sampleCount: error.count, logicalTransientBytes: oracle.logicalTransientBytes,
        generationMilliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000)
}

@available(macOS 14.4, *)
private final class MixedFXEvidence {
    private static let maximumBytes = 96 * 1024 * 1024
    private let directory: URL
    private var writtenBytes = 0
    private var fixtures = [[String: Any]]()

    init(directory: URL) throws {
        guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw RenderError.badCommand("MetalFX evidence directory must already exist")
        }
        let stems = ["front", "oblique"]
        let suffixes = ["input.rgba16f", "reset.rgba16f", "temporal.rgba16f", "input.ppm",
                        "current-only.ppm", "reset.ppm", "temporal.ppm", "reference-sparse.ppm", "samples.csv"]
        let names = stems.flatMap { stem in suffixes.map { "\(stem)-\($0)" } } + ["manifest.json"]
        guard names.allSatisfy({ !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }) else {
            throw RenderError.badCommand("MetalFX evidence directory already contains a reserved output name")
        }
        self.directory = directory
    }

    private func write(_ data: Data, name: String) throws {
        guard data.count <= Self.maximumBytes - writtenBytes else {
            throw RenderError.badCommand("MetalFX evidence exceeded its 96 MiB output budget")
        }
        try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        writtenBytes += data.count
    }

    private func rawHalf(_ pixels: [SIMD4<Float16>]) -> Data {
        pixels.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: UnsafeRawPointer(base), count: buffer.count * MemoryLayout<SIMD4<Float16>>.stride)
        }
    }

    private func ppm(width: Int, height: Int, pixel: (Int) -> SIMD3<Float>) -> Data {
        var data = Data("P6\n\(width) \(height)\n255\n".utf8)
        data.reserveCapacity(data.count + width * height * 3)
        for index in 0..<(width * height) {
            let color = pixel(index)
            data.append(Self.sRGB(color.x))
            data.append(Self.sRGB(color.y))
            data.append(Self.sRGB(color.z))
        }
        return data
    }

    private static func sRGB(_ linear: Float) -> UInt8 {
        let finite = linear.isFinite ? max(0, linear) : 0
        let mapped = finite / (1 + finite)
        let value = mapped <= 0.0031308 ? 12.92 * mapped : 1.055 * pow(mapped, 1 / 2.4) - 0.055
        return UInt8((max(0, min(1, value)) * 255).rounded())
    }

    func writeCapture(oblique: Bool, frame: MixedFXCapture, reference: [SIMD3<Float>],
                      revealed: [Int], selected: [Int], shift: SIMD2<Float>, referenceUsable: Bool,
                      referenceGenerationMS: Double, referenceError: Float, coarseError: Float,
                      intermediateError: Float, referencePeak: Float,
                      referencePathWrongScaleRMS: Float, referencePathWrongScalePeak: Float,
                      referencePathSampleCount: Int, referencePathLogicalBytes: Int,
                      referencePathGenerationMS: Double) throws {
        let stem = oblique ? "oblique" : "front"
        let inputWidth = MixedFXHarness.width, inputHeight = MixedFXHarness.height
        let width = inputWidth * 2, height = inputHeight * 2
        try write(rawHalf(frame.color), name: "\(stem)-input.rgba16f")
        try write(rawHalf(frame.resetControl), name: "\(stem)-reset.rgba16f")
        try write(rawHalf(frame.reconstructed), name: "\(stem)-temporal.rgba16f")
        try write(ppm(width: inputWidth, height: inputHeight) { mixedFXRGB(frame.color[$0]) },
                  name: "\(stem)-input.ppm")
        try write(ppm(width: width, height: height) {
            mixedFXBilinear(frame.color, width: inputWidth, height: inputHeight, outputPixel: $0, shift: shift)
        }, name: "\(stem)-current-only.ppm")
        try write(ppm(width: width, height: height) { mixedFXRGB(frame.resetControl[$0]) },
                  name: "\(stem)-reset.ppm")
        try write(ppm(width: width, height: height) { mixedFXRGB(frame.reconstructed[$0]) },
                  name: "\(stem)-temporal.ppm")
        var sparse = Data("P6\n\(width) \(height)\n255\n".utf8)
        let headerCount = sparse.count
        sparse.append(Data(repeating: 0, count: width * height * 3))
        var csv = "output_x,output_y,reference_r,reference_g,reference_b,current_only_r,current_only_g,current_only_b,reset_r,reset_g,reset_b,temporal_r,temporal_g,temporal_b\n"
        for index in selected {
            guard revealed.indices.contains(index), reference.indices.contains(index) else {
                throw RenderError.badCommand("MetalFX evidence sample index escaped the frozen mask")
            }
            let outputPixel = revealed[index]
            let referenceColor = reference[index]
            let currentColor = mixedFXBilinear(frame.color, width: inputWidth, height: inputHeight,
                                               outputPixel: outputPixel, shift: shift)
            let resetColor = mixedFXRGB(frame.resetControl[outputPixel])
            let temporalColor = mixedFXRGB(frame.reconstructed[outputPixel])
            let red = outputPixel % width, green = outputPixel / width
            let offset = headerCount + (green * width + red) * 3
            sparse[offset] = Self.sRGB(referenceColor.x)
            sparse[offset + 1] = Self.sRGB(referenceColor.y)
            sparse[offset + 2] = Self.sRGB(referenceColor.z)
            csv += String(format: "%d,%d,%.7g,%.7g,%.7g,%.7g,%.7g,%.7g,%.7g,%.7g,%.7g,%.7g,%.7g,%.7g\n",
                          red, green, referenceColor.x, referenceColor.y, referenceColor.z,
                          currentColor.x, currentColor.y, currentColor.z,
                          resetColor.x, resetColor.y, resetColor.z,
                          temporalColor.x, temporalColor.y, temporalColor.z)
        }
        try write(sparse, name: "\(stem)-reference-sparse.ppm")
        try write(Data(csv.utf8), name: "\(stem)-samples.csv")
        fixtures.append([
            "name": oblique ? "oblique-asymmetric" : "front-checker",
            "frameIndex": 5, "shiftPixels": [shift.x, shift.y],
            "inputDimensions": [inputWidth, inputHeight], "outputDimensions": [width, height],
            "maskPixelCount": selected.count,
            "maskFingerprintFNV1a": mixedFXMaskFingerprint(selected.map { revealed[$0] }),
            "referenceUsableAtRecoveryPlus2": referenceUsable,
            "referenceGenerationMilliseconds": referenceGenerationMS,
            "convergenceRMS": ["4to8": coarseError, "8to16": intermediateError, "16to32": referenceError],
            "convergencePeak16to32": referencePeak,
            "actualReferencePathWrongScaleRMS": referencePathWrongScaleRMS,
            "actualReferencePathWrongScalePeak": referencePathWrongScalePeak,
            "actualReferencePathControlSamples": referencePathSampleCount,
            "actualReferencePathControlLogicalBytes": referencePathLogicalBytes,
            "actualReferencePathControlGenerationMilliseconds": referencePathGenerationMS,
            "actualReferencePathControlMetersPerTile": 1.0,
            "actualReferencePathControlOutputDimensions": [256, 144],
            "outputs": ["\(stem)-input.rgba16f", "\(stem)-reset.rgba16f", "\(stem)-temporal.rgba16f",
                        "\(stem)-input.ppm", "\(stem)-current-only.ppm", "\(stem)-reset.ppm",
                        "\(stem)-temporal.ppm", "\(stem)-reference-sparse.ppm", "\(stem)-samples.csv"]
        ])
    }

    func updateReferenceVerdict(oblique: Bool, usable: Bool) {
        let name = oblique ? "oblique-asymmetric" : "front-checker"
        guard let index = fixtures.lastIndex(where: { ($0["name"] as? String) == name }) else { return }
        fixtures[index]["referenceUsableOverall"] = usable
    }

    func finish(buildRevision: String, device: String, temporalSupported: Bool,
                spatialSupported: Bool, qualityAccepted: Bool?) throws {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let manifest: [String: Any] = [
            "schemaVersion": 1, "buildRevision": buildRevision,
            "device": device, "physicalMemoryBytes": ProcessInfo.processInfo.physicalMemory,
            "macOSVersion": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "metalFXTemporalAvailable": temporalSupported, "metalFXSpatialAvailable": spatialSupported,
            "hardwareTiers": [["tier": "current_device", "testedHere": true]],
            "qualityAccepted": qualityAccepted as Any? ?? NSNull(),
            "sampling": ["outputResolution": [1280, 720], "inputResolution": [640, 360],
                         "referenceGrids": [4, 8, 16, 32], "jitter": "centered Cartesian stratification",
                         "textureFootprintScale": [2, 2], "frozenTolerance": "max(0.001, 0.1 * current-only RGB RMS)",
                         "maximumRevealPixels": 32768, "maximumReadbackBytes": 7372800,
                         "maximumReferenceRenders": 1378,
                         "maximumReferencePixelSamples": 45154304,
                         "maximumOracleLogicalBytesPerFixture": 32 * 1024 * 1024],
            "fixtureInputs": [
                "8 serial frames; actor z=-0.68 for frames 0–2 then z=0.68 for 3–6; frame 7 camera cut",
                "front material is 64×64 4-pixel checker; oblique material is 64×64 asymmetric checker",
                "camera base eye=(2,2.2,pan+viewpoint), target=(9,2.2,pan); oblique viewpoint=-1.5",
                "pattern generation: Benchmarks/GPU/MixedTemporalReference.swift mixedFixture(oblique:)",
                "jitter sequence: Benchmarks/GPU/MixedMetalFXReference.swift mixedShifts"
            ],
            "fixtures": fixtures, "evidenceBytes": writtenBytes, "evidenceBudgetBytes": Self.maximumBytes,
            "imageEncoding": "PPM previews use Reinhard then sRGB; reference-sparse images color only the frozen reference samples",
            "rawEncoding": "native little-endian RGBA16Float bytes"
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try write(data, name: "manifest.json")
        print("Saved \(writtenBytes) bytes of bounded MetalFX inputs, images, samples and manifest to \(directory.path).")
    }
}

func mixedFXActor(_ value: SIMD4<Float16>) -> Bool {
    Float(value.x) > Float(value.y) * 2 + 0.05
}

func mixedFXMaskFingerprint(_ pixels: [Int]) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for pixel in pixels {
        for shift in stride(from: 0, through: 24, by: 8) {
            hash ^= UInt64((pixel >> shift) & 0xff)
            hash &*= 0x100000001b3
        }
    }
    return String(format: "%016llx", hash)
}

@available(macOS 14.4, *)
func checkMixedFXMotion(_ frame: MixedFXCapture, delta: SIMD2<Float>) throws -> Int {
    let width = MixedFXHarness.width
    var paired = 0
    for pixel in frame.engineMotion.indices {
        let source = frame.engineMotion[pixel]
        let vector = frame.scalerMotion[pixel]
        let velocity = source.z == 1 ? SIMD2(source.x, source.y) - delta : .zero
        let expected = SIMD2(Float16(velocity.x), Float16(velocity.y))
        let mask = frame.reactive[pixel / width * MixedFXHarness.reactiveStride + pixel % width]
        guard vector == expected, mask == (source.z == 1 && source.w == 1 ? 0 : 255) else {
            throw RenderError.badCommand("Mixed MetalFX input bridge disagreed at pixel \(pixel): source \(source), delta \(delta), GPU vector \(vector), expected \(expected), mask \(mask)")
        }
        if mask == 0 { paired += 1 }
    }
    return paired
}

func runMixedMetalFXReference(compareImageQuality: Bool = false, localReveal: Bool = false, evidenceDirectory: URL? = nil) throws {
    guard #available(macOS 14.4, *), let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    let build = ProcessInfo.processInfo.environment["AEGIS_BUILD_REVISION"] ?? "not supplied"
    let temporalSupported = MTLFXTemporalScalerDescriptor.supportsDevice(device)
    let spatialSupported = MTLFXSpatialScalerDescriptor.supportsDevice(device)
    print("Build revision: \(build). Metal device: \(device.name). MetalFX temporal: \(temporalSupported ? "available" : "unavailable"); spatial: \(spatialSupported ? "available" : "unavailable").")
    guard temporalSupported else { throw RenderError.badCommand("Current Metal device does not support the temporal scaler required by this benchmark") }
    if compareImageQuality { try verifyDroppedFootprintScaleFailsClosed() }
    if localReveal {
        guard compareImageQuality, evidenceDirectory == nil else { throw RenderError.badCommand("Separate raw evidence required") }
        print("Local HDR reveal correction enabled. Raw MetalFX scored separately.")
    }
    let evidence = try evidenceDirectory.map(MixedFXEvidence.init)
    let front = try runMixedMetalFXTrial(device: device, oblique: false, compareImageQuality: compareImageQuality,
                                         evidence: evidence, localReveal: localReveal)
    if compareImageQuality {
        let oblique = try runMixedMetalFXTrial(device: device, oblique: true, compareImageQuality: true,
                                              evidence: evidence, localReveal: localReveal)
        let passed = front && oblique
        try evidence?.finish(buildRevision: build, device: device.name,
                             temporalSupported: temporalSupported, spatialSupported: spatialSupported,
                             qualityAccepted: passed)
        if localReveal {
            print(passed ? "Local reveal correction passed both fixtures." : "Local reveal correction rejected.")
            guard passed else { throw RenderError.badCommand("Local reveal quality gate rejected") }
            return
        }
        print(passed ? "Mixed MetalFX passed the reveal quality gates on both fixtures."
                     : "Mixed MetalFX rejected by the reveal quality gate. Runtime defaults remain unchanged.")
        guard passed else { throw RenderError.badCommand("Mixed MetalFX reference verdict or reveal quality gate rejected") }
    } else {
        try evidence?.finish(buildRevision: build, device: device.name,
                             temporalSupported: temporalSupported, spatialSupported: spatialSupported,
                             qualityAccepted: nil)
    }
}

@available(macOS 14.4, *)
private func runMixedMetalFXTrial(device: any MTLDevice, oblique: Bool, compareImageQuality: Bool,
                                  evidence: MixedFXEvidence?, localReveal: Bool) throws -> Bool {
    let (layout, material, table, handle) = try mixedFixture(oblique: oblique)
    let experiment = try MixedFXHarness(device: device, layout: layout, material: material, table: table, localReveal: localReveal)
    let footprintControl: MixedFXAnalyticFootprintControl?
    if compareImageQuality {
        let control = try MixedFXAnalyticFootprintControl.run(renderer: experiment.renderer)
        footprintControl = control
        print(String(format: "Known-frequency cosine control through Street.metal frontage sampler (%@ fixture): expected LOD %.3f; analytic input/corrected/wrong averages %.6f/%.6f/%.6f; GPU center samples input/corrected/wrong %.6f/%.6f/%.6f against numerical mip values %.6f/%.6f; correct-footprint max error %.6f, deliberate wrong-scale peak error %.6f; 2D oblique control max/mismatch %.6f/%.6f; GPU probe total %.4f ms. Midpoint 1→2 error %.6f, 16-sample analytic error %.6f. Wrong-scale and unconverged verdicts rejected.",
                     oblique ? "oblique" : "front", control.expectedLOD, control.inputAverage,
                     control.correctedOutputAverage, control.mismatchedOutputAverage,
                     control.gpuInputSample, control.gpuCorrectedOutputSample, control.gpuMismatchedSample,
                     control.gpuExpectedInputSample, control.gpuExpectedMismatchedSample,
                     control.matchedMaximumError, control.mismatchedPeakError,
                     control.obliqueMaximumError, control.obliqueMismatchedPeakError,
                     control.gpuControlMilliseconds, abs(control.coarseAverage - control.mediumAverage),
                     abs(control.fineAverage - control.inputAverage)))
    } else {
        footprintControl = nil
    }
    let width = MixedFXHarness.width, height = MixedFXHarness.height
    let outWidth = width * 2
    print("\(device.name), mixed MetalFX temporal encode at \(width) × \(height) to \(outWidth) × \(height * 2).")
    let viewpoint: Float = oblique ? -1.5 : 0
    func scene(_ actor: Float, pan: Float) throws -> BoxSceneSnapshot {
        guard let placement = BoxSceneSnapshot.MeshPlacement(translation: [6, 2.2, actor], resource: handle,
                                                               actorID: .init(rawValue: 1)),
              let snapshot = BoxSceneSnapshot(eye: [2, 2.2, pan + viewpoint], target: [9, 2.2, pan],
                                               boxes: [], meshPlacements: [placement]) else { throw RenderError.resources }
        return snapshot
    }
    var previousShift: SIMD2<Float>?
    var previousColor: [SIMD4<Float16>]?
    var revealed: [Int] = []
    var referenceSampleIndices: [Int] = []
    var times: [Double] = []
    var reference: [SIMD3<Float>] = []
    var convergence = MixedFXImageError()
    var coarseConvergence = MixedFXImageError()
    var intermediateConvergence = MixedFXImageError()
    var referencePathFootprintControl: MixedFXReferencePathFootprintControl?
    var referenceFootprintMatched = false
    var referenceConverged = false
    var referenceGenerationMS: Double?
    var passesQuality = true
    for index in 0..<8 {
        let shift = mixedShifts[index % mixedShifts.count]
        let actor: Float = index < 3 ? -0.68 : 0.68
        let snapshot = try scene(actor, pan: index == 7 ? 0.3 : 0)
        let frame = try experiment.draw(snapshot, shift: shift, cut: index == 7)
        func finite(_ color: SIMD4<Float16>) -> Bool {
            color.x.isFinite && color.y.isFinite && color.z.isFinite && color.w.isFinite
        }
        let candidate = frame.resolved ?? frame.reconstructed
        guard candidate.allSatisfy(finite), frame.reconstructed.allSatisfy(finite), frame.resetControl.allSatisfy(finite) else {
            throw RenderError.badCommand("Mixed MetalFX returned nonfinite HDR color")
        }
        let delta = index == 7 ? .zero : (previousShift ?? shift) - shift
        let paired = try checkMixedFXMotion(frame, delta: delta)
        times.append(frame.gpuMilliseconds)
        if index == 0 || index == 7 {
            guard paired == 0, frame.reconstructed == frame.resetControl, candidate == frame.reconstructed else {
                throw RenderError.badCommand("Mixed MetalFX reset disagreed with identical-input reset control")
            }
        }
        if index == 1 {
            let maximum = frame.engineMotion.indices.reduce(Float.zero) { count, pixel in
                guard frame.engineMotion[pixel].z == 1 else { return count }
                let v = frame.scalerMotion[pixel]
                return max(count, simd_length(SIMD2(Float(v.x), Float(v.y))))
            }
            guard paired > 100, maximum < 1 / Float(256) else {
                throw RenderError.badCommand("Stationary mixed scene: \(paired) accepted samples, maximum unjittered velocity \(maximum) px")
            }
            print("Stationary control: \(paired) accepted input samples, maximum \(maximum) px after jitter removal.")
        }
        if index == 3, let previousColor {
            for pixel in frame.engineMotion.indices {
                let v = frame.engineMotion[pixel]
                guard v.z == 1, !mixedFXActor(frame.color[pixel]) else { continue }
                let x = Int(floor(Float(pixel % width) + v.x + 0.5))
                let y = Int(floor(Float(pixel / width) + v.y + 0.5))
                guard (0..<width).contains(x), (0..<height).contains(y), mixedFXActor(previousColor[y * width + x]) else { continue }
                guard frame.reactive[pixel / width * MixedFXHarness.reactiveStride + pixel % width] == 255 else {
                    throw RenderError.badCommand("Newly revealed mixed input was not reactive")
                }
                // Track output pixel centers on the stationary wall for the recovery tail.
                revealed.append((pixel / width * 2 + 1) * outWidth + (pixel % width * 2 + 1))
            }
            guard revealed.count > 100 else { throw RenderError.badCommand("Mixed MetalFX reveal lacked samples") }
            print("Reveal: \(revealed.count) wall samples projected behind the prior rigid actor; all marked reactive. Frozen mask FNV-1a \(mixedFXMaskFingerprint(revealed)).")
            if compareImageQuality {
                let pathControl = try measureReferencePathFootprint(device: device, layout: layout,
                                                                    material: material, table: table,
                                                                    snapshot: snapshot, revealed: revealed)
                referencePathFootprintControl = pathControl
                let oracle = try MixedFXImageReference(renderer: experiment.renderer, width: outWidth, height: height * 2,
                                                        inputWidth: width, inputHeight: height, pixels: revealed)
                let expectedScale = SIMD2(Float(outWidth) / Float(width), Float(height * 2) / Float(height))
                let scaleMatches = oracle.textureFootprintScale == expectedScale
                guard let footprintControl else { throw RenderError.badCommand("Known-frequency footprint control was not run") }
                let (actualFootprintVerdict, wrongScale) = mixedFXScaleControls(
                    scaleMatches: scaleMatches, footprintControl: footprintControl, pathControl: pathControl)
                let referenceStarted = ProcessInfo.processInfo.systemUptime
                var maskReference = try oracle.mean(scene: snapshot, grid: 4)
                // Freeze one wall-only subset from a deterministic reference pass
                // and reuse those exact output pixels at every density and candidate.
                referenceSampleIndices = maskReference.indices.filter {
                    maskReference[$0].x <= maskReference[$0].y * 2 + 0.05
                }
                guard referenceSampleIndices.count > 100 else {
                    throw RenderError.badCommand("Mixed MetalFX reference lacked revealed wall samples")
                }
                maskReference.removeAll(keepingCapacity: false)
                var grid4 = try oracle.mean(scene: snapshot, grid: 4)
                var grid8 = try oracle.mean(scene: snapshot, grid: 8)
                coarseConvergence = oracle.difference(grid4, grid8, selected: referenceSampleIndices)
                grid4.removeAll(keepingCapacity: false)
                var grid16 = try oracle.mean(scene: snapshot, grid: 16)
                intermediateConvergence = oracle.difference(grid8, grid16, selected: referenceSampleIndices)
                grid8.removeAll(keepingCapacity: false)
                reference = try oracle.mean(scene: snapshot, grid: 32)
                convergence = oracle.difference(grid16, reference, selected: referenceSampleIndices)
                grid16.removeAll(keepingCapacity: false)
                referenceGenerationMS = (ProcessInfo.processInfo.systemUptime - referenceStarted) * 1000
                if !actualFootprintVerdict.usable {
                    referenceFootprintMatched = false
                    passesQuality = false
                    print(String(format: "Reference verdict unusable: output/input scale %@; helper-control error %.6f; synthetic wrong-scale peak %.6f; actual encodeBoxRasterReference wrong-scale RMS/peak %.6f/%.6f across %d samples; verdicts %@/%@.",
                                 scaleMatches ? "2×/2×" : "mismatch", footprintControl.matchedMaximumError,
                                 footprintControl.mismatchedPeakError, pathControl.error.rms,
                                 pathControl.error.peak, pathControl.sampleCount,
                                 wrongScale.usable ? "incorrectly usable" : "rejected",
                                 actualFootprintVerdict.usable ? "incorrectly usable" : "rejected"))
                } else {
                    referenceFootprintMatched = true
                    referenceConverged = intermediateConvergence.rms < coarseConvergence.rms
                        && convergence.rms < intermediateConvergence.rms
                    print(String(format: "%@ reference generation %.1f ms; output-space convention 1280×720, corrected texture gradients × %.1f/×%.1f, centered Cartesian jitter; logical temporary budget %.2f MiB. Frozen wall mask %d samples, FNV-1a %@. Density error 4→8 RMS/peak %.6f/%.6f; 8→16 %.6f/%.6f; 16→32 %.6f/%.6f. Actual encodeBoxRasterReference wrong-scale RMS/peak %.6f/%.6f, %d samples, control tile %.2f m.",
                                 oblique ? "Oblique asymmetric" : "Front checker", referenceGenerationMS ?? 0,
                                 oracle.textureFootprintScale.x, oracle.textureFootprintScale.y,
                                 Double(oracle.logicalTransientBytes) / 1_048_576, referenceSampleIndices.count,
                                 mixedFXMaskFingerprint(referenceSampleIndices.map { revealed[$0] }),
                                 coarseConvergence.rms, coarseConvergence.peak,
                                 intermediateConvergence.rms, intermediateConvergence.peak,
                                 convergence.rms, convergence.peak,
                                 pathControl.error.rms, pathControl.error.peak, pathControl.sampleCount, 1.0))
                }
            }
        }
        if (3...6).contains(index) {
            var maxDelta: Float = 0, sum: Float = 0
            for pixel in revealed {
                let difference = simd_length_squared(mixedFXRGB(frame.reconstructed[pixel]) - mixedFXRGB(frame.resetControl[pixel]))
                maxDelta = max(maxDelta, sqrt(difference))
                sum += difference
            }
            let rms = sqrt(sum / Float(revealed.count * 3))
            print(String(format: "Reveal +%d raw vs identical-input reset RGB RMS %.6f, peak RGB distance %.6f.",
                         index - 3, rms, maxDelta))
        }
        if compareImageQuality, (3...6).contains(index) {
            var rawError = MixedFXImageError(), scalerError = MixedFXImageError(), resetError = MixedFXImageError(), bilinearError = MixedFXImageError()
            for index in referenceSampleIndices {
                let target = reference[index]
                let pixel = revealed[index]
                rawError.add(mixedFXRGB(frame.reconstructed[pixel]) - target)
                scalerError.add(mixedFXRGB(candidate[pixel]) - target)
                resetError.add(mixedFXRGB(frame.resetControl[pixel]) - target)
                bilinearError.add(mixedFXBilinear(frame.color, width: width, height: height, outputPixel: pixel, shift: shift) - target)
            }
            let convergenceTolerance = max(0.001, bilinearError.rms * 0.1)
            let verdict = MixedFXReferenceVerdict(footprintMatched: referenceFootprintMatched,
                                                  convergenceRMS: [convergence.rms],
                                                  convergenceTolerance: convergenceTolerance)
            let converging = intermediateConvergence.rms < coarseConvergence.rms
                && convergence.rms < intermediateConvergence.rms
            if !verdict.usable || !converging {
                passesQuality = false
                referenceConverged = false
                print(String(format: "Reveal +%d reference verdict unusable: convergence tolerance %.6f; 4→8 RMS %.6f, 8→16 %.6f, 16→32 %.6f. Temporal/reset/current-only image errors withheld.",
                             index - 3, convergenceTolerance, coarseConvergence.rms,
                             intermediateConvergence.rms, convergence.rms))
            } else {
                if localReveal {
                    print(String(format: "Raw MetalFX +%d RMS %.8f peak %.8f; correction RMS %.8f peak %.8f",
                                 index - 3, rawError.rms, rawError.peak, scalerError.rms, scalerError.peak))
                }
                let improves = scalerError.rms <= bilinearError.rms
                let controlled = scalerError.rms <= resetError.rms + convergence.rms
                    && scalerError.peak <= resetError.peak + convergence.peak
                passesQuality = passesQuality && improves && controlled
                print(String(format: "Reveal +%d errors vs converged 32× reference [current-only/reset/temporal] RMS %.6f / %.6f / %.6f, peak %.6f / %.6f / %.6f; preserved gates RMS tolerance %.6f and reference-error bounds %.6f/%.6f. %@",
                             index - 3, bilinearError.rms, resetError.rms, scalerError.rms,
                             bilinearError.peak, resetError.peak, scalerError.peak,
                             convergenceTolerance, convergence.rms, convergence.peak,
                             improves && controlled ? "Accepted." : "Rejected."))
            }
        }
        if compareImageQuality, index == 5, let evidence {
            guard let referencePathFootprintControl else {
                throw RenderError.badCommand("Actual reference-path footprint control was not retained")
            }
            try evidence.writeCapture(oblique: oblique, frame: frame, reference: reference,
                                      revealed: revealed, selected: referenceSampleIndices, shift: shift,
                                      referenceUsable: referenceFootprintMatched && referenceConverged,
                                      referenceGenerationMS: referenceGenerationMS ?? 0,
                                      referenceError: convergence.rms,
                                      coarseError: coarseConvergence.rms,
                                      intermediateError: intermediateConvergence.rms,
                                      referencePeak: convergence.peak,
                                      referencePathWrongScaleRMS: referencePathFootprintControl.error.rms,
                                      referencePathWrongScalePeak: referencePathFootprintControl.error.peak,
                                      referencePathSampleCount: referencePathFootprintControl.sampleCount,
                                      referencePathLogicalBytes: referencePathFootprintControl.logicalTransientBytes,
                                      referencePathGenerationMS: referencePathFootprintControl.generationMilliseconds)
        }
        previousShift = shift
        previousColor = frame.color
    }
    if compareImageQuality {
        evidence?.updateReferenceVerdict(oblique: oblique,
                                         usable: referenceFootprintMatched && referenceConverged)
    }
    guard let stats = FrameStatistics(milliseconds: times) else { throw RenderError.resources }
    print(String(format: "Eight serial commands with input/output readback, GPU p50/p95 %.4f/%.4f ms.",
                 stats.medianMilliseconds, stats.p95Milliseconds))
    if compareImageQuality {
        print(String(format: "Reference status for %@ fixture: %@. Oracle generation %.1f ms; runtime timings above exclude the oracle.",
                     oblique ? "oblique asymmetric" : "front checker",
                     referenceFootprintMatched && referenceConverged ? "usable; density convergence evaluated independently" : "unusable",
                     referenceGenerationMS ?? 0))
    }
    print("Mixed MetalFX input and reset controls passed. Reveal differences measure history sensitivity on this fixture.")
    return passesQuality
}
