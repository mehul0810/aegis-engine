import Foundation
import Metal
import simd

/// Unified opt-in Forward+ production rendering pipeline that integrates:
/// - `GPUCullPass` (reset -> frustum/LOD cull -> clamped indirect draw args)
/// - `SceneMeshIndexFormat.uint32` indirect indexed draws (no 65,535-vertex limit)
/// - `ClusteredLightGrid` (up to 1,024 dynamic local lights per view)
/// - `IBLSpecEnvironment` (`rg16Float` split-sum GGX DFG BRDF LUT + optional specular cubemap)
/// - `StreetDirectionalShadow` (configurable 512–4096 depth PCF 3x3 shadow map)
/// - `HDRBloomPass` -> `ToneMapPass` (`.agx(...)` or `.pbrNeutral(...)`) display resolve.
///
/// Existing `SceneSnapshotRenderer` contracts and SHA-pinned legacy `Street.metal`
/// pipelines remain untouched.
public final class ProductionFramePipeline {
    public enum Failure: Error, Equatable {
        case invalidDimensions
        case budgetExceeded(required: Int, limit: Int)
        case invalidLightCount(Int)
        case invalidBatchConfiguration
        case resourceAllocation
        case shaderMissing(String)
        case encodeRejected
    }

    public struct CameraUniform: Equatable, Sendable {
        public var view: simd_float4x4
        public var viewProjection: simd_float4x4
        public var lightViewProjection: simd_float4x4
        public var eyeWorld: SIMD4<Float>          // w = shadow enabled (0/1)
        public var sunDirection: SIMD4<Float>      // xyz = toward light, w = shadow bias
        public var sunColorIntensity: SIMD4<Float> // rgb = linear color, w = intensity
        public var skyZenith: SIMD4<Float>         // rgb = upper hemisphere, w = ibl intensity
        public var skyHorizon: SIMD4<Float>        // rgb = lower hemisphere, w = specCube enabled (0/1)

        public init(view: simd_float4x4,
                    viewProjection: simd_float4x4,
                    lightViewProjection: simd_float4x4 = matrix_identity_float4x4,
                    eyeWorld: SIMD3<Float>,
                    shadowEnabled: Bool = false,
                    sunDirection: SIMD3<Float> = simd_normalize(SIMD3(-0.6, 0.75, 0.3)),
                    shadowBias: Float = 0.002,
                    sunColor: SIMD3<Float> = SIMD3(1, 0.96, 0.9),
                    sunIntensity: Float = 3.0,
                    skyZenith: SIMD3<Float> = SIMD3(0.35, 0.5, 0.8),
                    skyHorizon: SIMD3<Float> = SIMD3(0.18, 0.17, 0.16),
                    iblIntensity: Float = 1.0,
                    usesSpecularCube: Bool = false) {
            self.view = view
            self.viewProjection = viewProjection
            self.lightViewProjection = lightViewProjection
            self.eyeWorld = SIMD4(eyeWorld, shadowEnabled ? 1 : 0)
            self.sunDirection = SIMD4(simd_normalize(sunDirection), shadowBias)
            self.sunColorIntensity = SIMD4(sunColor, sunIntensity)
            self.skyZenith = SIMD4(skyZenith, iblIntensity)
            self.skyHorizon = SIMD4(skyHorizon, usesSpecularCube ? 1 : 0)
        }
    }

    public struct Vertex: Equatable, Sendable {
        public var position: SIMD4<Float>
        public var normal: SIMD4<Float>
        public var uv: SIMD4<Float>

        public init(position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float> = .zero) {
            self.position = SIMD4(position, 1)
            self.normal = SIMD4(simd_length_squared(normal) > 1e-8 ? simd_normalize(normal) : SIMD3(0, 1, 0), 0)
            self.uv = SIMD4(uv.x, uv.y, 0, 0)
        }
    }

    public struct Instance: Equatable, Sendable {
        public var model: simd_float4x4
        public var tint: SIMD4<Float>
        public var metadata: SIMD4<UInt32> // x = materialIndex

        public init(model: simd_float4x4, tint: SIMD3<Float> = .one, materialIndex: UInt32 = 0) {
            self.model = model
            self.tint = SIMD4(tint, 1)
            self.metadata = SIMD4(materialIndex, 0, 0, 0)
        }
    }

