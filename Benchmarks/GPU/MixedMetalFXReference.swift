import AegisCore
import AegisMetal
import Foundation
import Metal
import MetalFX
import simd

private struct MixedFXCapture {
    let color: [SIMD4<Float16>]
    let engineMotion: [SIMD4<Float>]
    let scalerMotion: [SIMD2<Float16>]
    let reactive: [UInt8]
    let reconstructed: [SIMD4<Float16>]
    let resetControl: [SIMD4<Float16>]
    let gpuMilliseconds: Double
}

@available(macOS 14.4, *)
private final class MixedFXHarness {
    static let width = 640, height = 360
    let renderer: StreetRenderer
    private let probe: RegisteredMeshMotionDiagnostic
    private let scaler: any MTLFXTemporalScaler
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

    init(device: any MTLDevice, layout: StreetLayout, material: StreetFrontageMaterial, table: SceneMeshResourceTable) throws {
        let width = Self.width, height = Self.height
        // Input textures, both output images, and host readbacks are bounded.
        // Opaque scaler allocation and scene resources are separate.
        let pixels = width * height
        let diagnosticBytes = pixels * RegisteredMeshMotionDiagnostic.SurfaceEncoding.packed.logicalBytesPerPixel
        let inputsAndReadbacks = pixels * (8 + 4 + 4 + 1 + 8 + 16 + 4)
        let outputAndReadbacks = pixels * (2 * 4 * 8 * 2)
        let bytes = diagnosticBytes + inputsAndReadbacks + outputAndReadbacks + Self.reactiveStride * height
        guard MTLFXTemporalScalerDescriptor.supportsDevice(device), bytes <= 64 * 1024 * 1024,
              device.recommendedMaxWorkingSetSize == 0 || UInt64(bytes) <= device.recommendedMaxWorkingSetSize / 8
        else { throw RenderError.badCommand("Mixed MetalFX temporal scaler or resource budget unavailable") }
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
        color = try texture(.rgba16Float, [.renderTarget, effect.colorTextureUsage, control.colorTextureUsage])
        depth = try texture(.depth32Float, [.renderTarget, effect.depthTextureUsage, control.depthTextureUsage])
        motion = try texture(.rg16Float, [.shaderWrite, effect.motionTextureUsage, control.motionTextureUsage])
        reactive = try texture(.r8Unorm, [.shaderWrite, effect.reactiveTextureUsage, control.reactiveTextureUsage])
        output = try texture(.rgba16Float, effect.outputTextureUsage, scale: 2)
        resetOutput = try texture(.rgba16Float, control.outputTextureUsage, scale: 2)
        let sizes = [width * height * 8, width * height * 16, width * height * 4, Self.reactiveStride * height,
                     width * height * 32, width * height * 32]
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
        encodeScaler(scaler, to: output, shift: shift, reset: !frame.hasPreviousFrame, command: command)
        guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        let textures = [color, probe.texture, motion, reactive, output]
        let strides = [width * 8, width * 16, width * 4, Self.reactiveStride, width * 16]
        for index in textures.indices { copyTexture(textures[index], to: readbacks[index], stride: strides[index], using: copy) }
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
                              reconstructed: read(4, SIMD4<Float16>.self), resetControl: read(5, SIMD4<Float16>.self),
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

private func mixedFXRGB(_ value: SIMD4<Float16>) -> SIMD3<Float> {
    SIMD3(Float(value.x), Float(value.y), Float(value.z))
}

private func mixedFXActor(_ value: SIMD4<Float16>) -> Bool {
    Float(value.x) > Float(value.y) * 2 + 0.05
}

@available(macOS 14.4, *)
private func checkMixedFXMotion(_ frame: MixedFXCapture, delta: SIMD2<Float>) throws -> Int {
    let width = MixedFXHarness.width
    var paired = 0
    for pixel in frame.engineMotion.indices {
        let source = frame.engineMotion[pixel]
        let vector = frame.scalerMotion[pixel]
        let velocity = source.z == 1 ? SIMD2(source.x, source.y) - delta : .zero
        let expected = SIMD2(Float16(velocity.x), Float16(velocity.y))
        let mask = frame.reactive[pixel / width * MixedFXHarness.reactiveStride + pixel % width]
        guard vector == expected, mask == (source.z == 1 && source.w == 1 ? 0 : 255) else {
            throw RenderError.badCommand("Mixed MetalFX input bridge disagreed with CPU reference")
        }
        if mask == 0 { paired += 1 }
    }
    return paired
}

func runMixedMetalFXReference(compareImageQuality: Bool = false) throws {
    guard #available(macOS 14.4, *), let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    let front = try runMixedMetalFXTrial(device: device, oblique: false, compareImageQuality: compareImageQuality)
    if compareImageQuality {
        let oblique = try runMixedMetalFXTrial(device: device, oblique: true, compareImageQuality: true)
        print(front && oblique ? "Mixed MetalFX passed the reveal quality gates on both fixtures."
                               : "Mixed MetalFX rejected by the reveal quality gate. Runtime defaults remain unchanged.")
    }
}

@available(macOS 14.4, *)
private func runMixedMetalFXTrial(device: any MTLDevice, oblique: Bool, compareImageQuality: Bool) throws -> Bool {
    let (layout, material, table, handle) = try mixedFixture(oblique: oblique)
    let experiment = try MixedFXHarness(device: device, layout: layout, material: material, table: table)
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
    var times: [Double] = []
    var reference: [SIMD3<Float>] = []
    var convergence = MixedFXImageError()
    var passesQuality = true
    for index in 0..<8 {
        let shift = mixedShifts[index % mixedShifts.count]
        let actor: Float = index < 3 ? -0.68 : 0.68
        let snapshot = try scene(actor, pan: index == 7 ? 0.3 : 0)
        let frame = try experiment.draw(snapshot, shift: shift, cut: index == 7)
        func finite(_ color: SIMD4<Float16>) -> Bool {
            color.x.isFinite && color.y.isFinite && color.z.isFinite && color.w.isFinite
        }
        guard frame.reconstructed.allSatisfy(finite), frame.resetControl.allSatisfy(finite) else {
            throw RenderError.badCommand("Mixed MetalFX returned nonfinite HDR color")
        }
        let delta = index == 7 ? .zero : (previousShift ?? shift) - shift
        let paired = try checkMixedFXMotion(frame, delta: delta)
        times.append(frame.gpuMilliseconds)
        if index == 0 || index == 7 {
            guard paired == 0, frame.reconstructed == frame.resetControl else {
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
            print("Reveal: \(revealed.count) wall samples projected behind the prior rigid actor; all marked reactive.")
            if compareImageQuality {
                let oracle = try MixedFXImageReference(renderer: experiment.renderer, width: outWidth, height: height * 2,
                                                        pixels: revealed)
                reference = try oracle.mean(scene: snapshot, grid: 8)
                let coarse = try oracle.mean(scene: snapshot, grid: 4)
                // The wall and actor both remain stationary in world space from reveal through tail.
                for sample in reference.indices where reference[sample].x <= reference[sample].y * 2 + 0.05 {
                    convergence.add(reference[sample] - coarse[sample])
                }
                guard convergence.count > 100 else { throw RenderError.badCommand("Mixed MetalFX reference lacked revealed wall samples") }
                print(String(format: "%@ reference convergence on %d wall samples, RMS %.6f, peak %.6f.",
                             oblique ? "Oblique asymmetric" : "Front checker", convergence.count,
                             convergence.rms, convergence.peak))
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
            var scalerError = MixedFXImageError(), resetError = MixedFXImageError(), bilinearError = MixedFXImageError()
            for index in reference.indices {
                let target = reference[index]
                if target.x > target.y * 2 + 0.05 { continue }
                let pixel = revealed[index]
                scalerError.add(mixedFXRGB(frame.reconstructed[pixel]) - target)
                resetError.add(mixedFXRGB(frame.resetControl[pixel]) - target)
                bilinearError.add(mixedFXBilinear(frame.color, width: width, height: height, outputPixel: pixel, shift: shift) - target)
            }
            let converged = convergence.rms <= max(0.001, bilinearError.rms * 0.1)
            let improves = scalerError.rms <= bilinearError.rms
            let controlled = scalerError.rms <= resetError.rms + convergence.rms
                && scalerError.peak <= resetError.peak + convergence.peak
            passesQuality = passesQuality && converged && improves && controlled
            print(String(format: "Reveal +%d against supersampled output [bilinear/reset/temporal] RMS %.6f / %.6f / %.6f, peak %.6f / %.6f / %.6f. %@",
                         index - 3, bilinearError.rms, resetError.rms, scalerError.rms,
                         bilinearError.peak, resetError.peak, scalerError.peak,
                         converged && improves && controlled ? "Accepted." : "Rejected."))
        }
        previousShift = shift
        previousColor = frame.color
    }
    guard let stats = FrameStatistics(milliseconds: times) else { throw RenderError.resources }
    print(String(format: "Eight serial commands with input/output readback, GPU p50/p95 %.4f/%.4f ms.",
                 stats.medianMilliseconds, stats.p95Milliseconds))
    print("Mixed MetalFX input and reset controls passed. Reveal differences measure history sensitivity on this fixture.")
    return passesQuality
}
