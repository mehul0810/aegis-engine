import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal
import MetalFX
import simd

/// Production Forward+ V2 renderer for Courtyard House wiring together:
/// - Unified `UInt32` geometry with MikkTSpace tangents (`TangentSpaceBuilder`)
/// - Mipmapped PBR `texture2d_array` atlases (albedo sRGB, tangent normal, ORM, emissive)
///   sourced from all CC0 `HouseFixtures/*.surface` maps, MakeHuman portraits, scans,
///   and procedural finish/contact maps
/// - Prefiltered 6-face mipmapped GGX sky specular cubemaps (`IBLSpecEnvironment`)
/// - 4-cascade texel-snapped `depth2d_array` PCF 3×3 CSM shadows (`CascadedShadowPlan`)
/// - Localized 12×4×14 L2 SH `IrradianceProbeGrid` GI (indoor warm bounce + outdoor sky/lawn)
/// - `ClusteredLightGrid` dynamic local lights (16×9×24 froxels)
/// - `GPUCullPass` + `HiZOcclusionPass` GPU-driven indirect drawing (opaque + translucent glazing)
/// - `ScreenSpaceEffectsPass` (GTAO + SSR + exponential volumetric fog + Mie sun scattering)
///   coupled to authoritative `WeatherConsequenceState`
/// - Optional `ProductionTemporalUpscalePass` (MetalFX 2× reconstruction + single Bloom + AgX resolve).
@MainActor
final class HomeProductionRenderer {
    struct Settings: Equatable {
        var renderWidth: Int
        var renderHeight: Int
        var useMetalFX2x: Bool
        var useHiZOcclusion: Bool
        var enableCSM: Bool
        var enableProbeGI: Bool
        var enableScreenSpaceEffects: Bool
        var shadowResolution: Int

        var outputWidth: Int { useMetalFX2x ? renderWidth * 2 : renderWidth }
        var outputHeight: Int { useMetalFX2x ? renderHeight * 2 : renderHeight }

        static let interactive1080p = Settings(
            renderWidth: 1920, renderHeight: 1080, useMetalFX2x: false, useHiZOcclusion: true,
            enableCSM: true, enableProbeGI: true, enableScreenSpaceEffects: true, shadowResolution: 2048)

        static let preview540p = Settings(
            renderWidth: 960, renderHeight: 540, useMetalFX2x: false, useHiZOcclusion: true,
            enableCSM: true, enableProbeGI: true, enableScreenSpaceEffects: true, shadowResolution: 2048)

        static let mfx4K = Settings(
            renderWidth: 1920, renderHeight: 1080, useMetalFX2x: true, useHiZOcclusion: true,
            enableCSM: true, enableProbeGI: true, enableScreenSpaceEffects: true, shadowResolution: 2048)

        static let native4K = Settings(
            renderWidth: 3840, renderHeight: 2160, useMetalFX2x: false, useHiZOcclusion: true,
            enableCSM: true, enableProbeGI: true, enableScreenSpaceEffects: true, shadowResolution: 2048)
    }

    struct FrameTelemetry {
        let gpuMilliseconds: Double
        let cpuEncodeMilliseconds: Double
        let instanceCount: Int
        let batchCount: Int
        let triangleCount: Int
        let localLightCount: Int
        let weatherWetness: Float
        let fogExtinction: Float
        let usedMetalFX: Bool
    }

    private struct BatchMeta {
        let meshID: SceneRenderIdentifier
        let materialIndex: UInt32
        let isTranslucent: Bool
        let isVault: Bool
        let isLampEmissive: Bool
        let localCenter: SIMD3<Float>
        let localRadius: Float
        let indexBufferOffset: Int
        let indexCount: Int
        let baseOffset: UInt32
        let occurrence: Int
        let batchIndex: Int
    }

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let settings: Settings
    let v2Pass: ProductionForwardV2Pass
    let ssEffectsPass: ScreenSpaceEffectsPass
    let mfxPass: ProductionTemporalUpscalePass?
    let shadowArray: any MTLTexture

    let vertexCount: Int
    let triangleCount: Int
    let batchCount: Int
    let materialCount: Int
    let albedoSliceCount: Int
    let normalSliceCount: Int
    let ormSliceCount: Int
    let logicalTextureBytes: Int

    private let vertexBuffer: any MTLBuffer
    private let indexBuffer: any MTLBuffer
    private let materialsBase: [ProductionForwardV2Pass.Material]
    private let materialsBuffer: any MTLBuffer
    private let batches: [BatchMeta]
    private let opaqueDraws: [ProductionFramePipeline.BatchDraw]
    private let translucentDraws: [ProductionFramePipeline.BatchDraw]
    private let batchesByMesh: [SceneRenderIdentifier: [BatchMeta]]
    private let maxInstances: Int
    private let cullPlan: GPUCullPlan

    private let instancesBuffer: any MTLBuffer
    private let boundsBuffer: any MTLBuffer
    private let batchBaseOffsetsBuffer: any MTLBuffer
    private let batchCapacitiesBuffer: any MTLBuffer
    private let visibleIndicesBuffer: any MTLBuffer
    private let batchCountsBuffer: any MTLBuffer
    private let indirectArgsBuffer: any MTLBuffer
    private let localLightsBuffer: any MTLBuffer
    private let clusterRangesBuffer: any MTLBuffer
    private let clusterLightIndicesBuffer: any MTLBuffer
    private let clusterConfig: ClusteredLightGrid.Configuration

    private let albedoArray: (any MTLTexture)?
    private let normalArray: (any MTLTexture)?
    private let ormArray: (any MTLTexture)?
    private let emissiveArray: (any MTLTexture)?
    private let specCubes: [Int: any MTLTexture]
    private var probeBuffers: [String: (ProductionForwardV2Pass.ProbeGridUniform, any MTLBuffer)] = [:]

    private(set) var weatherState: WeatherConsequenceState = .clear
    private var previousModels: [UInt64: simd_float4x4] = [:]
    private var previousVP: simd_float4x4?
    private var lastCameraPos: SIMD3<Float>?
    private var lastWeatherMode: Int = -1
    private var hasValidHistory = false
    private var frameCounter: UInt64 = 0