    public struct Material: Equatable, Sendable {
        public var baseColor: SIMD4<Float>
        public var pbr: SIMD4<Float>      // x = metallic, y = roughness, z = ao
        public var emissive: SIMD4<Float> // rgb = linear emissive

        public init(baseColor: SIMD3<Float>,
                    metallic: Float = 0,
                    roughness: Float = 0.5,
                    ao: Float = 1,
                    emissive: SIMD3<Float> = .zero) {
            self.baseColor = SIMD4(baseColor, 1)
            self.pbr = SIMD4(min(max(metallic, 0), 1), min(max(roughness, 0.04), 1), min(max(ao, 0), 1), 0)
            self.emissive = SIMD4(emissive, 0)
        }
    }

    public struct LocalLight: Equatable, Sendable {
        public var positionAndRange: SIMD4<Float>   // xyz = view-space position, w = range meters
        public var colorAndIntensity: SIMD4<Float>  // rgb = linear color, w = intensity
        public var directionAndOuter: SIMD4<Float>  // xyz = view-space spot dir, w = outer cos (-1 point)
        public var innerAndReserved: SIMD4<Float>   // x = inner cos

        public init(viewPosition: SIMD3<Float>,
                    rangeMeters: Float,
                    linearColor: SIMD3<Float>,
                    intensity: Float,
                    spotDirection: SIMD3<Float>? = nil,
                    innerCosine: Float = 0.9,
                    outerCosine: Float = 0.7) {
            self.positionAndRange = SIMD4(viewPosition, rangeMeters)
            self.colorAndIntensity = SIMD4(linearColor, intensity)
            if let spotDirection {
                self.directionAndOuter = SIMD4(simd_normalize(spotDirection), outerCosine)
                self.innerAndReserved = SIMD4(innerCosine, 0, 0, 0)
            } else {
                self.directionAndOuter = SIMD4(0, 0, -1, -1)
                self.innerAndReserved = .zero
            }
        }
    }

    public struct ClusterGridParams: Equatable, Sendable {
        public let clustersX: UInt32
        public let clustersY: UInt32
        public let clustersZ: UInt32
        public let viewportWidth: UInt32
        public let viewportHeight: UInt32
        public let nearMeters: Float
        public let farMeters: Float
        public let inverseLogRatio: Float

        public init(configuration: ClusteredLightGrid.Configuration, width: Int, height: Int) {
            clustersX = UInt32(configuration.clustersX)
            clustersY = UInt32(configuration.clustersY)
            clustersZ = UInt32(configuration.clustersZ)
            viewportWidth = UInt32(width)
            viewportHeight = UInt32(height)
            nearMeters = configuration.nearMeters
            farMeters = configuration.farMeters
            inverseLogRatio = 1.0 / max(log(configuration.farMeters / configuration.nearMeters), 1e-6)
        }

        public static let disabled = ClusterGridParams(
            clustersX: 0, clustersY: 0, clustersZ: 0, viewportWidth: 1, viewportHeight: 1,
            nearMeters: 0.1, farMeters: 100, inverseLogRatio: 1)

        private init(clustersX: UInt32, clustersY: UInt32, clustersZ: UInt32,
                     viewportWidth: UInt32, viewportHeight: UInt32,
                     nearMeters: Float, farMeters: Float, inverseLogRatio: Float) {
            self.clustersX = clustersX
            self.clustersY = clustersY
            self.clustersZ = clustersZ
            self.viewportWidth = viewportWidth
            self.viewportHeight = viewportHeight
            self.nearMeters = nearMeters
            self.farMeters = farMeters
            self.inverseLogRatio = inverseLogRatio
        }
    }

    public struct BatchDraw: Equatable, Sendable {
        public let indexBufferOffset: Int
        public let batchBaseOffset: UInt32
        public let batchIndex: Int
        public let indexType: MTLIndexType

        public init(indexBufferOffset: Int = 0,
                    batchBaseOffset: UInt32,
                    batchIndex: Int,
                    indexType: MTLIndexType = .uint32) {
            self.indexBufferOffset = indexBufferOffset
            self.batchBaseOffset = batchBaseOffset
            self.batchIndex = batchIndex
            self.indexType = indexType
        }
    }

