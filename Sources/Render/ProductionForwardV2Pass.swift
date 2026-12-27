import Foundation
import Metal
import simd

/// Production Forward+ V2 pipeline integrating:
/// - Per-material `texture2d_array` PBR maps (albedo sRGB, tangent normal, ORM, emissive)
/// - MRT output: `color0` (`rgba16Float` HDR) + `color1` (`rg16Float` screen-space velocity)
/// - 4-cascade `depth2d_array` PCF 3x3 CSM shadows from `CascadedShadowPlan`
/// - GPU `IrradianceProbeGrid` L2 SH diffuse GI buffer
/// - `GPUCullPass` (frustum + LOD + optional Hi-Z occlusion culling)
/// - `HiZOcclusionPass` pyramid update from previous frame depth
/// - Precompiled `ProductionPipeline.metallib` loader with SHA-256 check & source fallback
/// - `HDRBloomPass` -> `ToneMapPass` (`.agx(...)` / `.pbrNeutral(...)`).
public final class ProductionForwardV2Pass {
    public struct Camera: Equatable, Sendable {
        public var view: simd_float4x4
        public var viewProjection: simd_float4x4
        public var previousViewProjection: simd_float4x4
        public var eyeWorld: SIMD4<Float>          // w = viewportWidth
        public var viewportAndFlags: SIMD4<Float>  // x = viewportHeight, y = csm, z = probeGI, w = specCube
        public var sunDirection: SIMD4<Float>      // xyz = toward light, w = shadowBias
        public var sunColorIntensity: SIMD4<Float>
        public var skyZenith: SIMD4<Float>         // w = iblIntensity
        public var skyHorizon: SIMD4<Float>

        public init(view: simd_float4x4,
                    viewProjection: simd_float4x4,
                    previousViewProjection: simd_float4x4? = nil,
                    eyeWorld: SIMD3<Float>,
                    viewportWidth: Int,
                    viewportHeight: Int,
                    csmEnabled: Bool = false,
                    probeGIEnabled: Bool = false,
                    usesSpecularCube: Bool = false,
                    sunDirection: SIMD3<Float> = simd_normalize(SIMD3(-0.6, 0.75, 0.3)),
                    shadowBias: Float = 0.002,
                    sunColor: SIMD3<Float> = SIMD3(1, 0.96, 0.9),
                    sunIntensity: Float = 3.0,
                    skyZenith: SIMD3<Float> = SIMD3(0.35, 0.5, 0.8),
                    skyHorizon: SIMD3<Float> = SIMD3(0.18, 0.17, 0.16),
                    iblIntensity: Float = 1.0,
                    puddleWetness: Float = 0.0) {
            self.view = view
            self.viewProjection = viewProjection
            self.previousViewProjection = previousViewProjection ?? viewProjection
            self.eyeWorld = SIMD4(eyeWorld, Float(viewportWidth))
            self.viewportAndFlags = SIMD4(Float(viewportHeight), csmEnabled ? 1 : 0,
                                          probeGIEnabled ? 1 : 0, usesSpecularCube ? 1 : 0)
            self.sunDirection = SIMD4(simd_normalize(sunDirection), shadowBias)
            self.sunColorIntensity = SIMD4(sunColor, sunIntensity)
            self.skyZenith = SIMD4(skyZenith, iblIntensity)
            self.skyHorizon = SIMD4(skyHorizon, min(max(puddleWetness, 0), 1))
        }
    }

    public struct Vertex: Equatable, Sendable {
        public var position: SIMD4<Float>
        public var normal: SIMD4<Float>
        public var tangent: SIMD4<Float>
        public var uv: SIMD4<Float>

        public init(position: SIMD3<Float>, normal: SIMD3<Float>,
                    tangent: SIMD4<Float> = SIMD4(1, 0, 0, 1), uv: SIMD2<Float> = .zero) {
            self.position = SIMD4(position, 1)
            self.normal = SIMD4(simd_length_squared(normal) > 1e-8 ? simd_normalize(normal) : SIMD3(0, 1, 0), 0)
            self.tangent = tangent
            self.uv = SIMD4(uv.x, uv.y, 0, 0)
        }
    }

    public struct Instance: Equatable, Sendable {
        public var model: simd_float4x4
        public var previousModel: simd_float4x4
        public var tint: SIMD4<Float>
        public var metadata: SIMD4<UInt32> // x = materialIndex

