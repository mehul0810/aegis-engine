import AegisCore
import Metal
import MetalFX
import simd

/// Serial camera, rigid-object and caller-supplied deformed-vertex reprojection. Depth must cover the
/// opaque scene in Metal's standard [0,1] range. The caller owns deformation history; transparent
/// surface velocity is not supported.
/// Recreate on resize or abandoned command. Consume output on the same command.
public final class HDRTemporalUpscalePass {
    public enum Failure: Error, Equatable { case invalidExtent, budget, unsupported, allocation }
    public let inputWidth, inputHeight, outputWidth, outputHeight: Int
    public var requiredInputUsage: MTLTextureUsage {
        correction == nil ? scaler.colorTextureUsage : [scaler.colorTextureUsage, .shaderRead]
    }
    public var requiredDepthUsage: MTLTextureUsage { [.shaderRead, scaler.depthTextureUsage] }
    public private(set) var lastReset = true
    package let requiredReactiveUsage: MTLTextureUsage?
    private let scaler: any MTLFXTemporalScaler
    private let pipeline: any MTLComputePipelineState
    private let output: any MTLTexture
    /// Read-only diagnostic access. Blit on the encoding command before reuse.
    /// Object motion points offscreen when the prior surface was depth-clipped.
    /// Treat that as missing history. Camera-only motion is computed separately.
    public let motion: any MTLTexture
    private let rigidPipeline: any MTLRenderPipelineState

    struct SnapshotHistory {
        // Discrete scene inputs that must not inherit the previous color
        // history solely because the mesh placements and camera still match.
        struct SceneSignature: Equatable {
            let clearColor: SIMD4<Double>
            let visibilityMask: UInt64
            let lightIdentifiers: [SceneRenderIdentifier]
            let explicitAtmosphere: Bool
            let directionalLight: Bool
            let diffuseProbe: Bool
            let specularResponse: SceneSpecularResponse?
        }

        struct Placement {
            let entity, mesh: SceneRenderIdentifier
            let instance: SceneSnapshotInstanceUniform
        }
        let owner: SceneSnapshotRendererIdentity
        let frame: UInt64
        let camera: SceneSnapshotCameraUniform
        let key: TemporalHistoryFrameKey
        let scene: SceneSignature
        let placements: [SceneRenderIdentifier: Placement]
        let skinGeneration: SceneSnapshotSkin.Generation?
    }
    private var snapshotHistory: SnapshotHistory?

    /// Call on the encoding thread when bypassing reconstruction, even if the
    /// next snapshot will have a consecutive identifier. The next successful
    /// encode starts fresh. This does not retire outstanding GPU work.
    public func invalidateHistory() {
        snapshotHistory = nil
        discontinuity = true
    }

    // Consume the receipt before attempting the next frame. A failed
    // admission must invalidate even a subsequent camera-only encode.
    func takeSnapshotHistory() -> SnapshotHistory? {
        defer { invalidateHistory() }
        guard !discontinuity, previous?.command.status == .completed else { return nil }
        return snapshotHistory
    }

    func encodeSnapshot(_ history: SnapshotHistory, source: any MTLTexture, depth: any MTLTexture,
                        reset: Bool, jitter: SIMD2<Float>, command: any MTLCommandBuffer,
                        receiver: SceneSnapshotSkinShadowPass.Receiver? = nil,
                        overlay: (any MTLTexture) -> Bool) -> (any MTLTexture)? {
        discontinuity = reset
        guard let result = reconstruct(source: source, depth: depth, viewProjection: history.camera.viewProjection,
            reset: reset, jitter: jitter, rigidDraws: [], reactiveMask: nil, command: command, receiver: receiver, overlay: overlay)
        else { return nil }
        snapshotHistory = history
        return result
    }

    /// Opaque triangles with optional UInt16 indices, with float4 position first, in object space.
    /// Match the depth producer's transforms and current vertex data. `previousVertices` may hold
    /// the matching prior deformed positions using the same count, stride, indexing and topology.
    public struct RigidDraw {
        fileprivate let vertices: any MTLBuffer
        fileprivate let previousVertices: (any MTLBuffer)?
        fileprivate let vertexCount: Int
        fileprivate let stride: UInt32
        fileprivate let indices: (any MTLBuffer)?
        fileprivate let firstIndex, count: Int
        fileprivate let currentModel, previousModel: simd_float4x4