    // Halton (2,3) 8-sample subpixel jitter sequence for MetalFX temporal reconstruction.
    private static let haltonOffsets: [SIMD2<Float>] = [
        SIMD2(0.0, -0.166667), SIMD2(-0.25, 0.166667), SIMD2(0.25, -0.388889), SIMD2(-0.375, -0.055556),
        SIMD2(0.125, 0.277778), SIMD2(-0.125, -0.277778), SIMD2(0.375, 0.055556), SIMD2(-0.4375, 0.388889)
    ]

    init(device: any MTLDevice, home: HomeScene, settings: Settings, precompiledDirectory: URL? = nil) throws {
        guard let queue = device.makeCommandQueue() else {
            throw HomeCheckError.failed("Metal command queue unavailable")
        }
        self.device = device
        self.queue = queue
        self.settings = settings

        let v2 = try ProductionForwardV2Pass(
            device: device, width: settings.renderWidth, height: settings.renderHeight,
            precompiledDirectory: precompiledDirectory, iblLUTSize: 128, iblSampleCount: 64)
        self.v2Pass = v2
        self.ssEffectsPass = try ScreenSpaceEffectsPass(
            device: device, width: settings.renderWidth, height: settings.renderHeight)
        if settings.useMetalFX2x {
            guard MTLFXTemporalScalerDescriptor.supportsDevice(device) else {
                throw HomeCheckError.failed("MetalFX temporal scaling is unavailable on this device")
            }
            self.mfxPass = try ProductionTemporalUpscalePass(
                device: device, inputWidth: settings.renderWidth, inputHeight: settings.renderHeight)
        } else {
            self.mfxPass = nil
        }

        let saDesc = MTLTextureDescriptor()
        saDesc.textureType = .type2DArray
        saDesc.pixelFormat = .depth32Float
        saDesc.width = settings.shadowResolution
        saDesc.height = settings.shadowResolution
        saDesc.arrayLength = 4
        saDesc.storageMode = .private
        saDesc.usage = [.renderTarget, .shaderRead]
        guard let sa = device.makeTexture(descriptor: saDesc) else {
            throw HomeCheckError.failed("CSM shadow array allocation failed")
        }
        sa.label = "Courtyard House 4-Cascade CSM"
        self.shadowArray = sa

        guard let cfg = ClusteredLightGrid.Configuration(
            clustersX: 16, clustersY: 9, clustersZ: 24, nearMeters: 0.07, farMeters: 120, maxLightsPerCluster: 32) else {
            throw HomeCheckError.failed("Clustered light config invalid")
        }
        self.clusterConfig = cfg

        // 1. Pack all Courtyard House geometry + MikkTSpace tangents + deduplicated PBR texture arrays.
        let vaultIDs = Set(home.vaultIdentifier)
        let waveIDs = home.waveIdentifiers
        let portraitIDs = home.portraitIdentifiers
        let indoorIDs = home.indoorGroupIdentifiers
        let outdoorIDs = home.outdoorMeshIdentifiers

        let albedoDim = 256
        let mapDim = 256
        var albedoSlices: [[UInt8]] = []
        var normalSlices: [[UInt8]] = []
        var ormSlices: [[UInt8]] = []
        struct SliceKey: Hashable {
            let width, height: Int
            let rgba: [UInt8]
        }
        var albedoCache: [SliceKey: Int32] = [:]
        var normalCache: [SliceKey: Int32] = [:]
        var ormCache: [SliceKey: Int32] = [:]

        func cacheSlice(width: Int, height: Int, rgba: [UInt8], targetDim: Int,
                        cache: inout [SliceKey: Int32], store: inout [[UInt8]]) -> Int32 {
            let key = SliceKey(width: width, height: height, rgba: rgba)
            if let existing = cache[key] { return existing }
            let resampled = Self.resampleRGBA(src: rgba, srcW: width, srcH: height, dstW: targetDim, dstH: targetDim)
            let index = Int32(store.count)
            store.append(resampled)
            cache[key] = index
            return index
        }

        var allVerts: [ProductionForwardV2Pass.Vertex] = []
        var allIndices: [UInt32] = []
        var materials: [ProductionForwardV2Pass.Material] = []
        var builtBatches: [BatchMeta] = []
        var baseOffsetCounter: UInt32 = 0

        // GPU compaction uses atomics. Give repeated plants separate draw slots
        // so coplanar foliage never depends on thread scheduling.
        let repetitions = home.repeatedMeshCounts

        for entry in home.meshes {
            let mesh = entry.mesh
            let id = entry.identifier
            let isVault = vaultIDs.contains(id)
            let isWave = waveIDs.contains(id)
            let isPortrait = portraitIDs.contains(id)
            let isShellVehicleGlass: Bool = {
                if case .glazing = entry.surface { return true }
                return false
            }()
            let isIndoorMesh = indoorIDs.contains(id)

            let positions = mesh.vertices.map(\.position)
            let normals = mesh.vertices.map(\.normal)
            let uvs = mesh.vertices.map(\.uv)
            let rawIndices = mesh.indices.map { UInt32($0) }
            let generatedTangents = TangentSpaceBuilder.generate(
                positions: positions, normals: normals, uvs: uvs, indices: rawIndices)

            let vertexOffset = UInt32(allVerts.count)
            allVerts.reserveCapacity(allVerts.count + mesh.vertices.count)
            for i in 0..<mesh.vertices.count {
                let v = mesh.vertices[i]
                let t = v.tangent ?? generatedTangents?[i] ?? SIMD4(1, 0, 0, 1)
                allVerts.append(.init(position: v.position, normal: v.normal, tangent: t, uv: v.uv))
            }

            // Compute local bounding sphere once per mesh.
            var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            for p in positions {
                minP = simd_min(minP, p)
                maxP = simd_max(maxP, p)
            }
            let localCenter = (minP + maxP) * 0.5
            let localRadius = max(simd_length(maxP - localCenter), 0.1)

            let matByHandle = Dictionary(uniqueKeysWithValues: mesh.materials.map { ($0.handle, $0) })

            for submesh in mesh.submeshes {
                guard let mat = matByHandle[submesh.material] else { continue }
                let handleRaw = mat.handle.rawValue
                // Outdoor porous surfaces darken and form a thin glossy film when wet.
                let isHomeMaterial = !isPortrait && !isWave && !isVault && (isIndoorMesh || outdoorIDs.contains(id))
                let isHomeGlass = isHomeMaterial && (handleRaw == HomeFinish.glass.rawValue || handleRaw == HomeFinish.windscreen.rawValue)
                let isHomeLamp = isHomeMaterial && handleRaw == HomeFinish.light.rawValue
                let isHomeWater = isWave
                let isHomeCarPaint = isHomeMaterial && handleRaw == HomeFinish.paint.rawValue
                let isHomeWalnut = isHomeMaterial && handleRaw == HomeFinish.walnut.rawValue
                let isHomeStone = isHomeMaterial && (handleRaw == HomeFinish.honedStone.rawValue || handleRaw == HomeFinish.marble.rawValue)
                let isGlazing = isShellVehicleGlass || isHomeGlass
                let isWater = isHomeWater

                var albedoSlice: Int32 = -1
                if let base = mat.baseColor {
                    albedoSlice = cacheSlice(width: base.width, height: base.height, rgba: base.rgba,
                                             targetDim: albedoDim, cache: &albedoCache, store: &albedoSlices)
                }
                var normalSlice: Int32 = -1
                if let nm = mat.normalMap {
                    normalSlice = cacheSlice(width: nm.width, height: nm.height, rgba: nm.rgba,
                                             targetDim: mapDim, cache: &normalCache, store: &normalSlices)
                }
                var ormSlice: Int32 = -1
                if let mr = mat.metallicRoughnessMap {
                    ormSlice = cacheSlice(width: mr.width, height: mr.height, rgba: mr.rgba,
                                          targetDim: mapDim, cache: &ormCache, store: &ormSlices)
                }

                let resolvedMR = mat.resolvedMetallicRoughness
                let metallic = isHomeCarPaint ? 0.65 : (resolvedMR?.metallic ?? 0.0)
                let roughness: Float = isHomeCarPaint ? 0.16 : (isHomeWalnut ? 0.48 : (isHomeStone ? 0.30 : (resolvedMR?.roughness ?? 0.78)))

                var flags: ProductionForwardV2Pass.MaterialFlags = []
                if isVault { flags.insert(.unlit) }
                if isGlazing { flags.insert(.translucentGlazing); flags.insert(.clearcoat) }
                if isWater { flags.insert(.water); flags.insert(.clearcoat); flags.insert(.weatherWettable) }
                if isPortrait && handleRaw == 0 { flags.insert(.subsurfaceSkin) }
                if isPortrait && handleRaw == 1 { flags.insert(.clearcoat) }
                if (isHomeCarPaint || isHomeStone || mat.clearcoatFactor > 0.25) && !isVault && !isHomeWalnut {
                    flags.insert(.clearcoat)
                }
                // Outdoor porous surfaces darken and turn glossy under rain.
                let shelteredFlag: Bool = {
                    guard let mr = mat.metallicRoughnessMap, mr.rgba.count >= 4 else { return isIndoorMesh }
                    return mr.rgba[3] == 0
                }()
                if !shelteredFlag && !isVault && !isPortrait && !isGlazing && !isHomeLamp {
                    flags.insert(.weatherWettable)
                }

                let emissive: SIMD3<Float> = isHomeLamp
                    ? SIMD3<Float>(4.8, 3.1, 1.55)
                    : (mat.emissiveFactor * (isVault ? 1.0 : 2.2))

                let matIndex = UInt32(materials.count)
                materials.append(.init(
                    baseColor: isVault ? SIMD3(1.12, 1.15, 1.24) : mat.linearColor,
                    metallic: metallic,
                    roughness: roughness,
                    ao: 1.0,
                    normalScale: mat.normalScale,
                    emissive: emissive,
                    albedoSlice: albedoSlice,
                    normalSlice: normalSlice,
                    ormSlice: ormSlice,
                    emissiveSlice: -1,
                    flags: flags
                ))

                let startByteOffset = allIndices.count * MemoryLayout<UInt32>.stride
                allIndices.reserveCapacity(allIndices.count + submesh.indexRange.count)
                for idxPos in submesh.indexRange {
                    allIndices.append(vertexOffset + UInt32(mesh.indices[idxPos]))
                }
                for occurrence in 0..<(repetitions[id] ?? 1) {
                    let bIndex = builtBatches.count
                    builtBatches.append(BatchMeta(
                        meshID: id,
                        materialIndex: matIndex,
                        isTranslucent: isGlazing || isWater,
                        isVault: isVault,
                        isLampEmissive: isHomeLamp,
                        localCenter: localCenter,
                        localRadius: localRadius,
                        indexBufferOffset: startByteOffset,
                        indexCount: submesh.indexRange.count,
                        baseOffset: baseOffsetCounter,
                        occurrence: occurrence,
                        batchIndex: bIndex
                    ))
                    baseOffsetCounter += 1
                }
            }
        }

        let totalInstanceSlots = Int(baseOffsetCounter)
        guard let plan = GPUCullPlan(instanceCount: totalInstanceSlots,
                                     batchCount: builtBatches.count,
                                     maximumBytes: 16 * 1_048_576) else {
            throw HomeCheckError.failed("GPUCullPlan exceeded budget for \(totalInstanceSlots) slots")
        }

        guard let vb = allVerts.withUnsafeBytes({
            device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared)
        }),
              let ib = allIndices.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared)
              }),
              let mb = materials.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared)
              }) else {
            throw HomeCheckError.failed("Geometry/material buffer allocation failed")
        }

        let baseOffsets = builtBatches.map(\.baseOffset)
        let capacities = Array(repeating: UInt32(1), count: builtBatches.count)
        let initIndirect = builtBatches.map {
            MTLDrawIndexedPrimitivesIndirectArguments(
                indexCount: UInt32($0.indexCount), instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)
        }

        guard let boBuf = baseOffsets.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared) }),
              let capBuf = capacities.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared) }),
              let indBuf = initIndirect.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared) }),
              let instBuf = device.makeBuffer(length: max(totalInstanceSlots * MemoryLayout<ProductionForwardV2Pass.Instance>.stride, 16), options: .storageModeShared),
              let bndBuf = device.makeBuffer(length: max(plan.instanceBoundsBytes, 16), options: .storageModeShared),
              let visBuf = device.makeBuffer(length: max(plan.visibleIndexBufferBytes, 16), options: .storageModeShared),
              let cntBuf = device.makeBuffer(length: max(builtBatches.count * MemoryLayout<UInt32>.stride, 16), options: .storageModeShared),
              let lightBuf = device.makeBuffer(length: max(ClusteredLightGrid.maximumLightsPerView * MemoryLayout<ProductionFramePipeline.LocalLight>.stride, 16), options: .storageModeShared),
              let rangeBuf = device.makeBuffer(length: max(cfg.clusterCount * MemoryLayout<ClusteredLightGrid.ClusterRange>.stride, 16), options: .storageModeShared),
              let lIdxBuf = device.makeBuffer(length: max(cfg.clusterCount * cfg.maxLightsPerCluster * MemoryLayout<UInt16>.stride, 16), options: .storageModeShared) else {
            throw HomeCheckError.failed("Dynamic GPU buffer allocation failed")
        }

        self.vertexBuffer = vb
        self.indexBuffer = ib
        self.materialsBase = materials
        self.materialsBuffer = mb
        self.batches = builtBatches
        self.opaqueDraws = builtBatches.filter { !$0.isTranslucent }.map {
            .init(indexBufferOffset: $0.indexBufferOffset, batchBaseOffset: $0.baseOffset,
                  batchIndex: $0.batchIndex, indexType: .uint32)
        }
        self.translucentDraws = builtBatches.filter(\.isTranslucent).map {
            .init(indexBufferOffset: $0.indexBufferOffset, batchBaseOffset: $0.baseOffset,
                  batchIndex: $0.batchIndex, indexType: .uint32)
        }
        self.batchesByMesh = Dictionary(grouping: builtBatches, by: \.meshID)
        self.maxInstances = totalInstanceSlots
        self.cullPlan = plan
        self.instancesBuffer = instBuf
        self.boundsBuffer = bndBuf
        self.batchBaseOffsetsBuffer = boBuf
        self.batchCapacitiesBuffer = capBuf
        self.visibleIndicesBuffer = visBuf
        self.batchCountsBuffer = cntBuf
        self.indirectArgsBuffer = indBuf
        self.localLightsBuffer = lightBuf
        self.clusterRangesBuffer = rangeBuf
        self.clusterLightIndicesBuffer = lIdxBuf

        self.vertexCount = allVerts.count
        self.triangleCount = allIndices.count / 3
        self.batchCount = builtBatches.count
        self.materialCount = materials.count
        self.albedoSliceCount = albedoSlices.count
        self.normalSliceCount = normalSlices.count
        self.ormSliceCount = ormSlices.count

        // 2. Upload mipmapped texture2d_array atlases in one GPU blit command buffer.
        self.albedoArray = try Self.makeMipmappedArray(device: device, queue: queue, format: .rgba8Unorm_srgb,
                                                       dim: albedoDim, slices: albedoSlices, label: "Courtyard Albedo Array")
        self.normalArray = try Self.makeMipmappedArray(device: device, queue: queue, format: .rgba8Unorm,
                                                       dim: mapDim, slices: normalSlices, label: "Courtyard Normal Array")
        self.ormArray = try Self.makeMipmappedArray(device: device, queue: queue, format: .rgba8Unorm,
                                                    dim: mapDim, slices: ormSlices, label: "Courtyard ORM Array")
        self.emissiveArray = nil
        self.logicalTextureBytes = (albedoSlices.count * albedoDim * albedoDim * 4
                                    + normalSlices.count * mapDim * mapDim * 4
                                    + ormSlices.count * mapDim * mapDim * 4) * 4 / 3

        // 3. Precompute weather-matched prefiltered specular cubemaps (Clear / Rain / Night).
        var cubes: [Int: any MTLTexture] = [:]
        for w in 0...2 {
            let env = Self.weatherEnvironment(weather: w)
            if let cube = IBLSpecEnvironment.makeSkySpecularCube(
                device: device,
                zenith: env.zenith, horizon: env.horizon, ground: env.ground,
                sunDirection: env.sunDir, sunColor: env.sunColor, sunIntensity: env.sunIntensity,
                size: 64, mipLevels: 6) {
                cubes[w] = cube
            }
        }
        self.specCubes = cubes
    }

    func resetHistory() {
        frameCounter = 0
        hasValidHistory = false
        previousVP = nil
        lastCameraPos = nil
        previousModels.removeAll(keepingCapacity: true)
        weatherState = .clear
        lastWeatherMode = -1
    }

    func snapWeather(mode: Int) {
        let target = Self.targetWeather(mode: mode)
        weatherState = WeatherConsequenceState(
            rainIntensity: target.rain, fogDensity: target.fog,
            windSpeedMPS: target.wind, puddleWetness: mode == 1 ? 1.0 : (mode == 2 ? 0.08 : 0.0))!
    }

    func stepWeather(mode: Int, dt: Float) {
        let target = Self.targetWeather(mode: mode)
        weatherState = weatherState.stepped(
            deltaSeconds: dt, targetRain: target.rain, targetFog: target.fog, targetWindMPS: target.wind)
    }

    /// Renders one complete Courtyard House frame through the Forward+ V2 pipeline.
    func renderFrame(home: HomeScene,
                     output: any MTLTexture,
                     aspect: Float,
                     frameID: UInt64,
                     snapWeatherToMode: Bool = false,
                     dt: Float = 1.0 / 60.0,
                     enableCSMOverride: Bool? = nil,
                     enableProbeGIOverride: Bool? = nil,
                     enableSSOverride: Bool? = nil) throws -> FrameTelemetry {
        let cpuStart = ContinuousClock.now
        let mode = home.walk.state.weather
        if snapWeatherToMode {
            snapWeather(mode: mode)
        } else {
            stepWeather(mode: mode, dt: dt)
        }

        guard let snapshot = home.snapshot(aspect, frameID),
              let view = snapshot.views.first else {
            throw HomeCheckError.failed("Missing Courtyard House snapshot")
        }

        let env = Self.weatherEnvironment(weather: mode)
        let cameraPos = SIMD3<Float>(view.currentCameraPose.position.meters)
        let qRaw = view.currentCameraPose.orientation.xyzw
        let camQuat = simd_quatf(vector: qRaw)
        let camForward = camQuat.act(SIMD3<Float>(0, 0, -1))
        let camUp = camQuat.act(SIMD3<Float>(0, 1, 0))
        let viewMatrix = Self.makeLookAt(eye: cameraPos, center: cameraPos + camForward, up: camUp)

        let fovY = home.walk.seatLook == nil ? Float(1.03) : Float(1.19)
        var jitterPx = SIMD2<Float>.zero
        var projMatrix = Self.makePerspective(fovY: fovY, aspect: aspect, near: 0.07, far: 120.0)
        if mfxPass != nil {
            jitterPx = Self.haltonOffsets[Int(frameCounter % UInt64(Self.haltonOffsets.count))]
            projMatrix.columns.2.x += (jitterPx.x * 2.0) / Float(settings.renderWidth)
            projMatrix.columns.2.y -= (jitterPx.y * 2.0) / Float(settings.renderHeight)
        }
        let vpMatrix = projMatrix * viewMatrix

        // Detect camera cut / weather switch so Hi-Z and MetalFX reset cleanly without ghosting.
        let cameraCut: Bool = {
            guard hasValidHistory, let prevPos = lastCameraPos else { return true }
            return simd_distance(cameraPos, prevPos) > 1.8 || mode != lastWeatherMode
        }()
        let prevVP = cameraCut ? vpMatrix : (previousVP ?? vpMatrix)

        // Update dynamic material uniforms (sky vault tint for weather + lamp emissive toggle).
        updateDynamicMaterials(mode: mode, lampsOn: home.walk.state.lamps)

        // Populate instances + bounds buffers directly from HomeScene's authoritative snapshot.
        let instPtr = instancesBuffer.contents().bindMemory(to: ProductionForwardV2Pass.Instance.self, capacity: maxInstances)
        let bndPtr = boundsBuffer.contents().bindMemory(to: GPUCullPlan.InstanceBound.self, capacity: maxInstances)
        // Default every slot inactive (lodMask = 0) so GPUCullPass ignores unused slots.
        for i in 0..<maxInstances {
            bndPtr[i] = GPUCullPlan.InstanceBound(center: .zero, radius: 0, batchIndex: 0, lodMask: 0)
        }

        var nextPrevModels: [UInt64: simd_float4x4] = [:]
        nextPrevModels.reserveCapacity(snapshot.instances.count)
        var occurrences: [SceneRenderIdentifier: Int] = [:]
        var activeInstanceCount = 0

        for sInst in snapshot.instances {
            guard let meshBatches = batchesByMesh[sInst.meshIdentifier] else { continue }
            let pos = SIMD3<Float>(sInst.currentPose.position.meters)
            let rot = simd_quatf(vector: sInst.currentPose.orientation.xyzw)
            let scl = sInst.currentPose.scale
            let model = Self.composeModel(position: pos, rotation: rot, scale: scl)
            let instKey = sInst.identifier.rawValue
            let prevModel = cameraCut ? model : (previousModels[instKey] ?? model)
            nextPrevModels[instKey] = model
            let maxScale = max(abs(scl.x), max(abs(scl.y), abs(scl.z)))

            let occurrence = occurrences[sInst.meshIdentifier, default: 0]
            occurrences[sInst.meshIdentifier] = occurrence + 1
            guard meshBatches.contains(where: { $0.occurrence == occurrence }) else {
                throw HomeCheckError.failed("Unexpected repeated mesh in Courtyard House")
            }
            for meta in meshBatches where meta.occurrence == occurrence {
                let slot = Int(meta.baseOffset)
                instPtr[slot] = .init(model: model, previousModel: prevModel,
                                      tint: .one, materialIndex: meta.materialIndex)
                let worldCenter = (model * SIMD4(meta.localCenter, 1)).xyz
                let worldRadius = max(meta.localRadius * maxScale, 0.15)
                bndPtr[slot] = .init(center: worldCenter, radius: worldRadius,
                                     batchIndex: UInt32(meta.batchIndex), lodMask: 1)
                activeInstanceCount += 1
            }
        }

        // Build ClusteredLightGrid from ALL HomeScene interior/exterior/sconce/path/deck lights.
        let localLights = snapshot.lightsByView[view.identifier] ?? []
        var lightBounds: [ClusteredLightGrid.LightBounds] = []
        var gpuLights: [ProductionFramePipeline.LocalLight] = []
        lightBounds.reserveCapacity(localLights.count)
        gpuLights.reserveCapacity(localLights.count)
        let viewRot = simd_float3x3(columns: (viewMatrix.columns.0.xyz, viewMatrix.columns.1.xyz, viewMatrix.columns.2.xyz))
        for l in localLights {
            let vp = (viewMatrix * SIMD4(l.localPosition, 1)).xyz
            guard let lb = ClusteredLightGrid.LightBounds(viewPosition: vp, radiusMeters: l.light.rangeMeters) else { continue }
            lightBounds.append(lb)
            let spotDir = l.light.spotCone.map { viewRot * $0.direction }
            gpuLights.append(.init(
                viewPosition: vp,
                rangeMeters: l.light.rangeMeters,
                linearColor: l.light.linearColor,
                intensity: l.light.intensity * (mode == 2 ? 1.45 : 0.95),
                spotDirection: spotDir,
                innerCosine: l.light.spotCone?.innerCosine ?? 0.9,
                outerCosine: l.light.spotCone?.outerCosine ?? 0.7))
        }
        let projScale = SIMD2<Float>(abs(projMatrix[0][0]), abs(projMatrix[1][1]))
        guard let clusterGrid = ClusteredLightGrid.build(
            configuration: clusterConfig, lights: lightBounds, projectionScale: projScale) else {
            throw HomeCheckError.failed("Clustered light build failed")
        }
        let cParams = ProductionFramePipeline.ClusterGridParams(
            configuration: clusterConfig, width: settings.renderWidth, height: settings.renderHeight)
        _ = clusterGrid.ranges.withUnsafeBytes { raw in
            memcpy(clusterRangesBuffer.contents(), raw.baseAddress!, raw.count)
        }
        if !clusterGrid.lightIndices.isEmpty {
            _ = clusterGrid.lightIndices.withUnsafeBytes { raw in
                memcpy(clusterLightIndicesBuffer.contents(), raw.baseAddress!, raw.count)
            }
        }
        if !gpuLights.isEmpty {
            _ = gpuLights.withUnsafeBytes { raw in
                memcpy(localLightsBuffer.contents(), raw.baseAddress!, raw.count)
            }
        }

        // Localized L2 SH Irradiance Probe Grid (cached by weather + lamps state).
        let (probeUniform, probeBuf) = try probeGridFor(weather: mode, lampsOn: home.walk.state.lamps)

        // 4-cascade texel-snapped CSM covering 0.07..72m around Courtyard House.
        let useCSM = enableCSMOverride ?? settings.enableCSM
        let useGI = enableProbeGIOverride ?? settings.enableProbeGI
        let useSS = enableSSOverride ?? settings.enableScreenSpaceEffects

        let csmPlan = CascadedShadowPlan(
            cascadeCount: 4, resolution: settings.shadowResolution,
            nearMeters: 0.1, farMeters: 68.0, lambda: 0.65,
            fovYRadians: fovY, aspectRatio: aspect,
            cameraView: viewMatrix, sunDirectionTowardLight: env.sunDir, casterPaddingMeters: 28.0)
        let cascadesUniform = ProductionForwardV2Pass.CascadesUniform(plan: useCSM ? csmPlan : nil, blendFraction: 0.18)

        let camera = ProductionForwardV2Pass.Camera(
            view: viewMatrix,
            viewProjection: vpMatrix,
            previousViewProjection: prevVP,
            eyeWorld: cameraPos,
            viewportWidth: settings.renderWidth,
            viewportHeight: settings.renderHeight,
            csmEnabled: useCSM && csmPlan != nil,
            probeGIEnabled: useGI,
            usesSpecularCube: specCubes[mode] != nil,
            sunDirection: env.sunDir,
            shadowBias: mode == 2 ? 0.0024 : 0.0018,
            sunColor: env.sunColor,
            sunIntensity: env.sunIntensity,
            skyZenith: env.zenith,
            skyHorizon: env.horizon,
            iblIntensity: env.iblIntensity,
            puddleWetness: weatherState.puddleWetness
        )

        guard let cmd = queue.makeCommandBuffer() else {
            throw HomeCheckError.failed("Command buffer allocation failed")
        }

        // 1. Render 4-cascade shadows from actual Courtyard House geometry (walls, roof, car, palms, people).
        if useCSM, let csmPlan {
            guard v2Pass.encodeCascades(
                command: cmd, plan: csmPlan, shadowArray: shadowArray,
                cullPlan: cullPlan, vertexBuffer: vertexBuffer, indexBuffer: indexBuffer,
                instancesBuffer: instancesBuffer, boundsBuffer: boundsBuffer,
                batchBaseOffsetsBuffer: batchBaseOffsetsBuffer, batchCapacitiesBuffer: batchCapacitiesBuffer,
                visibleIndicesBuffer: visibleIndicesBuffer, batchCountsBuffer: batchCountsBuffer,
                indirectArgsBuffer: indirectArgsBuffer, batches: opaqueDraws) else {
                throw HomeCheckError.failed("CSM cascade encode failed")
            }
        }

        // 2. Render Forward+ V2 MRT (HDR rgba16Float + velocity rg16Float + translucent glazing/water + Hi-Z update).
        let clear = MTLClearColor(red: Double(env.horizon.x), green: Double(env.horizon.y),
                                  blue: Double(env.horizon.z), alpha: 1.0)
        guard v2Pass.encodeFrame(
            command: cmd,
            camera: camera,
            frustum: .init(viewProjection: vpMatrix),
            useHiZOcclusion: settings.useHiZOcclusion && !cameraCut,
            cullPlan: cullPlan,
            vertexBuffer: vertexBuffer,
            indexBuffer: indexBuffer,
            instancesBuffer: instancesBuffer,
            materialsBuffer: materialsBuffer,
            boundsBuffer: boundsBuffer,
            batchBaseOffsetsBuffer: batchBaseOffsetsBuffer,
            batchCapacitiesBuffer: batchCapacitiesBuffer,
            visibleIndicesBuffer: visibleIndicesBuffer,
            batchCountsBuffer: batchCountsBuffer,
            indirectArgsBuffer: indirectArgsBuffer,
            batches: opaqueDraws,
            translucentBatches: translucentDraws,
            cascades: cascadesUniform,
            cascadeShadowArray: useCSM ? shadowArray : nil,
            probeGrid: useGI ? probeUniform : .disabled,
            probeSHBuffer: probeBuf,
            clusterParams: cParams,
            clusterRangesBuffer: clusterRangesBuffer,
            clusterLightIndicesBuffer: clusterLightIndicesBuffer,
            localLightsBuffer: localLightsBuffer,
            specularCube: specCubes[mode],
            albedoArray: albedoArray,
            normalArray: normalArray,
            ormArray: ormArray,
            emissiveArray: emissiveArray,
            clearColor: clear,
            output: output,
            rebuildHiZAfterRender: settings.useHiZOcclusion,
            resolveToneMap: false
        ) else {
            throw HomeCheckError.failed("Forward+ V2 MRT encode failed")
        }

        // 3. GTAO contact AO + SSR + exponential volumetric fog + Mie sun scattering.
        let hdrForResolve: any MTLTexture
        if useSS {
            let sunView = viewRot * simd_normalize(env.sunDir)
            let ssParams = ScreenSpaceEffectsPass.Parameters(
                projection: projMatrix,
                width: settings.renderWidth,
                height: settings.renderHeight,
                viewSpaceSunDirection: sunView,
                fogExtinctionPerMeter: mode == 1 ? 0.0075 : (mode == 2 ? 0.0028 : 0.0005),
                fogColor: env.fogColor,
                aoRadiusMeters: 0.95,
                aoStrength: 1.35,
                ssrStrength: mode == 1 ? 0.85 : 0.62,
                ssrMaxDistanceMeters: 20.0)
            guard ssEffectsPass.encode(
                sceneHDR: v2Pass.sceneHDRTexture, depthTexture: v2Pass.depthTexture,
                parameters: ssParams, ssrMaskTexture: v2Pass.ssrMaskTexture, command: cmd) else {
                throw HomeCheckError.failed("ScreenSpaceEffects encode failed")
            }
            hdrForResolve = ssEffectsPass.outputHDRTexture
        } else {
            hdrForResolve = v2Pass.sceneHDRTexture
        }

        // 4. Single Bloom + AgX resolve (direct OR via MetalFX 2x reconstruction).
        let bloomSettings: HDRBloomPass.Settings = (mode == 2
            ? HDRBloomPass.Settings(threshold: 0.90, knee: 0.40, intensity: 0.22, compositeStrength: 0.22)
            : HDRBloomPass.Settings(threshold: 2.20, knee: 0.35, intensity: 0.08, compositeStrength: 0.08)) ?? .cinematic
        let exposure = ToneMapPass.Exposure(stops: env.exposureStops)

        if let mfx = mfxPass {
            guard mfx.encode(
                colorHDR: hdrForResolve,
                depthTexture: v2Pass.depthTexture,
                velocityTexture: v2Pass.velocityTexture,
                output: output,
                jitter: jitterPx,
                resetHistory: cameraCut,
                bloomSettings: bloomSettings,
                exposureOverride: exposure,
                command: cmd) else {
                throw HomeCheckError.failed("MetalFX 2x resolve failed")
            }
        } else {
            guard v2Pass.toneMapPass.encodeWithBloom(
                sourceHDR: hdrForResolve,
                bloomPass: v2Pass.bloomPass,
                scratchHalfA: v2Pass.bloomHalfA,
                scratchHalfB: v2Pass.bloomHalfB,
                compositedHDR: v2Pass.compositedHDRTexture,
                output: output,
                bloomSettings: bloomSettings,
                command: cmd,
                exposureOverride: exposure) else {
                throw HomeCheckError.failed("Bloom + AgX resolve failed")
            }
        }

        let cpuMS = Self.elapsedMS(from: cpuStart)
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else {
            throw HomeCheckError.failed("GPU command failed: \(String(describing: cmd.error))")
        }
        let gpuMS = (cmd.gpuEndTime > cmd.gpuStartTime) ? (cmd.gpuEndTime - cmd.gpuStartTime) * 1000.0 : 0.0

        previousModels = nextPrevModels
        previousVP = vpMatrix
        lastCameraPos = cameraPos
        lastWeatherMode = mode
        hasValidHistory = true
        frameCounter &+= 1

        return FrameTelemetry(
            gpuMilliseconds: gpuMS,
            cpuEncodeMilliseconds: cpuMS,
            instanceCount: activeInstanceCount,
            batchCount: batches.count,
            triangleCount: triangleCount,
            localLightCount: gpuLights.count,
            weatherWetness: weatherState.puddleWetness,
            fogExtinction: mode == 1 ? max(weatherState.fogExtinctionPerMeter, 0.014) : (mode == 2 ? 0.004 : 0.0012),
            usedMetalFX: mfxPass != nil
        )
    }

    private func updateDynamicMaterials(mode: Int, lampsOn: Bool) {
        let ptr = materialsBuffer.contents().bindMemory(to: ProductionForwardV2Pass.Material.self, capacity: materialsBase.count)
        let vaultTint: SIMD3<Float> = mode == 2 ? SIMD3(0.018, 0.030, 0.075) : (mode == 1 ? SIMD3(0.20, 0.24, 0.30) : SIMD3(0.95, 1.04, 1.24))
        let lampEmit: SIMD3<Float> = lampsOn ? (mode == 2 ? SIMD3(9.5, 5.4, 2.2) : SIMD3(3.8, 2.3, 1.0)) : .zero
        for b in batches {
            let i = Int(b.materialIndex)
            var m = materialsBase[i]
            if b.isVault {
                m.baseColor = SIMD4(vaultTint, 1)
            } else if b.isLampEmissive {
                m.emissive = SIMD4(lampEmit, m.emissive.w)
            }
            ptr[i] = m
        }
    }

    private func probeGridFor(weather mode: Int, lampsOn: Bool) throws -> (ProductionForwardV2Pass.ProbeGridUniform, any MTLBuffer) {
        let key = "\(mode)-\(lampsOn ? 1 : 0)"
        if let cached = probeBuffers[key] { return cached }
        let env = Self.weatherEnvironment(weather: mode)
        let origin = SIMD3<Float>(-11.0, 0.4, -15.0)
        let spacing = SIMD3<Float>(2.0, 2.3, 2.3)
        let cx = 12, cy = 4, cz = 14
        guard var grid = IrradianceProbeGrid(origin: origin, spacing: spacing, countX: cx, countY: cy, countZ: cz) else {
            throw HomeCheckError.failed("Probe grid init failed")
        }
        let lamps = lampsOn ? HomeScene.interiorLights(night: mode == 2, detailed: true) : []

        for z in 0..<cz {
            for y in 0..<cy {
                for x in 0..<cx {
                    let p = origin + SIMD3(Float(x), Float(y), Float(z)) * spacing
                    let indoor = abs(p.x) < 7.8 && abs(p.z) < 5.0 && p.y < 6.7
                    // Divide by pi to match Lambertian diffuse irradiance inside ProductionForwardV2.
                    let invPi: Float = 1.0 / Float.pi
                    var baseRGB = (indoor
                        ? (env.zenith * 0.42 + env.ground * 0.48)
                        : (env.zenith * 0.95 + env.horizon * 0.55)) * invPi
                    // Subtle sunlit outdoor bounce vs deep sheltered interior contrast.
                    if !indoor {
                        baseRGB += env.sunColor * (env.sunIntensity * 0.045 * invPi)
                    }
                    // Accumulate warm local lamp bounce inside rooms & porches.
                    for l in lamps {
                        let lp = SIMD3<Float>(l.position.meters)
                        let d = simd_distance(p, lp)
                        if d < l.rangeMeters * 1.4 {
                            let w = max(0, 1 - d / (l.rangeMeters * 1.4))
                            baseRGB += l.linearColor * (l.intensity * w * w * (indoor ? 0.18 : 0.09) * invPi)
                        }
                    }
                    let dc = SIMD4<Float>(baseRGB * 3.5449077, 0)
                    // Vertical L1 gradient (sky zenith above, warm floor/lawn below).
                    let gradY = (env.zenith - env.ground) * (indoor ? 0.25 : 0.72) * invPi
                    let sh1 = SIMD4<Float>(gradY * 2.046653, 0)
                    _ = grid.setProbe(x: x, y: y, z: z, .init(sh: (dc, sh1, .zero, .zero, .zero, .zero, .zero, .zero, .zero)))
                }
            }
        }
        guard let buf = ProductionForwardV2Pass.makeProbeBuffer(device: device, grid: grid) else {
            throw HomeCheckError.failed("Probe buffer allocation failed")
        }
        let pair = (ProductionForwardV2Pass.ProbeGridUniform(grid: grid, normalBiasMeters: 0.18), buf)
        probeBuffers[key] = pair
        return pair
    }

    private struct WeatherEnv {
        let zenith: SIMD3<Float>
        let horizon: SIMD3<Float>
        let ground: SIMD3<Float>
        let sunDir: SIMD3<Float>
        let sunColor: SIMD3<Float>
        let sunIntensity: Float
        let iblIntensity: Float
        let fogColor: SIMD3<Float>
        let exposureStops: Float
    }

    private static func weatherEnvironment(weather mode: Int) -> WeatherEnv {
        switch mode {
        case 1: // Moody Overcast Rainstorm
            return WeatherEnv(
                zenith: SIMD3(0.08, 0.11, 0.17),
                horizon: SIMD3(0.09, 0.12, 0.18),
                ground: SIMD3(0.025, 0.03, 0.025),
                sunDir: simd_normalize(SIMD3(-0.45, 0.72, 0.52)),
                sunColor: SIMD3(0.75, 0.84, 1.0),
                sunIntensity: 0.95,
                iblIntensity: 0.95,
                fogColor: SIMD3(0.075, 0.095, 0.14),
                exposureStops: 0.15)
        case 2: // Deep Blue-Hour Night with Warm Lamps
            return WeatherEnv(
                zenith: SIMD3(0.015, 0.028, 0.075),
                horizon: SIMD3(0.012, 0.020, 0.055),
                ground: SIMD3(0.008, 0.008, 0.012),
                sunDir: simd_normalize(SIMD3(-0.55, 0.62, 0.56)),
                sunColor: SIMD3(0.48, 0.66, 1.0),
                sunIntensity: 0.28,
                iblIntensity: 0.85,
                fogColor: SIMD3(0.015, 0.022, 0.052),
                exposureStops: 0.85)
        default: // Crisp Golden-Hour Afternoon Daylight
            return WeatherEnv(
                zenith: SIMD3(0.18, 0.36, 0.78),
                horizon: SIMD3(0.46, 0.62, 0.86),
                ground: SIMD3(0.14, 0.11, 0.07),
                sunDir: simd_normalize(SIMD3(-0.63, 0.52, 0.56)),
                sunColor: SIMD3(1.0, 0.87, 0.68),
                sunIntensity: 5.4,
                iblIntensity: 0.92,
                fogColor: SIMD3(0.38, 0.54, 0.76),
                exposureStops: -0.45)
        }
    }

    private static func targetWeather(mode: Int) -> (rain: Float, fog: Float, wind: Float) {
        switch mode {
        case 1: return (0.95, 0.35, 8.0)
        case 2: return (0.0, 0.09, 1.2)
        default: return (0.0, 0.02, 2.0)
        }
    }

    private static func makeMipmappedArray(device: any MTLDevice, queue: any MTLCommandQueue,
                                           format: MTLPixelFormat, dim: Int, slices: [[UInt8]],
                                           label: String) throws -> (any MTLTexture)? {
        guard !slices.isEmpty else { return nil }
        let mips = Int(log2(Double(dim))) + 1
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = format
        d.width = dim; d.height = dim; d.arrayLength = slices.count
        d.mipmapLevelCount = mips
        d.storageMode = .private
        d.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: d) else {
            throw HomeCheckError.failed("Texture array allocation failed: \(label)")
        }
        tex.label = label

        let bytesPerRow = dim * 4
        let bytesPerImage = bytesPerRow * dim
        guard let cmd = queue.makeCommandBuffer(),
              let blit = cmd.makeBlitCommandEncoder() else {
            throw HomeCheckError.failed("Blit encoder unavailable")
        }
        var stageBuffers: [any MTLBuffer] = []
        stageBuffers.reserveCapacity(slices.count)
        for (i, data) in slices.enumerated() {
            guard let sb = data.withUnsafeBytes({
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }) else { throw HomeCheckError.failed("Stage buffer allocation failed") }
            stageBuffers.append(sb)
            blit.copy(from: sb, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerImage,
                      sourceSize: MTLSize(width: dim, height: dim, depth: 1),
                      to: tex, destinationSlice: i, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        blit.generateMipmaps(for: tex)
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else {
            throw HomeCheckError.failed("Mipmap upload failed: \(label)")
        }
        return tex
    }

    private static func resampleRGBA(src: [UInt8], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [UInt8] {
        if srcW == dstW && srcH == dstH { return src }
        var dst = [UInt8](repeating: 255, count: dstW * dstH * 4)
        for y in 0..<dstH {
            let fy = (Float(y) + 0.5) * Float(srcH) / Float(dstH) - 0.5
            let y0 = max(0, min(srcH - 1, Int(floor(fy))))
            let y1 = min(srcH - 1, y0 + 1)
            let wy = max(0, min(1, fy - Float(y0)))
            for x in 0..<dstW {
                let fx = (Float(x) + 0.5) * Float(srcW) / Float(dstW) - 0.5
                let x0 = max(0, min(srcW - 1, Int(floor(fx))))
                let x1 = min(srcW - 1, x0 + 1)
                let wx = max(0, min(1, fx - Float(x0)))
                let i00 = (y0 * srcW + x0) * 4
                let i10 = (y0 * srcW + x1) * 4
                let i01 = (y1 * srcW + x0) * 4
                let i11 = (y1 * srcW + x1) * 4
                let o = (y * dstW + x) * 4
                for c in 0..<4 {
                    let top = Float(src[i00 + c]) * (1 - wx) + Float(src[i10 + c]) * wx
                    let bot = Float(src[i01 + c]) * (1 - wx) + Float(src[i11 + c]) * wx
                    dst[o + c] = UInt8(clamping: Int((top * (1 - wy) + bot * wy).rounded()))
                }
            }
        }
        return dst
    }

    private static func composeModel(position: SIMD3<Float>, rotation: simd_quatf, scale: SIMD3<Float>) -> simd_float4x4 {
        let r = simd_float3x3(rotation)
        return simd_float4x4(columns: (
            SIMD4(r.columns.0 * scale.x, 0),
            SIMD4(r.columns.1 * scale.y, 0),
            SIMD4(r.columns.2 * scale.z, 0),
            SIMD4(position, 1)
        ))
    }

    private static func makeLookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(center - eye)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        return simd_float4x4(columns: (
            SIMD4(s.x, u.x, -f.x, 0),
            SIMD4(s.y, u.y, -f.y, 0),
            SIMD4(s.z, u.z, -f.z, 0),
            SIMD4(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)
        ))
    }

    private static func makePerspective(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let f = 1 / tan(fovY * 0.5)
        let q = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0),
            SIMD4(0, f, 0, 0),
            SIMD4(0, 0, q, -1),
            SIMD4(0, 0, q * near, 0)
        ))
    }

    private static func elapsedMS(from start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