        public init(model: simd_float4x4, previousModel: simd_float4x4? = nil,
                    tint: SIMD3<Float> = .one, materialIndex: UInt32 = 0) {
            self.model = model
            self.previousModel = previousModel ?? model
            self.tint = SIMD4(tint, 1)
            self.metadata = SIMD4(materialIndex, 0, 0, 0)
        }
    }

    public struct MaterialFlags: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let unlit = MaterialFlags(rawValue: 1)
        public static let clearcoat = MaterialFlags(rawValue: 2)
        public static let subsurfaceSkin = MaterialFlags(rawValue: 4)
        public static let weatherWettable = MaterialFlags(rawValue: 8)
        public static let translucentGlazing = MaterialFlags(rawValue: 16)
        public static let water = MaterialFlags(rawValue: 32)
    }

    public struct Material: Equatable, Sendable {
        public var baseColor: SIMD4<Float>
        public var pbr: SIMD4<Float>          // x = metallic, y = roughness, z = ao, w = normalScale
        public var emissive: SIMD4<Float>     // w = bit-cast MaterialFlags
        public var textureIndices: SIMD4<Int32> // x = albedo, y = normal, z = orm, w = emissive (-1 = none)

        public init(baseColor: SIMD3<Float>, metallic: Float = 0, roughness: Float = 0.5,
                    ao: Float = 1, normalScale: Float = 1, emissive: SIMD3<Float> = .zero,
                    albedoSlice: Int32 = -1, normalSlice: Int32 = -1,
                    ormSlice: Int32 = -1, emissiveSlice: Int32 = -1,
                    flags: MaterialFlags = []) {
            self.baseColor = SIMD4(baseColor, 1)
            self.pbr = SIMD4(min(max(metallic, 0), 1), min(max(roughness, 0.04), 1),
                             min(max(ao, 0), 1), normalScale)
            self.emissive = SIMD4(emissive, flags.isEmpty ? 0 : Float(bitPattern: flags.rawValue))
            self.textureIndices = SIMD4(albedoSlice, normalSlice, ormSlice, emissiveSlice)
        }
    }

    public struct CascadesUniform: Equatable, Sendable {
        public var m0: simd_float4x4
        public var m1: simd_float4x4
        public var m2: simd_float4x4
        public var m3: simd_float4x4
        public var splitFarMeters: SIMD4<Float>
        public var countsAndBlend: SIMD4<UInt32> // x = count, y = float bits blendFraction

        public init(plan: CascadedShadowPlan? = nil, blendFraction: Float = 0.15) {
            let identity = matrix_identity_float4x4
            let c = plan?.cascades ?? []
            m0 = c.count > 0 ? c[0].viewProjection : identity
            m1 = c.count > 1 ? c[1].viewProjection : identity
            m2 = c.count > 2 ? c[2].viewProjection : identity
            m3 = c.count > 3 ? c[3].viewProjection : identity
            splitFarMeters = SIMD4(
                c.count > 0 ? c[0].splitFarMeters : 10,
                c.count > 1 ? c[1].splitFarMeters : 30,
                c.count > 2 ? c[2].splitFarMeters : 80,
                c.count > 3 ? c[3].splitFarMeters : 200
            )
            let clamped = min(max(blendFraction, 0), 0.5)
            countsAndBlend = SIMD4(UInt32(max(c.count, 0)), clamped.bitPattern, 0, 0)
        }
    }

    public struct ProbeGridUniform: Equatable, Sendable {
        public var originAndBias: SIMD4<Float>
        public var spacingAndPad: SIMD4<Float>
        public var counts: SIMD4<UInt32> // x,y,z = counts, w = enabled (0/1)

        public static let disabled = ProbeGridUniform(
            originAndBias: .zero, spacingAndPad: SIMD4(1, 1, 1, 0), counts: .zero)

        public init(grid: IrradianceProbeGrid, normalBiasMeters: Float = 0.15) {
            originAndBias = SIMD4(grid.origin, normalBiasMeters)
            spacingAndPad = SIMD4(grid.spacing, 0)
            counts = SIMD4(UInt32(grid.countX), UInt32(grid.countY), UInt32(grid.countZ), 1)
        }

        private init(originAndBias: SIMD4<Float>, spacingAndPad: SIMD4<Float>, counts: SIMD4<UInt32>) {
            self.originAndBias = originAndBias
            self.spacingAndPad = spacingAndPad
            self.counts = counts
        }
    }

    public let device: any MTLDevice
    public let width: Int
    public let height: Int
    public let usedPrecompiledLibrary: Bool
    /// Encoding diagnostic for the serial benchmark. Verify GPU completion
    /// separately before reporting that a frame consumed this path.
    package private(set) var lastFrameUsedHiZ = false
    public let cullPass: GPUCullPass
    public let hiZPass: HiZOcclusionPass
    public let bloomPass: HDRBloomPass
    public let toneMapPass: ToneMapPass
    public let brdfLUTTexture: any MTLTexture
    public let sceneHDRTexture: any MTLTexture
    public let velocityTexture: any MTLTexture
    public let ssrMaskTexture: any MTLTexture
    public let compositedHDRTexture: any MTLTexture
    public let depthTexture: any MTLTexture
    public let bloomHalfA: any MTLTexture
    public let bloomHalfB: any MTLTexture
    public let fallbackShadowArray: any MTLTexture
    public let fallbackCube: any MTLTexture
    public let fallbackTexArray: any MTLTexture
    public let fallbackTexArraySRGB: any MTLTexture

    private let renderPipeline: any MTLRenderPipelineState
    private let glassPipeline: any MTLRenderPipelineState
    private let shadowPipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState
    private let glassDepthState: any MTLDepthStencilState

    // The fixed pyramid is mutable, so a new access must not race an
    // earlier command whose execution order is not established.
    struct HiZHistoryKey: Equatable {
        let viewProjection: simd_float4x4
        let frustum: GPUCullPlan.FrustumPlanes
        let occluderRevision: UInt64
        let instanceCount, batchCount: Int

        static func permitsReuse(requested: Bool, prior: Self?, current: Self?,
                                 previousCompleted: Bool, pyramidIdle: Bool) -> Bool {
            requested && pyramidIdle && previousCompleted && current != nil && prior == current
        }
    }
    private struct HiZReceipt {
        let key: HiZHistoryKey
        let command: any MTLCommandBuffer
    }
    private var hizLastAccess: (any MTLCommandBuffer)?
    private var hizReceipt: HiZReceipt?

    /// Invalidate history after bypassing this renderer, before external
    /// pyramid access (which must independently synchronize), or on cuts.
    /// This does not retire an outstanding command. Recreate this pass if
    /// an encoded pyramid command is abandoned without submission.
    /// Invoke on the serial encoding owner.
    public func invalidateHiZHistory() { hizReceipt = nil }

    public init(device: any MTLDevice,
                width: Int,
                height: Int,
                precompiledDirectory: URL? = nil,
                iblLUTSize: Int = 128,
                iblSampleCount: Int = 64) throws {
        guard MemoryLayout<Camera>.stride == 288,
              MemoryLayout<Vertex>.stride == 64,
              MemoryLayout<Instance>.stride == 160,
              MemoryLayout<Material>.stride == 64,
              MemoryLayout<CascadesUniform>.stride == 288,
              MemoryLayout<ProbeGridUniform>.stride == 48,
              (16...4_096).contains(width), (16...4_096).contains(height) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }

        // Prefer verified precompiled ProductionPipeline.metallib, fallback to SHA-pinned sources.
        let forwardLib: any MTLLibrary
        let cullLib: any MTLLibrary
        if let dir = precompiledDirectory,
           let loaded = try? ProductionMetalLibraryLoader.loadVerified(device: device, directory: dir) {
            forwardLib = loaded.library
            cullLib = loaded.library
            usedPrecompiledLibrary = true
        } else {
            let options = MTLCompileOptions()
            options.fastMathEnabled = false
            forwardLib = try device.makeLibrary(source: MetalShaderResources.Source.productionForwardV2.load(), options: options)
            cullLib = try device.makeLibrary(source: MetalShaderResources.Source.cullInstances.load(), options: options)
            usedPrecompiledLibrary = false
        }

        guard let vs = forwardLib.makeFunction(name: "production_v2_vertex"),
              let fs = forwardLib.makeFunction(name: "production_v2_fragment"),
              let shadowVS = forwardLib.makeFunction(name: "production_v2_shadow_vertex") else {
            throw ProductionFramePipeline.Failure.shaderMissing("production_v2_*")
        }

        let rDesc = MTLRenderPipelineDescriptor()
        rDesc.label = "AEGIS Production Forward+ V2"
        rDesc.vertexFunction = vs
        rDesc.fragmentFunction = fs
        rDesc.colorAttachments[0].pixelFormat = .rgba16Float
        rDesc.colorAttachments[1].pixelFormat = .rg16Float
        rDesc.colorAttachments[2].pixelFormat = .r8Unorm
        rDesc.depthAttachmentPixelFormat = .depth32Float
        renderPipeline = try device.makeRenderPipelineState(descriptor: rDesc)

        let gDesc = MTLRenderPipelineDescriptor()
        gDesc.label = "AEGIS Production Forward+ V2 Glazing"
        gDesc.vertexFunction = vs
        gDesc.fragmentFunction = fs
        gDesc.colorAttachments[0].pixelFormat = .rgba16Float
        gDesc.colorAttachments[0].isBlendingEnabled = true
        gDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        gDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        gDesc.colorAttachments[0].rgbBlendOperation = .add
        gDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        gDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        gDesc.colorAttachments[1].pixelFormat = .rg16Float
        gDesc.colorAttachments[1].isBlendingEnabled = false
        gDesc.colorAttachments[2].pixelFormat = .r8Unorm
        gDesc.colorAttachments[2].isBlendingEnabled = false
        gDesc.depthAttachmentPixelFormat = .depth32Float
        glassPipeline = try device.makeRenderPipelineState(descriptor: gDesc)

        let sDesc = MTLRenderPipelineDescriptor()
        sDesc.label = "AEGIS Production V2 Shadow"
        sDesc.vertexFunction = shadowVS
        sDesc.fragmentFunction = nil
        sDesc.depthAttachmentPixelFormat = .depth32Float
        shadowPipeline = try device.makeRenderPipelineState(descriptor: sDesc)

        let dDesc = MTLDepthStencilDescriptor()
        dDesc.depthCompareFunction = .lessEqual
        dDesc.isDepthWriteEnabled = true
        guard let ds = device.makeDepthStencilState(descriptor: dDesc) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }
        depthState = ds

        let gdDesc = MTLDepthStencilDescriptor()
        gdDesc.depthCompareFunction = .lessEqual
        gdDesc.isDepthWriteEnabled = false
        guard let gds = device.makeDepthStencilState(descriptor: gdDesc) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }
        glassDepthState = gds

        func tex2D(_ fmt: MTLPixelFormat, _ w: Int, _ h: Int, _ usage: MTLTextureUsage, _ label: String) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
            d.storageMode = .private
            d.usage = usage
            guard let t = device.makeTexture(descriptor: d) else { throw ProductionFramePipeline.Failure.resourceAllocation }
            t.label = label
            return t
        }
        func texArray(_ fmt: MTLPixelFormat, _ label: String) throws -> any MTLTexture {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.pixelFormat = fmt
            d.width = 1; d.height = 1; d.arrayLength = 1
            d.storageMode = .shared
            d.usage = .shaderRead
            guard let t = device.makeTexture(descriptor: d) else { throw ProductionFramePipeline.Failure.resourceAllocation }
            t.label = label
            let px: [UInt8] = [255, 255, 255, 255]
            px.withUnsafeBytes {
                t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: 0,
                          withBytes: $0.baseAddress!, bytesPerRow: 4, bytesPerImage: 4)
            }
            return t
        }

        let hw = max(1, width / 2), hh = max(1, height / 2)
        sceneHDRTexture = try tex2D(.rgba16Float, width, height, [.renderTarget, .shaderRead], "V2 HDR")
        velocityTexture = try tex2D(.rg16Float, width, height, [.renderTarget, .shaderRead], "V2 Velocity")
        ssrMaskTexture = try tex2D(.r8Unorm, width, height, [.renderTarget, .shaderRead], "V2 SSR Mask")
        compositedHDRTexture = try tex2D(.rgba16Float, width, height, [.shaderRead, .shaderWrite], "V2 Composited")
        depthTexture = try tex2D(.depth32Float, width, height, [.renderTarget, .shaderRead], "V2 Depth")
        bloomHalfA = try tex2D(.rgba16Float, hw, hh, [.shaderRead, .shaderWrite], "V2 Bloom A")
        bloomHalfB = try tex2D(.rgba16Float, hw, hh, [.shaderRead, .shaderWrite], "V2 Bloom B")

        let saDesc = MTLTextureDescriptor()
        saDesc.textureType = .type2DArray
        saDesc.pixelFormat = .depth32Float
        saDesc.width = 4; saDesc.height = 4; saDesc.arrayLength = 4
        saDesc.storageMode = .private
        saDesc.usage = [.renderTarget, .shaderRead]
        guard let sa = device.makeTexture(descriptor: saDesc) else { throw ProductionFramePipeline.Failure.resourceAllocation }
        fallbackShadowArray = sa

        let cDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba16Float, size: 1, mipmapped: false)
        cDesc.storageMode = .shared; cDesc.usage = .shaderRead
        guard let cube = device.makeTexture(descriptor: cDesc) else { throw ProductionFramePipeline.Failure.resourceAllocation }
        let zero: [UInt16] = [0, 0, 0, 0]
        zero.withUnsafeBytes { raw in
            for face in 0..<6 {
                cube.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: face,
                             withBytes: raw.baseAddress!, bytesPerRow: 8, bytesPerImage: 8)
            }
        }
        fallbackCube = cube
        fallbackTexArray = try texArray(.rgba8Unorm, "V2 Fallback Linear Array")
        fallbackTexArraySRGB = try texArray(.rgba8Unorm_srgb, "V2 Fallback sRGB Array")

        guard let ibl = IBLSpecEnvironment(lutSize: iblLUTSize, cubeFaceSize: 64, mipLevels: 1),
              let lut = ibl.makeBRDFLUTTexture(device: device, sampleCount: iblSampleCount) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }
        brdfLUTTexture = lut
        cullPass = try GPUCullPass(device: device, library: cullLib)
        hiZPass = try HiZOcclusionPass(device: device, width: width, height: height)
        bloomPass = try HDRBloomPass(device: device)
        toneMapPass = try ToneMapPass(device: device, style: .agx(exposure: ToneMapPass.Exposure(stops: 0)!))
        self.device = device
        self.width = width
        self.height = height
    }

    /// Packs `IrradianceProbeGrid` L2 SH probes into a shared Metal buffer (9 `SIMD4<Float>` per probe).
    public static func makeProbeBuffer(device: any MTLDevice, grid: IrradianceProbeGrid) -> (any MTLBuffer)? {
        var flat: [SIMD4<Float>] = []
        flat.reserveCapacity(grid.probes.count * 9)
        for p in grid.probes {
            flat.append(contentsOf: [p.sh.0, p.sh.1, p.sh.2, p.sh.3, p.sh.4, p.sh.5, p.sh.6, p.sh.7, p.sh.8])
        }
        return flat.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: max(raw.count, 16), options: .storageModeShared)
        }
    }

    /// Encodes a complete Forward+ V2 frame: optional Hi-Z cull -> optional 4-cascade shadow pass ->
    /// Forward+ MRT (HDR + `rg16Float` velocity) -> Hi-Z pyramid update -> HDRBloomPass -> ToneMapPass(.agx).
    ///
    /// A nonzero `hiZOccluderRevision` certifies the same depth-producing
    /// scene. Change it after any geometry, transform, material depth/alpha,
    /// visibility/LOD, streaming or cut change. Keep this pyramid exclusive
    /// to the serial encoding owner. Omitting the revision (default)
    /// intentionally keeps ordinary culling rather than trusting stale depth.
    @discardableResult
    public func encodeFrame(
        command: any MTLCommandBuffer,
        camera: Camera,
        frustum: GPUCullPlan.FrustumPlanes,
        useHiZOcclusion: Bool = false,
        cullPlan: GPUCullPlan,
        vertexBuffer: any MTLBuffer,
        indexBuffer: any MTLBuffer,
        instancesBuffer: any MTLBuffer,
        materialsBuffer: any MTLBuffer,
        boundsBuffer: any MTLBuffer,
        batchBaseOffsetsBuffer: any MTLBuffer,
        batchCapacitiesBuffer: any MTLBuffer,
        visibleIndicesBuffer: any MTLBuffer,
        batchCountsBuffer: any MTLBuffer,
        indirectArgsBuffer: any MTLBuffer,
        batches: [ProductionFramePipeline.BatchDraw],
        translucentBatches: [ProductionFramePipeline.BatchDraw] = [],
        cascades: CascadesUniform = CascadesUniform(),
        cascadeShadowArray: (any MTLTexture)? = nil,
        probeGrid: ProbeGridUniform = .disabled,
        probeSHBuffer: any MTLBuffer,
        clusterParams: ProductionFramePipeline.ClusterGridParams,
        clusterRangesBuffer: any MTLBuffer,
        clusterLightIndicesBuffer: any MTLBuffer,
        localLightsBuffer: any MTLBuffer,
        specularCube: (any MTLTexture)? = nil,
        albedoArray: (any MTLTexture)? = nil,
        normalArray: (any MTLTexture)? = nil,
        ormArray: (any MTLTexture)? = nil,
        emissiveArray: (any MTLTexture)? = nil,
        bloomSettings: HDRBloomPass.Settings = .cinematic,
        clearColor: MTLClearColor = MTLClearColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1),
        output: any MTLTexture,
        rebuildHiZAfterRender: Bool = true,
        resolveToneMap: Bool = true,
        exposureOverride: ToneMapPass.Exposure? = nil,
        hiZOccluderRevision: UInt64? = nil
    ) -> Bool {
        let previousReceipt = hizReceipt
        invalidateHiZHistory()
        lastFrameUsedHiZ = false
        guard command.device === device, command.status == .notEnqueued, command.retainedReferences,
              ProductionFramePipeline.batchesMatchCullPartition(batches, plan: cullPlan,
                  offsets: batchBaseOffsetsBuffer, device: device),
              translucentBatches.isEmpty || ProductionFramePipeline.batchesMatchCullPartition(
                  translucentBatches, plan: cullPlan, offsets: batchBaseOffsetsBuffer, device: device),
              (!resolveToneMap || (output.width == width && output.height == height)) else { return false }

        // Depth history requires identical projection and an explicit
        // caller-certified unchanged depth-producing scene. Missing
        // provenance falls back to ordinary frustum/LOD culling.
        let historyKey: HiZHistoryKey?
        if let revision = hiZOccluderRevision, revision != 0,
           camera.eyeWorld.w == Float(width), camera.viewportAndFlags.x == Float(height),
           (0..<4).allSatisfy({ column in (0..<4).allSatisfy { camera.viewProjection[column][$0].isFinite } }) {
            historyKey = HiZHistoryKey(viewProjection: camera.viewProjection, frustum: frustum,
                occluderRevision: revision, instanceCount: cullPlan.instanceCount,
                batchCount: cullPlan.batchCount)
        } else {
            historyKey = nil
        }
        let pyramidIdle = hizLastAccess == nil || hizLastAccess?.status == .completed || hizLastAccess?.status == .error
        let useCompletedHistory = HiZHistoryKey.permitsReuse(requested: useHiZOcclusion,
            prior: previousReceipt?.key, current: historyKey,
            previousCompleted: previousReceipt?.command.status == .completed, pyramidIdle: pyramidIdle)

        // 1. Cull against a completed, compatible pyramid only.
        var didUseHiZ = false
        if useCompletedHistory {
            let hiz = GPUCullPass.HiZParameters(viewProjection: camera.viewProjection,
                                                viewportWidth: width, viewportHeight: height,
                                                maxMipLevel: hiZPass.mipLevels - 1)
            didUseHiZ = cullPass.encodeHiZ(command: command, plan: cullPlan, frustum: frustum, hiz: hiz,
                                     hiZPyramid: hiZPass.pyramidTexture, boundsBuffer: boundsBuffer,
                                     batchBaseOffsetsBuffer: batchBaseOffsetsBuffer,
                                     batchCapacitiesBuffer: batchCapacitiesBuffer,
                                     visibleIndicesBuffer: visibleIndicesBuffer,
                                     batchCountsBuffer: batchCountsBuffer,
                                     indirectArgsBuffer: indirectArgsBuffer)
            if didUseHiZ { hizLastAccess = command }
        }
        if !didUseHiZ {
            guard cullPass.encode(command: command, plan: cullPlan, frustum: frustum,
                                  boundsBuffer: boundsBuffer, batchBaseOffsetsBuffer: batchBaseOffsetsBuffer,
                                  batchCapacitiesBuffer: batchCapacitiesBuffer,
                                  visibleIndicesBuffer: visibleIndicesBuffer,
                                  batchCountsBuffer: batchCountsBuffer,
                                  indirectArgsBuffer: indirectArgsBuffer) else { return false }
        }

        // 2. Main MRT Forward+ pass (color0 = HDR rgba16Float, color1 = velocity rg16Float).
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = sceneHDRTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clearColor
        pass.colorAttachments[1].texture = velocityTexture
        pass.colorAttachments[1].loadAction = .clear
        pass.colorAttachments[1].storeAction = .store
        pass.colorAttachments[1].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[2].texture = ssrMaskTexture
        pass.colorAttachments[2].loadAction = .clear
        pass.colorAttachments[2].storeAction = .store
        pass.colorAttachments[2].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.depthAttachment.texture = depthTexture
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1.0

        guard let enc = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.label = "AEGIS Prod Forward+ V2 MRT"
        enc.setRenderPipelineState(renderPipeline)
        enc.setDepthStencilState(depthState)

        var cam = camera; var csm = cascades; var pg = probeGrid; var cp = clusterParams
        enc.setVertexBytes(&cam, length: MemoryLayout<Camera>.stride, index: 0)
        enc.setVertexBuffer(vertexBuffer, offset: 0, index: 1)
        enc.setVertexBuffer(instancesBuffer, offset: 0, index: 2)
        enc.setVertexBuffer(visibleIndicesBuffer, offset: 0, index: 3)

        enc.setFragmentBytes(&cam, length: MemoryLayout<Camera>.stride, index: 0)
        enc.setFragmentBuffer(materialsBuffer, offset: 0, index: 1)
        enc.setFragmentBytes(&csm, length: MemoryLayout<CascadesUniform>.stride, index: 2)
        enc.setFragmentBytes(&pg, length: MemoryLayout<ProbeGridUniform>.stride, index: 3)
        enc.setFragmentBuffer(probeSHBuffer, offset: 0, index: 4)
        enc.setFragmentBytes(&cp, length: MemoryLayout<ProductionFramePipeline.ClusterGridParams>.stride, index: 5)
        enc.setFragmentBuffer(clusterRangesBuffer, offset: 0, index: 6)
        enc.setFragmentBuffer(clusterLightIndicesBuffer, offset: 0, index: 7)
        enc.setFragmentBuffer(localLightsBuffer, offset: 0, index: 8)

        enc.setFragmentTexture(brdfLUTTexture, index: 0)
        enc.setFragmentTexture(cascadeShadowArray ?? fallbackShadowArray, index: 1)
        enc.setFragmentTexture(specularCube ?? fallbackCube, index: 2)
        enc.setFragmentTexture(albedoArray ?? fallbackTexArraySRGB, index: 3)
        enc.setFragmentTexture(normalArray ?? fallbackTexArray, index: 4)
        enc.setFragmentTexture(ormArray ?? fallbackTexArray, index: 5)
        enc.setFragmentTexture(emissiveArray ?? fallbackTexArraySRGB, index: 6)

        for batch in batches {
            var baseOffset = batch.batchBaseOffset
            enc.setVertexBytes(&baseOffset, length: MemoryLayout<UInt32>.stride, index: 4)
            let off = batch.batchIndex * MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride
            enc.drawIndexedPrimitives(type: .triangle, indexType: batch.indexType,
                                      indexBuffer: indexBuffer, indexBufferOffset: batch.indexBufferOffset,
                                      indirectBuffer: indirectArgsBuffer, indirectBufferOffset: off)
        }
        if !translucentBatches.isEmpty {
            enc.setRenderPipelineState(glassPipeline)
            enc.setDepthStencilState(glassDepthState)
            for batch in translucentBatches {
                var baseOffset = batch.batchBaseOffset
                enc.setVertexBytes(&baseOffset, length: MemoryLayout<UInt32>.stride, index: 4)
                let off = batch.batchIndex * MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride
                enc.drawIndexedPrimitives(type: .triangle, indexType: batch.indexType,
                                          indexBuffer: indexBuffer, indexBufferOffset: batch.indexBufferOffset,
                                          indirectBuffer: indirectArgsBuffer, indirectBufferOffset: off)
            }
        }
        enc.endEncoding()

        // 3. Skip rebuild when prior access is in flight or provenance
        // is absent. The same command may read then rebuild, in sequence.
        var rebuilt = false
        if rebuildHiZAfterRender && pyramidIdle && historyKey != nil {
            guard hiZPass.encode(depthSource: depthTexture, command: command) else { return false }
            hizLastAccess = command
            rebuilt = true
        }

        // 4. HDR Bloom -> AgX resolve.
        if resolveToneMap {
            guard toneMapPass.encodeWithBloom(sourceHDR: sceneHDRTexture,
                                               bloomPass: bloomPass,
                                               scratchHalfA: bloomHalfA,
                                               scratchHalfB: bloomHalfB,
                                               compositedHDR: compositedHDRTexture,
                                               output: output,
                                               bloomSettings: bloomSettings,
                                               command: command,
                                               exposureOverride: exposureOverride) else { return false }
        }
        if rebuilt, let key = historyKey {
            hizReceipt = HiZReceipt(key: key, command: command)
        }
        lastFrameUsedHiZ = didUseHiZ
        return true
    }

    /// Renders all cascades (1...4) into slices of a `depth2d_array` texture with per-cascade
    /// light-frustum culling via `GPUCullPass`. Ready to pass directly into `encodeFrame(...)`.
    @discardableResult
    public func encodeCascades(
        command: any MTLCommandBuffer,
        plan: CascadedShadowPlan,
        shadowArray: any MTLTexture,
        cullPlan: GPUCullPlan,
        vertexBuffer: any MTLBuffer,
        indexBuffer: any MTLBuffer,
        instancesBuffer: any MTLBuffer,
        boundsBuffer: any MTLBuffer,
        batchBaseOffsetsBuffer: any MTLBuffer,
        batchCapacitiesBuffer: any MTLBuffer,
        visibleIndicesBuffer: any MTLBuffer,
        batchCountsBuffer: any MTLBuffer,
        indirectArgsBuffer: any MTLBuffer,
        batches: [ProductionFramePipeline.BatchDraw],
        activeLODMask: UInt32 = .max
    ) -> Bool {
        guard shadowArray.textureType == .type2DArray,
              shadowArray.pixelFormat == .depth32Float,
              shadowArray.arrayLength >= plan.cascades.count,
              ProductionFramePipeline.batchesMatchCullPartition(batches, plan: cullPlan,
                offsets: batchBaseOffsetsBuffer, device: command.device) else { return false }

        for (slice, cascade) in plan.cascades.enumerated() {
            let lightFrustum = GPUCullPlan.FrustumPlanes(viewProjection: cascade.viewProjection)
            guard cullPass.encode(command: command, plan: cullPlan, frustum: lightFrustum,
                                  boundsBuffer: boundsBuffer,
                                  batchBaseOffsetsBuffer: batchBaseOffsetsBuffer,
                                  batchCapacitiesBuffer: batchCapacitiesBuffer,
                                  visibleIndicesBuffer: visibleIndicesBuffer,
                                  batchCountsBuffer: batchCountsBuffer,
                                  indirectArgsBuffer: indirectArgsBuffer,
                                  activeLODMask: activeLODMask) else { return false }

            let sPass = MTLRenderPassDescriptor()
            sPass.depthAttachment.texture = shadowArray
            sPass.depthAttachment.slice = slice
            sPass.depthAttachment.loadAction = .clear
            sPass.depthAttachment.storeAction = .store
            sPass.depthAttachment.clearDepth = 1.0
            guard let enc = command.makeRenderCommandEncoder(descriptor: sPass) else { return false }
            enc.label = "AEGIS V2 CSM Slice \(slice)"
            enc.setRenderPipelineState(shadowPipeline)
            enc.setDepthStencilState(depthState)
            var lvp = cascade.viewProjection
            enc.setVertexBytes(&lvp, length: MemoryLayout<simd_float4x4>.stride, index: 0)
            enc.setVertexBuffer(vertexBuffer, offset: 0, index: 1)
            enc.setVertexBuffer(instancesBuffer, offset: 0, index: 2)
            enc.setVertexBuffer(visibleIndicesBuffer, offset: 0, index: 3)
            for batch in batches {
                var baseOffset = batch.batchBaseOffset
                enc.setVertexBytes(&baseOffset, length: MemoryLayout<UInt32>.stride, index: 4)
                let off = batch.batchIndex * MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride
                enc.drawIndexedPrimitives(type: .triangle, indexType: batch.indexType,
                                          indexBuffer: indexBuffer, indexBufferOffset: batch.indexBufferOffset,
                                          indirectBuffer: indirectArgsBuffer, indirectBufferOffset: off)
            }
            enc.endEncoding()
        }
        return true
    }
}