    /// Draws consume the same immutable shared partition used by the cull
    /// pass; callers must keep offsets and indirect baseInstance (zero)
    /// unchanged until GPU completion.
    static func batchesMatchCullPartition(_ batches: [BatchDraw], plan: GPUCullPlan,
                                          offsets: any MTLBuffer, device: any MTLDevice) -> Bool {
        guard !batches.isEmpty, batches.count <= plan.batchCount,
              offsets.device === device, offsets.storageMode == .shared,
              offsets.length >= plan.batchCount * MemoryLayout<UInt32>.stride else { return false }
        let values = offsets.contents().bindMemory(to: UInt32.self, capacity: plan.batchCount)
        return batches.allSatisfy { batch in
            (0..<plan.batchCount).contains(batch.batchIndex) &&
            values[batch.batchIndex] == batch.batchBaseOffset
        }
    }

    public struct Configuration: Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let shadowResolution: Int
        public let maximumLogicalBytes: Int
        public let iblLUTSize: Int

        public init?(width: Int, height: Int,
                     shadowResolution: Int = 2_048,
                     maximumLogicalBytes: Int = 512 * 1_024 * 1_024,
                     iblLUTSize: Int = 128) {
            guard (16...4_096).contains(width), (16...4_096).contains(height),
                  StreetDirectionalShadow.supportedResolutions.contains(shadowResolution),
                  maximumLogicalBytes > 0,
                  (32...IBLSpecEnvironment.maximumLUTSize).contains(iblLUTSize),
                  iblLUTSize & (iblLUTSize - 1) == 0 else { return nil }
            self.width = width
            self.height = height
            self.shadowResolution = shadowResolution
            self.maximumLogicalBytes = maximumLogicalBytes
            self.iblLUTSize = iblLUTSize
        }

        public var halfWidth: Int { max(1, width / 2) }
        public var halfHeight: Int { max(1, height / 2) }