        public init?(vertices: any MTLBuffer, vertexCount: Int, stride: Int,
                     currentModel: simd_float4x4, previousModel: simd_float4x4,
                     indices: (any MTLBuffer)? = nil, indexOffset: Int = 0, indexCount: Int = 0,
                     previousVertices: (any MTLBuffer)? = nil) {
            func affine(_ matrix: simd_float4x4) -> Bool {
                (0..<4).allSatisfy { c in
                    matrix[c].w == (c == 3 ? 1 : 0) && (0..<3).allSatisfy { matrix[c][$0].isFinite }
                }
            }
            guard (16...4096).contains(stride), stride.isMultiple(of: 16),
                  (3...2_000_000).contains(vertexCount),
                  vertexCount <= vertices.length / stride, vertices.hazardTrackingMode != .untracked,
                  previousVertices.map({ $0.device === vertices.device &&
                      $0.hazardTrackingMode != .untracked && vertexCount <= $0.length / stride }) ?? true,
                  affine(currentModel), affine(previousModel) else { return nil }
            if let indices {
                guard indices.device === vertices.device, indices.hazardTrackingMode != .untracked,
                      (3...2_000_000).contains(indexCount), indexCount.isMultiple(of: 3),
                      indexOffset >= 0, indexOffset.isMultiple(of: 2),
                      indexOffset <= indices.length, indexCount <= (indices.length - indexOffset) / 2,
                      indexOffset / 2 <= Int(UInt32.max) - indexCount else { return nil }
            } else {
                guard indexCount == 0, indexOffset == 0, vertexCount.isMultiple(of: 3) else { return nil }
            }
            self.indices = indices
            self.firstIndex = indexOffset / 2
            self.count = indices == nil ? vertexCount : indexCount
            self.vertices = vertices
            self.previousVertices = previousVertices
            self.vertexCount = vertexCount
            self.stride = UInt32(stride / 16)
            self.currentModel = currentModel
            self.previousModel = previousModel
        }
    }
    private struct DepthHistory {
        let depth, mask: any MTLTexture
        let pipeline: any MTLComputePipelineState
    }
    private let depthHistory: DepthHistory?
    private let correction: HDRTemporalRevealPass?
    /// Diagnostic access to the uncorrected result in local correction mode.
    /// Read only, on the encoding command before reuse.
    public var uncorrectedOutput: (any MTLTexture)? { correction == nil ? nil : output }
    /// Read-only diagnostic R8 texture. Copy on the encoding command before reuse.
    public var depthReactiveMask: (any MTLTexture)? { depthHistory?.mask }
    private var previous: (command: any MTLCommandBuffer, vp: simd_float4x4, jitter: SIMD2<Float>)?
    private var discontinuity = true

    private struct Lifetime: @unchecked Sendable {
        let scaler: any MTLFXTemporalScaler
    }