        public var estimatedLogicalBytes: Int {
            let fullRGBA16 = width * height * 8
            let fullDepth32 = width * height * 4
            let halfRGBA16 = halfWidth * halfHeight * 8
            let shadowBytes = shadowResolution * shadowResolution * 4
            let lutBytes = iblLUTSize * iblLUTSize * 4
            // sceneHDR + compositedHDR + depth + bloomHalfA + bloomHalfB + defaultShadow + brdfLUT
            return fullRGBA16 * 2 + fullDepth32 + halfRGBA16 * 2 + shadowBytes + lutBytes
        }
    }

    public let device: any MTLDevice
    public let configuration: Configuration
    public let logicalTextureBytes: Int
    public let cullPass: GPUCullPass
    public let bloomPass: HDRBloomPass
    public let toneMapPass: ToneMapPass
    public let brdfLUTTexture: any MTLTexture

    public let sceneHDRTexture: any MTLTexture
    public let compositedHDRTexture: any MTLTexture
    public let depthTexture: any MTLTexture
    public let bloomHalfA: any MTLTexture
    public let bloomHalfB: any MTLTexture
    public let fallbackShadowTexture: any MTLTexture
    public let fallbackSpecularCube: any MTLTexture

    private let forwardPipeline: any MTLRenderPipelineState
    private let shadowPipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState

    public init(device: any MTLDevice,
                configuration: Configuration,
                toneMapStyle: ToneMapPass.Style? = nil,
                iblSampleCount: Int = 64) throws {
        guard MemoryLayout<CameraUniform>.stride == 272,
              MemoryLayout<Vertex>.stride == 48,
              MemoryLayout<Instance>.stride == 96,
              MemoryLayout<Material>.stride == 48,
              MemoryLayout<LocalLight>.stride == 64,
              MemoryLayout<ClusterGridParams>.stride == 32 else {
            throw Failure.resourceAllocation
        }
        let estimated = configuration.estimatedLogicalBytes
        guard estimated <= configuration.maximumLogicalBytes else {
            throw Failure.budgetExceeded(required: estimated, limit: configuration.maximumLogicalBytes)
        }
        guard let iblEnv = IBLSpecEnvironment(lutSize: configuration.iblLUTSize, cubeFaceSize: 64, mipLevels: 1),
              let lut = iblEnv.makeBRDFLUTTexture(device: device, sampleCount: iblSampleCount) else {
            throw Failure.resourceAllocation
        }

        // Load and verify canonical shaders with SHA-256 digests.
        let forwardSource = try MetalShaderResources.Source.productionForward.load()
        let cullSource = try MetalShaderResources.Source.cullInstances.load()
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        let forwardLibrary = try device.makeLibrary(source: forwardSource, options: options)
        let cullLibrary = try device.makeLibrary(source: cullSource, options: options)

        guard let vs = forwardLibrary.makeFunction(name: "production_forward_vertex"),
              let fs = forwardLibrary.makeFunction(name: "production_forward_fragment"),
              let shadowVS = forwardLibrary.makeFunction(name: "production_shadow_vertex") else {
            throw Failure.shaderMissing("production_forward_*")
        }

        let renderDesc = MTLRenderPipelineDescriptor()
        renderDesc.label = "AEGIS Production Forward+"
        renderDesc.vertexFunction = vs
        renderDesc.fragmentFunction = fs
        renderDesc.colorAttachments[0].pixelFormat = .rgba16Float
        renderDesc.depthAttachmentPixelFormat = .depth32Float
        forwardPipeline = try device.makeRenderPipelineState(descriptor: renderDesc)

        let shadowDesc = MTLRenderPipelineDescriptor()
        shadowDesc.label = "AEGIS Production Shadow Depth"
        shadowDesc.vertexFunction = shadowVS
        shadowDesc.fragmentFunction = nil
        shadowDesc.depthAttachmentPixelFormat = .depth32Float
        shadowPipeline = try device.makeRenderPipelineState(descriptor: shadowDesc)

        let depthDesc = MTLDepthStencilDescriptor()
        depthDesc.depthCompareFunction = .lessEqual
        depthDesc.isDepthWriteEnabled = true
        guard let ds = device.makeDepthStencilState(descriptor: depthDesc) else {
            throw Failure.resourceAllocation
        }
        depthState = ds

        func makeTex(_ format: MTLPixelFormat, _ w: Int, _ h: Int,
                     _ usage: MTLTextureUsage, _ label: String) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = usage
            guard let tex = device.makeTexture(descriptor: desc) else { throw Failure.resourceAllocation }
            tex.label = label
            return tex
        }

        sceneHDRTexture = try makeTex(.rgba16Float, configuration.width, configuration.height,
                                      [.renderTarget, .shaderRead], "AEGIS Prod Scene HDR")
        compositedHDRTexture = try makeTex(.rgba16Float, configuration.width, configuration.height,
                                           [.shaderRead, .shaderWrite], "AEGIS Prod Composited HDR")
        depthTexture = try makeTex(.depth32Float, configuration.width, configuration.height,
                                   [.renderTarget, .shaderRead], "AEGIS Prod Depth")
        bloomHalfA = try makeTex(.rgba16Float, configuration.halfWidth, configuration.halfHeight,
                                 [.shaderRead, .shaderWrite], "AEGIS Prod Bloom A")
        bloomHalfB = try makeTex(.rgba16Float, configuration.halfWidth, configuration.halfHeight,
                                 [.shaderRead, .shaderWrite], "AEGIS Prod Bloom B")
        fallbackShadowTexture = try makeTex(.depth32Float, 4, 4, [.renderTarget, .shaderRead], "AEGIS Prod Fallback Shadow")

        let cubeDesc = MTLTextureDescriptor.textureCubeDescriptor(
            pixelFormat: .rgba16Float, size: 1, mipmapped: false)
        cubeDesc.storageMode = .shared
        cubeDesc.usage = .shaderRead
        guard let cube = device.makeTexture(descriptor: cubeDesc) else { throw Failure.resourceAllocation }
        cube.label = "AEGIS Prod Fallback Cube"
        let zeroPixel: [UInt16] = [0, 0, 0, 0]
        zeroPixel.withUnsafeBytes { raw in
            for face in 0..<6 {
                cube.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: face,
                             withBytes: raw.baseAddress!, bytesPerRow: 8, bytesPerImage: 8)
            }
        }
        fallbackSpecularCube = cube

        let defaultExposure = ToneMapPass.Exposure(stops: 0)!
        cullPass = try GPUCullPass(device: device, library: cullLibrary)
        bloomPass = try HDRBloomPass(device: device)
        toneMapPass = try ToneMapPass(device: device, style: toneMapStyle ?? .agx(exposure: defaultExposure))
        brdfLUTTexture = lut
        self.device = device
        self.configuration = configuration
        logicalTextureBytes = estimated
    }

    /// Encodes a complete production Forward+ frame on one command buffer:
    /// 1. `GPUCullPass` (reset -> frustum/LOD cull -> indirect arg finalize)
    /// 2. Optional directional shadow depth pass (indirect draw)
    /// 3. Main HDR Forward+ render pass (indirect `UInt32`/`UInt16` indexed draws, clustered lights, IBL BRDF LUT)
    /// 4. `HDRBloomPass` -> `ToneMapPass` (`.agx(...)` / `.pbrNeutral(...)`) resolve into `output`.
    @discardableResult
    public func encodeFrame(
        command: any MTLCommandBuffer,
        camera: CameraUniform,
        frustum: GPUCullPlan.FrustumPlanes,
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
        batches: [BatchDraw],
        clusterParams: ClusterGridParams,
        clusterRangesBuffer: any MTLBuffer,
        clusterLightIndicesBuffer: any MTLBuffer,
        localLightsBuffer: any MTLBuffer,
        shadowMap: (any MTLTexture)? = nil,
        specularCube: (any MTLTexture)? = nil,
        bloomSettings: HDRBloomPass.Settings = .cinematic,
        clearColor: MTLClearColor = MTLClearColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1),
        output: any MTLTexture,
        activeLODMask: UInt32 = .max,
        renderShadows: Bool = false,
        shadowFrustum: GPUCullPlan.FrustumPlanes? = nil,
        shadowVisibleIndicesBuffer: (any MTLBuffer)? = nil,
        shadowBatchCountsBuffer: (any MTLBuffer)? = nil,
        shadowIndirectArgsBuffer: (any MTLBuffer)? = nil,
        exposureOverride: ToneMapPass.Exposure? = nil
    ) -> Bool {
        guard Self.batchesMatchCullPartition(batches, plan: cullPlan,
                  offsets: batchBaseOffsetsBuffer, device: command.device),
              output.width == configuration.width,
              output.height == configuration.height,
              command.device === device else { return false }

        // 1. GPU frustum & LOD culling -> finalized indirect draw arguments.
        guard cullPass.encode(command: command,
                              plan: cullPlan,
                              frustum: frustum,
                              boundsBuffer: boundsBuffer,
                              batchBaseOffsetsBuffer: batchBaseOffsetsBuffer,
                              batchCapacitiesBuffer: batchCapacitiesBuffer,
                              visibleIndicesBuffer: visibleIndicesBuffer,
                              batchCountsBuffer: batchCountsBuffer,
                              indirectArgsBuffer: indirectArgsBuffer,
                              activeLODMask: activeLODMask) else { return false }

        // 2. Optional directional shadow depth pass with dedicated light-frustum culling when supplied.
        if renderShadows, let shadowMap, shadowMap.pixelFormat == .depth32Float,
           shadowMap.usage.contains(.renderTarget) {
            let sVisible: any MTLBuffer
            let sIndirect: any MTLBuffer
            if let shadowFrustum, let shadowVisibleIndicesBuffer,
               let shadowBatchCountsBuffer, let shadowIndirectArgsBuffer {
                guard cullPass.encode(command: command,
                                      plan: cullPlan,
                                      frustum: shadowFrustum,
                                      boundsBuffer: boundsBuffer,
                                      batchBaseOffsetsBuffer: batchBaseOffsetsBuffer,
                                      batchCapacitiesBuffer: batchCapacitiesBuffer,
                                      visibleIndicesBuffer: shadowVisibleIndicesBuffer,
                                      batchCountsBuffer: shadowBatchCountsBuffer,
                                      indirectArgsBuffer: shadowIndirectArgsBuffer,
                                      activeLODMask: activeLODMask) else { return false }
                sVisible = shadowVisibleIndicesBuffer
                sIndirect = shadowIndirectArgsBuffer
            } else {
                sVisible = visibleIndicesBuffer
                sIndirect = indirectArgsBuffer
            }

            let shadowPass = MTLRenderPassDescriptor()
            shadowPass.depthAttachment.texture = shadowMap
            shadowPass.depthAttachment.loadAction = .clear
            shadowPass.depthAttachment.storeAction = .store
            shadowPass.depthAttachment.clearDepth = 1.0
            guard let sEnc = command.makeRenderCommandEncoder(descriptor: shadowPass) else { return false }
            sEnc.label = "AEGIS Prod Shadow Pass"
            sEnc.setRenderPipelineState(shadowPipeline)
            sEnc.setDepthStencilState(depthState)
            var lvp = camera.lightViewProjection
            sEnc.setVertexBytes(&lvp, length: MemoryLayout<simd_float4x4>.stride, index: 0)
            sEnc.setVertexBuffer(vertexBuffer, offset: 0, index: 1)
            sEnc.setVertexBuffer(instancesBuffer, offset: 0, index: 2)
            sEnc.setVertexBuffer(sVisible, offset: 0, index: 3)
            for batch in batches {
                var baseOffset = batch.batchBaseOffset
                sEnc.setVertexBytes(&baseOffset, length: MemoryLayout<UInt32>.stride, index: 4)
                let indirectOffset = batch.batchIndex * MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride
                sEnc.drawIndexedPrimitives(type: .triangle,
                                           indexType: batch.indexType,
                                           indexBuffer: indexBuffer,
                                           indexBufferOffset: batch.indexBufferOffset,
                                           indirectBuffer: sIndirect,
                                           indirectBufferOffset: indirectOffset)
            }
            sEnc.endEncoding()
        }

        // 3. Main HDR Forward+ pass.
        let mainPass = MTLRenderPassDescriptor()
        mainPass.colorAttachments[0].texture = sceneHDRTexture
        mainPass.colorAttachments[0].loadAction = .clear
        mainPass.colorAttachments[0].storeAction = .store
        mainPass.colorAttachments[0].clearColor = clearColor
        mainPass.depthAttachment.texture = depthTexture
        mainPass.depthAttachment.loadAction = .clear
        mainPass.depthAttachment.storeAction = .store
        mainPass.depthAttachment.clearDepth = 1.0

        guard let encoder = command.makeRenderCommandEncoder(descriptor: mainPass) else { return false }
        encoder.label = "AEGIS Prod Forward+ Pass"
        encoder.setRenderPipelineState(forwardPipeline)
        encoder.setDepthStencilState(depthState)

        var cam = camera
        var cParams = clusterParams
        encoder.setVertexBytes(&cam, length: MemoryLayout<CameraUniform>.stride, index: 0)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 1)
        encoder.setVertexBuffer(instancesBuffer, offset: 0, index: 2)
        encoder.setVertexBuffer(visibleIndicesBuffer, offset: 0, index: 3)

        encoder.setFragmentBytes(&cam, length: MemoryLayout<CameraUniform>.stride, index: 0)
        encoder.setFragmentBuffer(materialsBuffer, offset: 0, index: 1)
        encoder.setFragmentBytes(&cParams, length: MemoryLayout<ClusterGridParams>.stride, index: 2)
        encoder.setFragmentBuffer(clusterRangesBuffer, offset: 0, index: 3)
        encoder.setFragmentBuffer(clusterLightIndicesBuffer, offset: 0, index: 4)
        encoder.setFragmentBuffer(localLightsBuffer, offset: 0, index: 5)

        encoder.setFragmentTexture(brdfLUTTexture, index: 0)
        encoder.setFragmentTexture(shadowMap ?? fallbackShadowTexture, index: 1)
        encoder.setFragmentTexture(specularCube ?? fallbackSpecularCube, index: 2)

        for batch in batches {
            var baseOffset = batch.batchBaseOffset
            encoder.setVertexBytes(&baseOffset, length: MemoryLayout<UInt32>.stride, index: 4)
            let indirectOffset = batch.batchIndex * MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride
            encoder.drawIndexedPrimitives(type: .triangle,
                                       indexType: batch.indexType,
                                       indexBuffer: indexBuffer,
                                       indexBufferOffset: batch.indexBufferOffset,
                                       indirectBuffer: indirectArgsBuffer,
                                       indirectBufferOffset: indirectOffset)
        }
        encoder.endEncoding()

        // 4. HDR Bloom -> AgX / PBR Neutral display resolve.
        return toneMapPass.encodeWithBloom(sourceHDR: sceneHDRTexture,
                                           bloomPass: bloomPass,
                                           scratchHalfA: bloomHalfA,
                                           scratchHalfB: bloomHalfB,
                                           compositedHDR: compositedHDRTexture,
                                           output: output,
                                           bloomSettings: bloomSettings,
                                           command: command,
                                           exposureOverride: exposureOverride)
    }
}