    /// Budget covers logical motion and HDR output storage, excluding driver
    /// scratch space, alignment and caller-owned input textures.
    public convenience init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                            outputWidth: Int, outputHeight: Int, maximumTextureBytes: Int) throws {
        try self.init(device: device, inputWidth: inputWidth, inputHeight: inputHeight,
                      outputWidth: outputWidth, outputHeight: outputHeight, reactive: false,
                      maximumTextureBytes: maximumTextureBytes)
    }

    /// Opt in to GPU depth rejection on macOS 14.4 or later. Adds five logical
    /// bytes per input pixel. On unsupported devices use the original initializer.
    public convenience init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                            outputWidth: Int, outputHeight: Int, depthReactivity: Bool,
                            maximumTextureBytes: Int) throws {
        try self.init(device: device, inputWidth: inputWidth, inputHeight: inputHeight,
                      outputWidth: outputWidth, outputHeight: outputHeight, reactive: false,
                      depthReactivity: depthReactivity, maximumTextureBytes: maximumTextureBytes)
    }

    public enum RevealMode: Sendable { case depthMask, localCorrection2x }

    /// Serial depth reactivity with optional 2x local correction. The corrected
    /// mode needs 74 logical bytes per input pixel including both HDR outputs.
    public convenience init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                            outputWidth: Int, outputHeight: Int, revealMode: RevealMode,
                            maximumTextureBytes: Int) throws {
        try self.init(device: device, inputWidth: inputWidth, inputHeight: inputHeight,
                      outputWidth: outputWidth, outputHeight: outputHeight, reactive: false,
                      depthReactivity: true, localCorrection: revealMode == .localCorrection2x,
                      maximumTextureBytes: maximumTextureBytes)
    }

    /// A reactive pass requires an input-sized R8 mask from the caller on every frame.
    package init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                outputWidth: Int, outputHeight: Int, reactive: Bool, depthReactivity: Bool = false,
                localCorrection: Bool = false, planarLighting: Bool = false, maximumTextureBytes: Int) throws {
        guard (1...4096).contains(outputWidth), (1...4096).contains(outputHeight),
              inputWidth > 0, inputHeight > 0, inputWidth < outputWidth, inputHeight < outputHeight,
              inputWidth * 2 >= outputWidth, inputWidth * outputHeight == inputHeight * outputWidth
        else { throw Failure.invalidExtent }
        guard !planarLighting || localCorrection else { throw Failure.invalidExtent }
        guard !localCorrection || (depthReactivity && outputWidth == inputWidth * 2) else { throw Failure.invalidExtent }
        let baseBytes = outputWidth * outputHeight * 8 + inputWidth * inputHeight * (depthReactivity ? 9 : 4)
        guard baseBytes + (localCorrection ? inputWidth * inputHeight * 33 : 0) <= maximumTextureBytes
        else { throw Failure.budget }
        guard MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw Failure.unsupported }
        let info = MTLFXTemporalScalerDescriptor()
        info.inputWidth = inputWidth
        info.inputHeight = inputHeight
        info.outputWidth = outputWidth
        info.outputHeight = outputHeight
        info.colorTextureFormat = .rgba16Float
        info.depthTextureFormat = .depth32Float
        info.motionTextureFormat = .rg16Float
        info.outputTextureFormat = .rgba16Float
        if reactive || depthReactivity {
            guard !(reactive && depthReactivity) else { throw Failure.unsupported }
            guard #available(macOS 14.4, *) else { throw Failure.unsupported }
            info.isReactiveMaskTextureEnabled = true
            info.reactiveMaskTextureFormat = .r8Unorm
        }
        info.isAutoExposureEnabled = false
        info.requiresSynchronousInitialization = true
        guard let effect = info.makeTemporalScaler(device: device) else { throw Failure.unsupported }
        func texture(_ width: Int, _ height: Int, _ format: MTLPixelFormat,
                     _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                        height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = usage
            guard let result = device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
            return result
        }
        correction = localCorrection ? try HDRTemporalRevealPass(device: device, inputWidth: inputWidth,
            inputHeight: inputHeight, maximumTextureBytes: maximumTextureBytes - baseBytes, planarLighting: planarLighting) : nil
        var motionUsage: MTLTextureUsage = [.shaderWrite, .renderTarget, effect.motionTextureUsage]
        if depthReactivity { motionUsage.insert(.shaderRead) }
        motion = try texture(inputWidth, inputHeight, .rg16Float, motionUsage)
        output = try texture(outputWidth, outputHeight, .rgba16Float, [.shaderRead, effect.outputTextureUsage])
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        let library = try device.makeLibrary(source: Self.kernel, options: options)
        guard let function = library.makeFunction(name: "cameraReprojection") else { throw Failure.allocation }
        pipeline = try device.makeComputePipelineState(function: function)
        if #available(macOS 14.4, *), depthReactivity {
            guard let compare = library.makeFunction(name: "depthReactivity") else { throw Failure.allocation }
            depthHistory = try DepthHistory(
                depth: texture(inputWidth, inputHeight, .depth32Float, .shaderRead),
                mask: texture(inputWidth, inputHeight, .r8Unorm, [.shaderRead, .shaderWrite, effect.reactiveTextureUsage]),
                pipeline: device.makeComputePipelineState(function: compare))
        } else {
            depthHistory = nil
        }
        let rigid = MTLRenderPipelineDescriptor()
        rigid.vertexFunction = library.makeFunction(name: "rigidProjection")
        rigid.fragmentFunction = library.makeFunction(name: "rigidVelocity")
        rigid.colorAttachments[0].pixelFormat = .rg16Float
        rigidPipeline = try device.makeRenderPipelineState(descriptor: rigid)
        if #available(macOS 14.4, *), reactive {
            requiredReactiveUsage = effect.reactiveTextureUsage
        } else {
            requiredReactiveUsage = nil
        }
        scaler = effect
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
    }

    /// Pass unjittered view-projection and the applied raster shift in input
    /// pixels (+right,+down). Reset on cuts, rebases or changes to scene content.
    public func encode(source: any MTLTexture, depth: any MTLTexture, viewProjection: simd_float4x4,
                       reset: Bool, jitter: SIMD2<Float> = .zero,
                       command: any MTLCommandBuffer) -> (any MTLTexture)? {
        encode(source: source, depth: depth, viewProjection: viewProjection, reset: reset,
               jitter: jitter, rigidDraws: [], command: command)
    }

    /// Supply transforms from the last successfully submitted frame for each
    /// persistent object. Reset on spawn, teleport, or missing pose history.
    public func encode(source: any MTLTexture, depth: any MTLTexture, viewProjection: simd_float4x4,
                       reset: Bool, jitter: SIMD2<Float> = .zero, rigidDraws: [RigidDraw],
                       command: any MTLCommandBuffer) -> (any MTLTexture)? {
        encode(source: source, depth: depth, viewProjection: viewProjection, reset: reset,
               jitter: jitter, rigidDraws: rigidDraws, reactiveMask: nil, command: command)
    }

    package func encode(source: any MTLTexture, depth: any MTLTexture, viewProjection: simd_float4x4,
                        reset: Bool, jitter: SIMD2<Float>, rigidDraws: [RigidDraw] = [],
                        reactiveMask: (any MTLTexture)?, command: any MTLCommandBuffer) -> (any MTLTexture)? {
        reconstruct(source: source, depth: depth, viewProjection: viewProjection, reset: reset, jitter: jitter,
                    rigidDraws: rigidDraws, reactiveMask: reactiveMask, command: command) { _ in true }
    }

    private func reconstruct(source: any MTLTexture, depth: any MTLTexture, viewProjection: simd_float4x4,
                             reset: Bool, jitter: SIMD2<Float>, rigidDraws: [RigidDraw],
                             reactiveMask: (any MTLTexture)?, command: any MTLCommandBuffer,
                             receiver: SceneSnapshotSkinShadowPass.Receiver? = nil,
                             overlay: (any MTLTexture) -> Bool) -> (any MTLTexture)? {
        let clear = reset || discontinuity || snapshotHistory != nil || previous?.command.status != .completed
        invalidateHistory()
        func valid(_ t: any MTLTexture, _ format: MTLPixelFormat, _ usage: MTLTextureUsage) -> Bool {
            t.device === output.device && t.textureType == .type2D && t.sampleCount == 1 &&
                t.width == inputWidth && t.height == inputHeight && !t.isFramebufferOnly &&
                t.pixelFormat == format && t.usage.contains(usage) && t.hazardTrackingMode != .untracked
        }
        func finite(_ matrix: simd_float4x4) -> Bool {
            (0..<4).allSatisfy { column in (0..<4).allSatisfy { matrix[column][$0].isFinite } }
        }
        guard previous == nil || previous?.command.status == .completed || previous?.command.status == .error,
              command.status == .notEnqueued, command.retainedReferences, command.device === output.device,
              valid(source, .rgba16Float, requiredInputUsage), valid(depth, .depth32Float, requiredDepthUsage),
              abs(jitter.x) <= 0.5, abs(jitter.y) <= 0.5, finite(viewProjection),
              viewProjection.determinant.isFinite, viewProjection.determinant != 0 else { return nil }
        if let usage = requiredReactiveUsage {
            guard let reactiveMask, valid(reactiveMask, .r8Unorm, usage) else { return nil }
        } else if reactiveMask != nil { return nil }
        guard rigidDraws.count <= 1024,
              rigidDraws.allSatisfy({ $0.vertices.device === output.device }),
              rigidDraws.reduce(0, { $0 + $1.count }) <= 2_000_000 else { return nil }
        var transform = (previous?.vp ?? viewProjection) * viewProjection.inverse
        guard finite(transform), let encoder = command.makeComputeCommandEncoder() else { return nil }
        if clear { transform = matrix_identity_float4x4 }
        var shift = jitter
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(depth, index: 0)
        encoder.setTexture(motion, index: 1)
        encoder.setBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 0)
        encoder.setBytes(&shift, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        encoder.dispatchThreadgroups(MTLSize(width: (inputWidth + 7) / 8, height: (inputHeight + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        // The snapshot renderer owns the exact geometry and depth pipeline. Apply
        // object motion over camera motion before either depth rejection or MetalFX.
        if !clear, !overlay(motion) { return nil }
        if !clear, !rigidDraws.isEmpty, let previous {
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = motion
            desc.colorAttachments[0].loadAction = .load
            desc.colorAttachments[0].storeAction = .store
            guard let draw = command.makeRenderCommandEncoder(descriptor: desc) else { return nil }
            draw.label = "Opaque surface motion"
            draw.setRenderPipelineState(rigidPipeline)
            draw.setFragmentTexture(depth, index: 0)
            draw.setFragmentBytes(&shift, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            var rasterShift = matrix_identity_float4x4
            rasterShift.columns.3.x = 2 * jitter.x / Float(inputWidth)
            rasterShift.columns.3.y = -2 * jitter.y / Float(inputHeight)
            var raster = rasterShift * viewProjection
            var prior = previous.vp
            let bytes = MemoryLayout<simd_float4x4>.stride
            draw.setVertexBytes(&raster, length: bytes, index: 1)
            draw.setVertexBytes(&prior, length: bytes, index: 2)
            for item in rigidDraws {
                var current = item.currentModel, old = item.previousModel
                var layout = SIMD4<UInt32>(item.stride, UInt32(item.vertexCount), UInt32(item.firstIndex),
                                           item.indices == nil ? 0 : 1)
                draw.setVertexBuffer(item.vertices, offset: 0, index: 0)
                draw.setVertexBytes(&current, length: bytes, index: 3)
                draw.setVertexBytes(&old, length: bytes, index: 4)
                draw.setVertexBytes(&layout, length: 16, index: 5)
                draw.setVertexBuffer(item.indices ?? item.vertices, offset: 0, index: 6)
                draw.setVertexBuffer(item.previousVertices ?? item.vertices, offset: 0, index: 8)
                draw.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: item.count)
            }
            draw.endEncoding()
        }
        if #available(macOS 14.4, *), let history = depthHistory {
            guard let check = command.makeComputeCommandEncoder() else { return nil }
            check.label = "Compare reprojected opaque depth"
            check.setComputePipelineState(history.pipeline)
            check.setTexture(depth, index: 0)
            check.setTexture(history.depth, index: 1)
            check.setTexture(motion, index: 2)
            check.setTexture(history.mask, index: 3)
            let oldShift = previous?.jitter ?? .zero
            var offsets = SIMD4<Float>(jitter.x, jitter.y, oldShift.x, oldShift.y)
            var resetFlag: UInt32 = clear ? 1 : 0
            check.setBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 0)
            check.setBytes(&offsets, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            check.setBytes(&resetFlag, length: MemoryLayout<UInt32>.stride, index: 2)
            check.dispatchThreadgroups(MTLSize(width: (inputWidth+7)/8, height: (inputHeight+7)/8, depth: 1),
                                       threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            check.endEncoding()
            guard let save = command.makeBlitCommandEncoder() else { return nil }
            save.copy(from: depth, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: inputWidth, height: inputHeight, depth: 1),
                      to: history.depth, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
            save.endEncoding()
            scaler.reactiveMaskTexture = history.mask
        }
        if #available(macOS 14.4, *), let reactiveMask { scaler.reactiveMaskTexture = reactiveMask }
        scaler.colorTexture = source
        scaler.depthTexture = depth
        scaler.motionTexture = motion
        scaler.outputTexture = output
        scaler.inputContentWidth = inputWidth
        scaler.inputContentHeight = inputHeight
        scaler.motionVectorScaleX = 1
        scaler.motionVectorScaleY = 1
        scaler.isDepthReversed = false
        scaler.preExposure = 1
        scaler.reset = clear
        scaler.jitterOffsetX = jitter.x
        scaler.jitterOffsetY = jitter.y
        scaler.encode(commandBuffer: command)
        let lifetime = Lifetime(scaler: scaler)
        command.addCompletedHandler { _ in withExtendedLifetime(lifetime) {} }
        previous = (command, viewProjection, jitter)
        let result: any MTLTexture
        if let correction {
            guard let mask = depthHistory?.mask,
                  let corrected = correction.encode(source: source, reconstructed: output, motion: motion,
                      reactive: mask, depth: depth, jitter: jitter, reset: clear, command: command,
                      receiver: receiver, viewProjection: viewProjection) else { return nil }
            result = corrected
        } else {
            result = output
        }
        lastReset = clear
        discontinuity = false
        return result
    }

    private static let kernel = """
    #include <metal_stdlib>
    using namespace metal;
    struct RigidVertex { float4 position [[position]]; float4 oldClip; };
    vertex RigidVertex rigidProjection(uint i [[vertex_id]], device const float4 *points [[buffer(0)]],
        constant float4x4& raster [[buffer(1)]], constant float4x4& prior [[buffer(2)]],
        constant float4x4& model [[buffer(3)]], constant float4x4& oldModel [[buffer(4)]],
        constant uint4& info [[buffer(5)]], device const ushort *indices [[buffer(6)]],
        device const float4 *oldPoints [[buffer(8)]]) {
        uint id = info.w == 0 ? i : uint(indices[info.z+i]);
        if (id >= info.y) return { float4(NAN), float4(0) };
        uint offset = id*info.x;
        float3 p = points[offset].xyz;
        float3 old = oldPoints[offset].xyz;
        return { raster * (model*float4(p,1)), prior * (oldModel*float4(old,1)) };
    }
    fragment half2 rigidVelocity(RigidVertex v [[stage_in]], depth2d<float,access::read> depth [[texture(0)]],
                                constant float2& jitter [[buffer(0)]]) {
        float z = depth.read(uint2(v.position.xy));
        // Allow small rounding differences between depth and velocity shaders.
        if (!isfinite(z) || z >= 1.f || abs(v.position.z-z) > 4.77e-7f) discard_fragment();
        float2 size = float2(depth.get_width(),depth.get_height());
        // Match the indexed snapshot convention for missing object history.
        if (!all(isfinite(v.oldClip)) || v.oldClip.w <= 1e-6f || v.oldClip.z < 0.f || v.oldClip.z >= v.oldClip.w)
            return half2(v.position.x < size.x * 0.5f ? -size.x : size.x, 0.f);
        float2 oldPixel = (v.oldClip.xy/v.oldClip.w*float2(.5,-.5)+.5)*size;
        return half2(clamp(oldPixel - (v.position.xy-jitter),-size,size));
    }
    /// The motion field excludes jitter. Restore the previous sample offset when
    /// indexing its depth image. Camera reprojection predicts static-surface Z,
    /// so movement along the view axis can conservatively flag a moving surface.
    kernel void depthReactivity(depth2d<float,access::read> depth [[texture(0)]],
        depth2d<float,access::read> history [[texture(1)]], texture2d<half,access::read> motion [[texture(2)]],
        texture2d<float,access::write> mask [[texture(3)]], constant float4x4& transform [[buffer(0)]],
        constant float4& jitter [[buffer(1)]], constant uint& reset [[buffer(2)]],
        uint2 p [[thread_position_in_grid]]) {
        if (p.x >= depth.get_width() || p.y >= depth.get_height()) return;
        float2 size = float2(depth.get_width(),depth.get_height());
        float2 center = float2(p)+0.5-jitter.xy;
        float2 previousPixel = center + float2(motion.read(p).xy) + jitter.zw;
        bool reject = reset != 0 || !all(isfinite(previousPixel)) || any(previousPixel < 0.f) || any(previousPixel >= size);
        if (!reject) {
            float2 ndc = (center/size-0.5)*float2(2,-2);
            float4 old = transform * float4(ndc,depth.read(p),1);
            float stored = history.read(uint2(previousPixel));
            reject = !all(isfinite(old)) || old.w <= 1e-6f || old.z < 0.f || old.z > old.w ||
                     !isfinite(stored) || abs(stored - old.z/old.w) > 0.0002f;
        }
        mask.write(float4(reject ? 1.f : 0.f),p);
    }
    kernel void cameraReprojection(depth2d<float,access::read> depth [[texture(0)]],
        texture2d<half,access::write> motion [[texture(1)]], constant float4x4& transform [[buffer(0)]],
        constant float2& jitter [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= depth.get_width() || p.y >= depth.get_height()) return;
        float2 size = float2(depth.get_width(),depth.get_height());
        float2 ndc = ((float2(p)+0.5-jitter)/size-0.5)*float2(2,-2);
        float4 old = transform * float4(ndc,depth.read(p),1);
        float2 delta = float2(0);
        if (all(isfinite(old)) && old.w > 1e-6) {
            delta = clamp((old.xy/old.w-ndc)*float2(0.5,-0.5)*size,-size,size);
        }
        motion.write(half4(half2(delta),0,0),p);
    }
    """
}
