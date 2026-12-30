import AegisCore
import Foundation
import Metal
import simd

public enum RenderError: Error, LocalizedError {
    case unavailable, resources, badCommand(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable: "Metal is unavailable on this Mac."
        case .resources: "Could not allocate Metal resources or load the bundled shader."
        case let .badCommand(reason): "Metal command failed: \(reason)"
        }
    }
}

private typealias Vertex = SkinDeformationPass.Vertex

// The opaque legacy path ignores color alpha. It carries a bounded surface tag
// for the opt-in instanced material pipeline without growing each instance.
private enum InstancedSurface: Int { case legacy = 1, road = 2, structures = 3, vehicleBody = 4 }

private struct Instance {
    var originHeading: SIMD4<Float>
    var scaleMaterial: SIMD4<Float>
    var color: SIMD4<Float>

    init(_ pos: SIMD3<Float>, _ scale: SIMD3<Float>, _ rgb: SIMD3<Float>,
         material: Float = 0, heading: Float = 0, surface: InstancedSurface = .legacy) {
        originHeading = SIMD4(pos, heading)
        scaleMaterial = SIMD4(scale, material)
        color = SIMD4(rgb, Float(surface.rawValue))
    }

    var visibilityBounds: StreetVisibilityBounds {
        let half = simd_abs(SIMD3(scaleMaterial.x, scaleMaterial.y, scaleMaterial.z)) * 0.5
        let cs = abs(cos(originHeading.w)), sn = abs(sin(originHeading.w))
        return StreetVisibilityBounds(center: SIMD3(originHeading.x, originHeading.y, originHeading.z),
                                      halfExtent: [cs * half.x + sn * half.z, half.y,
                                                   sn * half.x + cs * half.z])
    }
}

private struct Camera {
    let viewProjection: simd_float4x4
    let eye: SIMD4<Float>
    let lightPositionRange: SIMD4<Float>
    let lightColorIntensity: SIMD4<Float>
    let lightRegion: SIMD4<Float>
    let directionalLightDirection: SIMD4<Float>
    let directionalLightColorIntensity: SIMD4<Float>
    var textureFootprintScale: SIMD4<Float> = [1, 1, 0, 0]
}

private struct TextureFootprintProbeVertex {
    var position: SIMD4<Float>
    var uv: SIMD2<Float>
    var padding = SIMD2<Float>.zero
}

private struct ShadowUniform {
    var viewProjection: simd_float4x4
    var parameters: SIMD4<Float>
    var farViewProjection = matrix_identity_float4x4
    var farParameters = SIMD4<Float>.zero
    var depthPlane = SIMD4<Float>.zero
    var depthSelection = SIMD4<Float>.zero
}

private struct EnvironmentUniform {
    var upper: SIMD4<Float>
    var lower: SIMD4<Float>
}

/// Counts only the static street instances in the camera pass, after a successful encode.
public struct StreetVisibilityStatistics: Equatable, Sendable {
    public let total: Int
    public let submitted: Int
    public let drawCalls: Int
    public let frustumUsable: Bool
    public var culled: Int { total - submitted }
}

package struct StreetShadowCasterStatistics: Equatable {
    package let total: Int
    package let submitted: Int
    package let drawCalls: Int
    package let usedSelection: Bool
}

/// Owns immutable GPU resources. Use one instance from a single render thread.
public final class StreetRenderer {
    public let device: any MTLDevice
    public let queue: any MTLCommandQueue
    public static let depthFormat: MTLPixelFormat = RenderTargetCompatibility.depthFormat
    public static let sky = MTLClearColor(red: 0.53, green: 0.65, blue: 0.68, alpha: 1)
    private let renderGraphPlans: [Bool: RenderGraphPlan]
    private let colorPixelFormat: MTLPixelFormat
    private let shaderLibrary: any MTLLibrary
    private let pipeline: any MTLRenderPipelineState
    private var textureFootprintProbePipeline: (any MTLRenderPipelineState)?
    private let depthState: any MTLDepthStencilState
    private let fibers: (material: SceneMesh.MaterialHandle, depth: any MTLDepthStencilState)?
    private let mesh: any MTLBuffer
    private let street: any MTLBuffer
    private let instanceCount: Int
    private let filterStreetGrain: Bool
    private let staticBounds: [StreetVisibilityBounds]?
    private let shadowStaticBounds: [StreetVisibilityBounds]?
    private static let shadowRunLimit = 8
    private var shadowCasterRuns = [Range<Int>]()
    private let motionDiagnosticsEnabled: Bool
    private var cameraEpoch: UInt64 = 0
    private weak var activeMotionDiagnostic: StreetMotionDiagnostic?
    private struct DecorationMaterial {
        let tint: SIMD3<Float>
        let texture: (any MTLTexture)?
        let metallicRoughnessMap: (any MTLTexture)?
        let normalMap: (any MTLTexture)?
        let materialPipeline: (any MTLRenderPipelineState)?
        let skinPipeline: (any MTLRenderPipelineState)?
        let finish: StreetMeshSkin.Finish?
        let diffusion: SkinDiffuseProfile?
        let metallicRoughness: SIMD2<Float>?
        let mapped: Bool
        let hasNormalMap: Bool
        let normalScale: Float
        let emissiveFactor: SIMD3<Float>
        let clearcoat: SIMD2<Float>
        let normalDirections: [SIMD4<Float>]?
    }
    private struct DecorationDraw {
        let indexRange: Range<Int>
        let material: SceneMesh.MaterialHandle
    }
    private struct Decoration {
        let version = RegisteredMeshVersion()
        let vertices: any MTLBuffer
        let indices: any MTLBuffer
        let indexCount: Int
        let tangents: (any MTLBuffer)?
        let materials: [SceneMesh.MaterialHandle: DecorationMaterial]
        let draws: [DecorationDraw]
        var firstTint: SIMD3<Float> { materials[draws[0].material]!.tint }
    }
    private let decoration: Decoration?
    private let supportsMeshMotionCoverage: Bool
    private let sceneColorFormat: MTLPixelFormat
    private let staticSceneVersion = RegisteredMeshVersion()
    private var meshResources: [SceneMeshResourceTable.Handle: Decoration]
    // Installed by the mutable mesh owner. An adopted renderer may outlive its session.
    var meshResidencyLeases: [SceneMeshResourceTable.Handle: ResourceResidencyLease]?
    /// Only selective uploads may inject the nil result of an index allocation.
    package enum IndexAllocation { case device, injectFailure }
    private var uploadReplacementMesh: ((SceneMesh, IndexAllocation) throws -> Decoration)?

    package struct ColorSubmission {
        package fileprivate(set) var draws = 0
        package fileprivate(set) var meshInstances = 0
        package fileprivate(set) var pipelineBinds = 0
        package fileprivate(set) var pipelineChanges = 0
    }
    /// Commands encoded in the last successful main color pass on the owning executor.
    package private(set) var lastColorSubmission = ColorSubmission()
    private var meshResourceOrder: [SceneMeshResourceTable.Handle]
    private let streetActors: (vehicle: SceneMeshResourceTable.Handle, pedestrian: SceneMeshResourceTable.Handle)?
    public let meshTextureUploads: SceneMeshTextureUploadStatistics
    public let meshUploadTiming: SceneMeshUploadTiming?
    public let meshPipelines: SceneMeshPipelineStatistics
    // Setup statistics above stay immutable. Read this on the renderer's owning
    // executor to include pipeline requests from later, possibly refused uploads.
    private var replacementPipelineCounts: (() -> SceneMeshPipelineStatistics)?
    package var liveMeshPipelines: SceneMeshPipelineStatistics {
        replacementPipelineCounts?() ?? meshPipelines
    }
    private let skinnedMesh: (handle: SceneMeshResourceTable.Handle, pass: SkinDeformationPass)?
    private let pointLight: ScenePointLight?
    private let instancedPalette: InstancedMaterialPalette?
    private let environment: EnvironmentUniform?
    private var diffuseProbe: StreetDiffuseEnvironmentProbe?
    private struct FrontageResources {
        let selection: StreetFrontageSelection
        let pipeline: any MTLRenderPipelineState
        let baseColor: any MTLTexture
        let metallicRoughness: any MTLTexture
        let parameters: SIMD4<Float> // metallic, roughness, inverse tile size, building side
    }
    private let frontage: FrontageResources?
    private struct ShadowResources {
        let texture: any MTLTexture
        let textureAllocation: RenderGraphTextureAllocation
        let pipeline: any MTLRenderPipelineState
        let options: StreetDirectionalShadow
        let uniform: ShadowUniform
    }
    private let shadow: ShadowResources?
    private var cameraSession: StreetCameraSession
    public private(set) var cameraStatus: StreetCameraStatus = .legacy
    /// The latest encode attempt's CPU camera trace, when enabled and resolved.
    public private(set) var cameraDiagnostic: CameraContinuity.Diagnostic?
    /// Nil until an opt-in visibility encode succeeds. This renderer is single-thread owned.
    public private(set) var visibilityStatistics: StreetVisibilityStatistics?
    package private(set) var nearShadowCasters: StreetShadowCasterStatistics?
    package private(set) var farShadowCasters: StreetShadowCasterStatistics?

    /// The optional normal distribution path samples up to four authored normals
    /// on one mapped decoration. Requires a normal map and direct lighting.
    public convenience init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), color: MTLPixelFormat, layout: StreetLayout = .testStreet,
                decoration meshData: SceneMesh? = nil, pointLight: ScenePointLight? = nil,
                cameraOccluders: CameraOccluders = .empty,
                cameraContinuity: StreetCameraContinuityOptions? = nil,
                instancedMaterials: StreetInstancedMaterials? = nil,
                frontageMaterial: StreetFrontageMaterial? = nil,
                directionalShadow: StreetDirectionalShadow? = nil,
                environment: StreetEnvironment? = nil,
                diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
                staticFrustumCulling: Bool = false,
                enableMotionDiagnostics: Bool = false,
                normalDistributionFiltering: Bool = false,
                meshTable: SceneMeshResourceTable? = nil, skin: StreetMeshSkin? = nil) throws {
        try self.init(device: device, color: color, layout: layout, decoration: meshData, pointLight: pointLight,
                      cameraOccluders: cameraOccluders, cameraContinuity: cameraContinuity,
                      instancedMaterials: instancedMaterials, frontageMaterial: frontageMaterial,
                      directionalShadow: directionalShadow, environment: environment, diffuseProbe: diffuseProbe,
                      staticFrustumCulling: staticFrustumCulling, filterStreetGrain: false,
                      enableMotionDiagnostics: enableMotionDiagnostics,
                      normalDistributionFiltering: normalDistributionFiltering, meshTable: meshTable, skin: skin)
    }

    /// Set filterStreetGrain to fade undersampled procedural grain toward its mean.
    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), color: MTLPixelFormat, layout: StreetLayout = .testStreet,
                decoration meshData: SceneMesh? = nil, pointLight: ScenePointLight? = nil,
                cameraOccluders: CameraOccluders = .empty,
                cameraContinuity: StreetCameraContinuityOptions? = nil,
                instancedMaterials: StreetInstancedMaterials? = nil,
                frontageMaterial: StreetFrontageMaterial? = nil,
                directionalShadow: StreetDirectionalShadow? = nil,
                environment: StreetEnvironment? = nil,
                diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
                staticFrustumCulling: Bool = false, filterStreetGrain: Bool,
                enableMotionDiagnostics: Bool = false,
                normalDistributionFiltering: Bool = false,
                meshTable: SceneMeshResourceTable? = nil, skin: StreetMeshSkin? = nil) throws {
        streetActors = meshTable?.streetActors
        if streetActors != nil && !StreetGeometryBudget.supports(layout) {
            throw RenderError.badCommand("Street actors require a supported local street layout")
        }
        if let actors = streetActors {
            guard !enableMotionDiagnostics, meshTable?.allowsOffscreenReplacement != true else {
                throw RenderError.badCommand("Street actors require fixed resources without box motion diagnostics")
            }
            if let skin, skin.handle != actors.pedestrian || skin.handle == actors.vehicle {
                throw RenderError.badCommand("Street skin requires a dedicated pedestrian mesh")
            }
        }
        if let skin, meshTable?.entries.first(where: { $0.handle == skin.handle })?.mesh != skin.binding.mesh {
            throw RenderError.badCommand("Skin binding does not match the registered mesh")
        }
        let skinDiffusion = skin?.diffusion
        let fiberMaterial = skin?.fiberMaterial
        if let fiberMaterial {
            guard let skin, skin.usesSurfaceGradients, directionalShadow == nil, environment == nil,
                  skinDiffusion?.material != fiberMaterial,
                  skin.binding.mesh.materials.contains(where: { $0.handle == fiberMaterial && $0.variantV1 == .mapped })
            else { throw RenderError.badCommand("Fringe coverage requires a dedicated mapped skin material") }
        }
        if let skin, !skin.finishes.isEmpty {
            guard skin.usesSurfaceGradients, diffuseProbe != nil, directionalShadow == nil, environment == nil,
                  skin.finishes.count <= SceneMesh.materialLimit,
                  skin.finishes.allSatisfy({ handle, role in
                      (handle != fiberMaterial || role == .hair) &&
                      (handle != skinDiffusion?.material || role == .tissue) &&
                      skin.binding.mesh.materials.contains {
                          // SceneMesh validates same-handed tangent frames on
                          // triangles carrying their own normal map.
                          $0.handle == handle && $0.variantV1 == .mapped &&
                              (role != .hair && role != .cornea || $0.normalMap != nil)
                      }
                  }) else { throw RenderError.badCommand("Surface finishes require matching mapped skin and a diffuse probe") }
        }
        if let profile = skinDiffusion {
            guard let skin, skin.usesSurfaceGradients, directionalShadow == nil, environment == nil,
                  skin.binding.mesh.materials.contains(where: { $0.handle == profile.material && $0.variantV1 == .mapped })
            else { throw RenderError.badCommand("Diffusion requires a mapped skin surface without shadows or analytic environment") }
        }
        let normalDistribution: NormalDistributionMap?
        if normalDistributionFiltering {
            guard directionalShadow == nil, environment == nil, meshData?.materials.count == 1,
                  let normalMap = meshData?.normalMap,
                  let distribution = NormalDistributionMap(normalMap) else {
                throw RenderError.badCommand("Normal distribution filtering needs an unshadowed mapped decoration with up to four normal directions and no environment")
            }
            // A single authored orientation has no variance. Keep the original
            // pipeline and its floating-point behavior for that control.
            normalDistribution = distribution.directions.count > 1 ? distribution : nil
        } else {
            normalDistribution = nil
        }
        if diffuseProbe != nil {
            guard environment == nil, !normalDistributionFiltering,
                  instancedMaterials?.palette != nil || meshData?.hasPBRShading == true || frontageMaterial != nil
                    || meshTable?.entries.contains(where: { $0.mesh.hasPBRShading }) == true else {
                throw RenderError.badCommand("Diffuse image probes require a PBR mesh, selected frontage, or instanced palette and cannot be combined with analytic environment or normal-distribution filtering")
            }
        }
        if let frontageMaterial, !frontageMaterial.supports(layout) {
            throw RenderError.badCommand("Frontage must select an exterior in a bounded layout")
        }
        if directionalShadow != nil && !StreetDirectionalShadow.supports(layout) {
            throw RenderError.badCommand("Directional shadow layout exceeds the bounded street limits")
        }
        if staticFrustumCulling && !StreetGeometryBudget.supports(layout) {
            throw RenderError.badCommand("Visibility layout exceeds the bounded street limits")
        }
        if enableMotionDiagnostics && !StreetGeometryBudget.supports(layout) {
            throw RenderError.badCommand("Motion diagnostic layout exceeds the bounded street limits")
        }
        renderGraphPlans = try StreetRenderGraph.makePlans(shadowMapCount: directionalShadow?.mapCount ?? 0)
        colorPixelFormat = color
        self.filterStreetGrain = filterStreetGrain
        motionDiagnosticsEnabled = enableMotionDiagnostics
        supportsMeshMotionCoverage = StreetGeometryBudget.supports(layout)
        sceneColorFormat = color
        guard let session = StreetCameraSession(layout: layout, occluders: cameraOccluders, options: cameraContinuity)
        else { throw RenderError.badCommand("Invalid camera continuity configuration") }
        cameraSession = session
        guard let device, let q = device.makeCommandQueue() else { throw RenderError.unavailable }
        self.device = device
        self.pointLight = pointLight
        instancedPalette = instancedMaterials?.palette
        self.environment = environment.map {
            EnvironmentUniform(upper: SIMD4($0.upperRadiance, 0), lower: SIMD4($0.lowerRadiance, 0))
        }
        self.diffuseProbe = diffuseProbe
        queue = q
        skinnedMesh = try skin.map {
            let pass = try SkinDeformationPass(skin: $0.binding, queue: q, framesInFlight: $0.framesInFlight,
                                               budgetBytes: $0.budgetBytes, deformation: $0.deformation,
                                               sharedBudget: $0.residencyBudget)
            return ($0.handle, pass)
        }

        let source = try MetalShaderResources.Source.street.load()
        let library = try device.makeLibrary(source: source, options: nil)
        shaderLibrary = library
        let d = MTLRenderPipelineDescriptor()
        d.label = "Street / forward opaque"
        d.vertexFunction = library.makeFunction(name: "street_vertex")
        let isHDR = color == ToneMapPass.sceneFormat
        let fragmentName: String
        if instancedPalette != nil {
            if diffuseProbe != nil {
                let base = directionalShadow == nil ? "street_fragment_instanced_probe" : "street_fragment_instanced_shadow_probe"
                fragmentName = base + (isHDR ? "_hdr" : "")
            } else {
                let base = directionalShadow == nil ? "street_fragment_instanced_material" : "street_fragment_instanced_shadow"
                fragmentName = base + (environment == nil ? "" : "_environment") + (isHDR ? "_hdr" : "")
            }
        } else if directionalShadow != nil {
            fragmentName = isHDR ? "street_fragment_shadow_hdr" : "street_fragment_shadow"
        } else {
            fragmentName = isHDR ? "street_fragment_hdr" : "street_fragment"
        }
        guard let fragment = library.makeFunction(name: fragmentName) else { throw RenderError.resources }
        d.fragmentFunction = fragment
        d.colorAttachments[0].pixelFormat = color
        d.depthAttachmentPixelFormat = Self.depthFormat
        pipeline = try device.makeRenderPipelineState(descriptor: d)
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .less
        depth.isDepthWriteEnabled = true
        let geometry = Self.box()
        let built = Self.buildStreet(layout, frontageBuilding: frontageMaterial?.buildingIndex)
        let props = built.instances
        if enableMotionDiagnostics && props.count > Int(UInt16.max) / 6 {
            throw RenderError.badCommand("Motion diagnostic static identity budget exceeded")
        }
        let cullShadow = directionalShadow?.cullStaticCasters == true
        let bounds = staticFrustumCulling || cullShadow ? props.map(\.visibilityBounds) : nil
        staticBounds = staticFrustumCulling ? bounds : nil
        shadowStaticBounds = cullShadow ? bounds : nil
        guard let state = device.makeDepthStencilState(descriptor: depth),
              let meshBuffer = device.makeBuffer(bytes: geometry, length: geometry.count * MemoryLayout<Vertex>.stride),
              let streetBuffer = device.makeBuffer(bytes: props, length: props.count * MemoryLayout<Instance>.stride)
        else { throw RenderError.resources }
        depthState = state
        if let fiberMaterial {
            depth.isDepthWriteEnabled = false
            guard let readOnly = device.makeDepthStencilState(descriptor: depth) else { throw RenderError.resources }
            fibers = (fiberMaterial, readOnly)
        } else { fibers = nil }
        mesh = meshBuffer
        street = streetBuffer
        if let options = directionalShadow {
            guard let shadowPlan = renderGraphPlans[false],
                  let textureAllocation = try shadowPlan.allocateTextures(device: device),
                  let texture = textureAllocation.texture(identifier: "shadow.depth") else {
                throw RenderError.resources
            }
            let shadowPipeline = MTLRenderPipelineDescriptor()
            shadowPipeline.label = "Street / directional depth"
            shadowPipeline.vertexFunction = library.makeFunction(name: "street_shadow_vertex")
            shadowPipeline.depthAttachmentPixelFormat = Self.depthFormat
            guard shadowPipeline.vertexFunction != nil else { throw RenderError.resources }
            shadow = ShadowResources(texture: texture, textureAllocation: textureAllocation,
                                     pipeline: try device.makeRenderPipelineState(descriptor: shadowPipeline),
                                     options: options, uniform: ShadowUniform(viewProjection: options.lightViewProjection,
                                                            parameters: [options.depthBias, options.filtering == .filtered ? 1 : 0,
                                                                         1 / Float(StreetDirectionalShadow.resolution),
                                                                         1 / (4 * options.radius)]))
        } else {
            shadow = nil
        }
        if let option = frontageMaterial {
            guard let selection = StreetFrontageSelection(indices: built.frontageIndices, instanceCount: props.count) else {
                throw RenderError.badCommand("Selected frontage was not generated within the part limit")
            }
            let tile = option.tile
            let colorTexture = try Self.upload(device: device, mapped: true, width: tile.width, height: tile.height,
                                                rgba: option.cropped(option.baseColor.rgba), format: .rgba8Unorm_srgb)
            let dataTexture = try Self.upload(device: device, mapped: true, width: tile.width, height: tile.height,
                                               rgba: option.cropped(option.metallicRoughnessMap.rgba), format: .rgba8Unorm)
            let name = "street_fragment_frontage" + (directionalShadow == nil ? "" : "_shadow")
                + (diffuseProbe != nil ? "_probe" : (environment == nil ? "" : "_environment"))
                + (isHDR ? "_hdr" : "")
            guard let fragment = library.makeFunction(name: name) else { throw RenderError.resources }
            d.label = "Street / selected mapped frontage"
            d.fragmentFunction = fragment
            let state = try device.makeRenderPipelineState(descriptor: d)
            let building = layout.buildings[option.buildingIndex]
            let side: Float = (building.lower.x + building.upper.x) * 0.5 < 0 ? -1 : 1
            frontage = FrontageResources(selection: selection, pipeline: state, baseColor: colorTexture,
                                          metallicRoughness: dataTexture,
                                          parameters: [option.factors.metallic, option.factors.roughness,
                                                       1 / option.metersPerTile, side])
        } else {
            frontage = nil
        }
        let uploadBudget = meshTable?.uploadBudget
        let uploadTimer = meshTable?.measureUploadTiming == true ? SceneMeshUploadTimer() : nil
        var registeredTextureUploads = SceneMeshTextureUploads(shareIdentical: meshTable?.shareIdenticalTextures == true)
        var registeredPipelines = SceneMeshPipelineCache(share: meshTable?.shareMaterialPipelines == true)
        func uploadMesh(_ meshData: SceneMesh, distribution normalDistribution: NormalDistributionMap?,
                        textureUploads: inout SceneMeshTextureUploads, registered: Bool = false,
                        skinned: Bool = false, timer: SceneMeshUploadTimer? = nil,
                        indexAllocation: IndexAllocation = .device) throws -> Decoration {
            let staging: ResourceResidencyLease?
            if registered, let uploadBudget {
                let bytes = SceneMeshResourceTable.estimatedUploadBytes(for: meshData)
                guard let estimate = ResourceResidencyEstimate(logicalByteCount: 0, estimatedByteCount: bytes)
                else { throw RenderError.resources }
                staging = try uploadBudget.admit(estimate, to: .staging)
            } else {
                staging = nil
            }
            defer { if let staging { _ = uploadBudget?.release(staging) } }
            func measure<Value>(_ stage: WritableKeyPath<SceneMeshUploadTiming, Double>,
                                _ operation: () throws -> Value) rethrows -> Value {
                if let timer { return try timer.measure(stage, operation) }
                return try operation()
            }
            func upload(mapped: Bool, width: Int, height: Int, rgba: [UInt8],
                        format: MTLPixelFormat) throws -> any MTLTexture {
                func make() throws -> any MTLTexture {
                    try StreetRenderer.upload(device: device, mapped: mapped, width: width, height: height, rgba: rgba, format: format)
                }
                if registered {
                    return try measure(\.texturesMS) {
                        try textureUploads.texture(format: format, width: width, height: height,
                                                             mipmapped: mapped, rgba: rgba, upload: make)
                    }
                }
                return try make()
            }
            let (vertices, indices, tangentBuffer) = try measure(\.geometryBuffersMS) {
                () throws -> (any MTLBuffer, any MTLBuffer, (any MTLBuffer)?) in
                let authored = meshData.vertices.map {
                    Vertex(point: SIMD4($0.position, 1), normal: SIMD4($0.normal, 0),
                           texcoord: [$0.uv.x, $0.uv.y, 0, 0])
                }
                guard let vertices = device.makeBuffer(bytes: authored, length: authored.count * MemoryLayout<Vertex>.stride),
                      let indices = indexAllocation == .injectFailure ? nil : device.makeBuffer(bytes: meshData.indices,
                                                       length: meshData.indices.count * MemoryLayout<UInt16>.stride)
                else { throw RenderError.resources }
                let tangentBuffer: (any MTLBuffer)?
                if meshData.hasNormalMap {
                    let tangents = meshData.vertices.compactMap(\.tangent)
                    let bytes = tangents.count * MemoryLayout<SIMD4<Float>>.stride
                    guard tangents.count == meshData.vertices.count, bytes <= device.maxBufferLength,
                          let buffer = device.makeBuffer(bytes: tangents, length: bytes) else { throw RenderError.resources }
                    tangentBuffer = buffer
                } else {
                    tangentBuffer = nil
                }
                return (vertices, indices, tangentBuffer)
            }
            var resources: [SceneMesh.MaterialHandle: DecorationMaterial] = [:]
            for material in meshData.materials {
                let mapped = material.variantV1 == .mapped
                let texture: (any MTLTexture)?
                if let image = material.baseColor {
                    texture = try upload(mapped: mapped, width: image.width, height: image.height,
                                              rgba: image.rgba, format: .rgba8Unorm_srgb)
                } else if mapped {
                    texture = try upload(mapped: true, width: 1, height: 1,
                                              rgba: [255, 255, 255, 255], format: .rgba8Unorm_srgb)
                } else {
                    texture = nil
                }
                let materialMap: (any MTLTexture)?
                let normalMap: (any MTLTexture)?
                if mapped {
                    if let image = material.metallicRoughnessMap {
                        materialMap = try upload(mapped: true, width: image.width,
                                                      height: image.height, rgba: image.rgba, format: .rgba8Unorm)
                    } else {
                        materialMap = try upload(mapped: true, width: 1, height: 1,
                                                      rgba: [255, 255, 255, 255], format: .rgba8Unorm)
                    }
                    if let image = material.normalMap {
                        let directions = normalDistribution?.weights ?? image.rgba
                        normalMap = try upload(mapped: true, width: image.width,
                                                    height: image.height, rgba: directions, format: .rgba8Unorm)
                    } else {
                        normalMap = try upload(mapped: true, width: 1, height: 1,
                                                    rgba: [128, 128, 255, 255], format: .rgba8Unorm)
                    }
                } else {
                    materialMap = nil
                    normalMap = nil
                }
                let factors = material.resolvedMetallicRoughness.map { SIMD2($0.metallic, $0.roughness) }
                let function: String
                let pipelineLabel: String
                if factors != nil || texture != nil {
                    let unshadowed = mapped ? "street_fragment_material_mapped" :
                        (factors == nil ? "street_fragment_textured" :
                            (texture == nil ? "street_fragment_material" : "street_fragment_material_textured"))
                    let shadowed = directionalShadow == nil ? unshadowed : unshadowed + "_shadow"
                    let probeBase = mapped ? "street_fragment_material_mapped_probe" :
                        (factors == nil ? "street_fragment_textured_probe" :
                            (texture == nil ? "street_fragment_material_probe" : "street_fragment_material_textured_probe"))
                    let probeFunction = probeBase + (directionalShadow == nil ? "" : "_shadow") + (isHDR ? "_hdr" : "")
                    function = normalDistribution != nil ? "street_fragment_material_normal_distribution" :
                        (diffuseProbe != nil && factors != nil ? probeFunction :
                            (environment != nil && factors != nil ? shadowed + "_environment" : shadowed))
                    pipelineLabel = factors == nil ? "Street / textured opaque" : "Street / metallic roughness reference"
                } else {
                    // The instanced-material fragment stage expects a palette. Registered
                    // mesh instances use a different buffer, so use the compatible legacy shader.
                    let base = directionalShadow == nil ? "street_fragment" : "street_fragment_shadow"
                    function = base + (isHDR ? "_hdr" : "")
                    pipelineLabel = "Street / legacy decoration"
                }
                let vertexFunction = tangentBuffer == nil ? "street_vertex" : "street_vertex_tangent"
                func pipeline(for name: String, translucent: Bool = false) throws -> any MTLRenderPipelineState {
                    func makePipeline() throws -> any MTLRenderPipelineState {
                        guard let fragment = library.makeFunction(name: name),
                              let vertex = library.makeFunction(name: vertexFunction) else { throw RenderError.resources }
                        // Keep the reusable opaque descriptor and cached opaque pipelines untouched.
                        guard let d = d.copy() as? MTLRenderPipelineDescriptor else { throw RenderError.resources }
                        if translucent {
                            let target = d.colorAttachments[0]!
                            target.isBlendingEnabled = true
                            target.sourceRGBBlendFactor = .sourceAlpha
                            target.destinationRGBBlendFactor = .oneMinusSourceAlpha
                            target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                        }
                        d.label = pipelineLabel
                        d.vertexFunction = vertex
                        d.fragmentFunction = fragment
                        return try measure(\.materialPipelinesMS) { try device.makeRenderPipelineState(descriptor: d) }
                    }
                    guard registered else { return try makePipeline() }
                    return try registeredPipelines.pipeline(vertex: vertexFunction, fragment: name, color: color, create: makePipeline)
                }
                let materialPipeline = try pipeline(for: function)
                let skinPipeline: (any MTLRenderPipelineState)?
                let diffusion = skinned && skinDiffusion?.material == material.handle ? skinDiffusion : nil
                if skinned && mapped && directionalShadow == nil && environment == nil {
                    let translucent = material.handle == fiberMaterial
                    let entry = translucent ? "street_fragment_skin_fibers" :
                        (diffusion == nil ? "street_fragment_skin_mapped" : "street_fragment_skin_diffusion")
                    skinPipeline = try pipeline(for: diffuseProbe == nil ? entry : entry + "_probe", translucent: translucent)
                } else {
                    skinPipeline = nil
                }
                resources[material.handle] = DecorationMaterial(
                    tint: material.linearColor, texture: texture, metallicRoughnessMap: materialMap,
                    normalMap: normalMap, materialPipeline: materialPipeline, skinPipeline: skinPipeline,
                    finish: skinned ? skin?.finishes[material.handle] : nil,
                    diffusion: diffusion, metallicRoughness: factors,
                    mapped: mapped, hasNormalMap: material.normalMap != nil,
                    normalScale: material.normalScale,
                    emissiveFactor: material.emissiveFactor,
                    clearcoat: SIMD2(material.clearcoatFactor, material.clearcoatRoughnessFactor),
                    normalDirections: material.normalMap == nil ? nil : normalDistribution?.directions)
            }
            let draws = meshData.submeshes.map { DecorationDraw(indexRange: $0.indexRange, material: $0.material) }
            return Decoration(vertices: vertices, indices: indices, indexCount: meshData.indices.count,
                              tangents: tangentBuffer, materials: resources, draws: draws)
        }
        decoration = try meshData.map {
            try uploadMesh($0, distribution: normalDistribution, textureUploads: &registeredTextureUploads)
        }
        let entries = meshTable?.entries ?? []
        meshResourceOrder = entries.map(\.handle)
        meshResources = try Dictionary(uniqueKeysWithValues: entries.map {
            ($0.handle, try uploadMesh($0.mesh, distribution: nil, textureUploads: &registeredTextureUploads,
                                       registered: true, skinned: skin?.usesSurfaceGradients == true && $0.handle == skin?.handle,
                                       timer: uploadTimer))
        })
        meshTextureUploads = registeredTextureUploads.statistics
        meshPipelines = registeredPipelines.statistics
        meshUploadTiming = uploadTimer?.result
        instanceCount = props.count
        if let meshTable, meshTable.allowsOffscreenReplacement {
            let share = meshTable.shareIdenticalTextures
            replacementPipelineCounts = { registeredPipelines.statistics }
            uploadReplacementMesh = { source, allocation in
                // A replacement shares textures within its upload only. The live
                // materials own texture storage, with no cache retaining retired maps.
                var textures = SceneMeshTextureUploads(shareIdentical: share)
                return try uploadMesh(source, distribution: nil, textureUploads: &textures, registered: true,
                                      indexAllocation: allocation)
            }
        }
    }

    /// Snapshot the identity markers only. Holding this value cannot keep
    /// retired GPU buffers or textures alive.
    package struct MeshRevision {
        fileprivate let versions: [SceneMeshResourceTable.Handle: RegisteredMeshVersion]
    }

    package var meshRevision: MeshRevision {
        MeshRevision(versions: meshResources.mapValues { $0.version })
    }

    package func matches(_ revision: MeshRevision) -> Bool {
        revision.versions.count == meshResources.count &&
            revision.versions.allSatisfy { meshResources[$0.key]?.version === $0.value }
    }

    /// Per-admission identity for one registered handle. Unrelated mesh edits
    /// preserve this token; replacing, evicting or reusing the handle does not.
    /// The identity marker never retains GPU resource storage.
    package struct MeshGeneration: Sendable {
        package let handle: SceneMeshResourceTable.Handle
        fileprivate let version: RegisteredMeshVersion
    }

    package func meshGeneration(for handle: SceneMeshResourceTable.Handle) -> MeshGeneration? {
        guard let version = meshResources[handle]?.version else { return nil }
        return MeshGeneration(handle: handle, version: version)
    }

    package func matches(_ generation: MeshGeneration) -> Bool {
        meshResources[generation.handle]?.version === generation.version
    }

    /// For the budgeted offscreen session. The caller validates aggregate charge and
    /// holds a reservation for retaining commands that used the previous mesh.
    func replaceRegisteredMesh(_ entry: SceneMeshResourceTable.Entry, indexAllocation: IndexAllocation,
                               beforePublish: () throws -> Void) throws {
        guard meshResources[entry.handle] != nil, skinnedMesh?.handle != entry.handle, let uploadReplacementMesh else {
            throw RenderError.badCommand("Cannot replace the registered mesh")
        }
        let replacement = try uploadReplacementMesh(entry.mesh, indexAllocation)
        try beforePublish()
        meshResources[entry.handle] = replacement
    }

    package func addRegisteredMesh(_ entry: SceneMeshResourceTable.Entry) throws {
        guard meshResources[entry.handle] == nil, meshResourceOrder.count < SceneMeshResourceTable.maximumEntries,
              let uploadReplacementMesh else { throw RenderError.badCommand("Cannot add the registered mesh") }
        let resource = try uploadReplacementMesh(entry.mesh, .device)
        meshResources[entry.handle] = resource
        meshResourceOrder.append(entry.handle)
    }

    func evictRegisteredMesh(_ handle: SceneMeshResourceTable.Handle, beforePublish: () throws -> Void) throws {
        guard uploadReplacementMesh != nil, skinnedMesh?.handle != handle,
              let index = meshResourceOrder.firstIndex(of: handle) else {
            throw RenderError.badCommand("Cannot evict the registered mesh")
        }
        try beforePublish()
        meshResources.removeValue(forKey: handle)
        meshResourceOrder.remove(at: index)
    }

    private static func upload(device: any MTLDevice, mapped: Bool, width: Int, height: Int, rgba: [UInt8], format: MTLPixelFormat) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                   height: height, mipmapped: mapped)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.resources }
        if mapped {
            let encoding: MaterialMipChain.Encoding = format == .rgba8Unorm_srgb ? .sRGB : .linear
            guard let levels = MaterialMipChain.make(width: width, height: height, rgba: rgba, encoding: encoding),
                  levels.count == texture.mipmapLevelCount else { throw RenderError.resources }
            for (index, level) in levels.enumerated() {
                level.rgba.withUnsafeBytes {
                    guard let bytes = $0.baseAddress else { return }
                    texture.replace(region: MTLRegionMake2D(0, 0, level.width, level.height), mipmapLevel: index,
                                    withBytes: bytes, bytesPerRow: level.width * 4)
                }
            }
        } else {
            rgba.withUnsafeBytes {
                guard let bytes = $0.baseAddress else { return }
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: bytes, bytesPerRow: width * 4)
            }
        }
        return texture
    }

    /// Replaces the diffuse coefficients for future encodes on this renderer's owner.
    /// A renderer must have opted into the diffuse probe pipelines at initialization.
    @discardableResult
    public func updateDiffuseProbe(_ probe: StreetDiffuseEnvironmentProbe) -> Bool {
        guard diffuseProbe != nil else { return false }
        diffuseProbe = probe
        return true
    }

    /// Reset at route resets and discontinuous teleports. Each renderer owns its own session.
    public func resetCamera() {
        cameraSession.reset(); cameraEpoch &+= 1
        cameraDiagnostic = nil
        activeMotionDiagnostic?.invalidate(.cameraReset)
    }

    /// Create one bounded serial diagnostic. A renderer must explicitly opt in at initialization.
    public func makeMotionDiagnostic(width: Int, height: Int, validateStaticHistory: Bool = false,
                                     historySampling: StreetStaticHistorySampling = .strictNearest) throws -> StreetMotionDiagnostic {
        guard motionDiagnosticsEnabled else { throw StreetMotionDiagnosticError.disabled }
        guard activeMotionDiagnostic == nil else { throw StreetMotionDiagnosticError.alreadyCreated }
        let diagnostic = try StreetMotionDiagnostic(owner: ObjectIdentifier(self), device: device, queue: queue,
                                                     width: width, height: height, validateStaticHistory: validateStaticHistory,
                                                     historySampling: historySampling)
        activeMotionDiagnostic = diagnostic
        return diagnostic
    }

    private enum FrameInput {
        case street(SceneSnapshot)
        case boxes(BoxSceneSnapshot)

        var driving: Bool {
            if case let .street(scene) = self { return scene.driving }
            return false
        }
    }

    /// Encode an explicit view, boxes, and optional placements of this renderer's uploaded mesh.
    /// This path opts out of follow-camera and temporal diagnostics. It reports `.legacy`
    /// through the follow-camera status API.
    @discardableResult
    public func encode(snapshot: BoxSceneSnapshot, aspect: Float, pass: MTLRenderPassDescriptor,
                       command: any MTLCommandBuffer) -> Bool {
        encodeImpl(input: .boxes(snapshot), aspect: aspect, pass: pass, command: command, elapsed: nil,
                   motionDiagnostic: nil, referenceRasterTransform: nil)
    }

    /// Encodes an explicit scene and captures the uploaded versions of its identified rigid mesh placements.
    /// A non-nil receipt means encoding succeeded. Use it as history only after successful GPU completion.
    /// Submit and mutate registered resources on the renderer's owning executor.
    public func encodeTrackedMeshes(snapshot: BoxSceneSnapshot, aspect: Float, pass: MTLRenderPassDescriptor,
                                    command: any MTLCommandBuffer) -> BoxSceneSnapshot.RegisteredMeshFrame? {
        guard command.commandQueue === queue, command.status == .notEnqueued,
              encode(snapshot: snapshot, aspect: aspect, pass: pass, command: command) else { return nil }
        return trackedMeshPoses(snapshot)
    }

    private func trackedMeshPoses(_ snapshot: BoxSceneSnapshot) -> BoxSceneSnapshot.RegisteredMeshFrame {
        let entries = (snapshot.meshPlacements ?? []).compactMap { placement -> BoxSceneSnapshot.RegisteredMeshFrame.Entry? in
            guard let id = placement.actorID, let handle = placement.resource, handle != skinnedMesh?.handle,
                  let version = meshResources[handle]?.version else { return nil }
            return .init(placement: placement, actorID: id, version: version)
        }
        return BoxSceneSnapshot.RegisteredMeshFrame(entries: entries)
    }

    /// Package-only color control with an explicit texture-footprint scale for supersampled references.
    package func encodeBoxRasterReference(snapshot: BoxSceneSnapshot, pass: MTLRenderPassDescriptor,
                                          command: any MTLCommandBuffer, rasterShiftPixels: SIMD2<Float>,
                                          textureFootprintScale: SIMD2<Float> = .one) -> Bool {
        guard let color = pass.colorAttachments[0].texture, color.pixelFormat == sceneColorFormat,
              let transform = StreetReferenceRasterShift.matrix(rasterShiftPixels, width: color.width, height: color.height),
              textureFootprintScale.x.isFinite, textureFootprintScale.y.isFinite,
              (1...8).contains(textureFootprintScale.x), (1...8).contains(textureFootprintScale.y)
        else { return false }
        return encodeImpl(input: .boxes(snapshot), aspect: Float(color.width) / Float(color.height), pass: pass,
                          command: command, elapsed: nil, motionDiagnostic: nil,
                          referenceRasterTransform: rasterShiftPixels == .zero ? nil : transform,
                          textureFootprintScale: textureFootprintScale)
    }

    /// Renders a bounded known-frequency texture through the same fragment sampler
    /// and Camera uniform used by selected frontage. Benchmark-only validation.
    package func encodeTextureFootprintProbe(texture: any MTLTexture, pass: MTLRenderPassDescriptor,
                                             command: any MTLCommandBuffer,
                                             textureFootprintScale: SIMD2<Float>, uvOrigin: SIMD2<Float>,
                                             uvGradientX: SIMD2<Float>, uvGradientY: SIMD2<Float>) -> Bool {
        guard command.commandQueue === queue, command.status == .notEnqueued,
              let target = pass.colorAttachments[0].texture, target.pixelFormat == sceneColorFormat,
              texture.textureType == .type2D, texture.pixelFormat == .r32Float,
              (1...128).contains(target.width), (1...128).contains(target.height),
              textureFootprintScale.x.isFinite, textureFootprintScale.y.isFinite,
              (1...8).contains(textureFootprintScale.x), (1...8).contains(textureFootprintScale.y),
              uvOrigin.x.isFinite, uvOrigin.y.isFinite,
              uvGradientX.x.isFinite, uvGradientX.y.isFinite,
              uvGradientY.x.isFinite, uvGradientY.y.isFinite else { return false }
        if textureFootprintProbePipeline == nil {
            guard let vertex = shaderLibrary.makeFunction(name: "street_texture_footprint_probe_vertex"),
                  let fragment = shaderLibrary.makeFunction(name: "street_texture_footprint_probe_fragment") else {
                return false
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "Street / texture footprint probe"
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = sceneColorFormat
            textureFootprintProbePipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        guard let textureFootprintProbePipeline,
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        let width = Float(target.width), height = Float(target.height)
        let left = uvOrigin
        let right = uvOrigin + uvGradientX * width
        let top = uvOrigin + uvGradientY * height
        let topRight = right + uvGradientY * height
        let vertices = [
            TextureFootprintProbeVertex(position: [-1, -1, 0, 1], uv: left),
            TextureFootprintProbeVertex(position: [1, -1, 0, 1], uv: right),
            TextureFootprintProbeVertex(position: [1, 1, 0, 1], uv: topRight),
            TextureFootprintProbeVertex(position: [-1, -1, 0, 1], uv: left),
            TextureFootprintProbeVertex(position: [1, 1, 0, 1], uv: topRight),
            TextureFootprintProbeVertex(position: [-1, 1, 0, 1], uv: top)
        ]
        var camera = Camera(viewProjection: matrix_identity_float4x4, eye: .zero,
                            lightPositionRange: .zero, lightColorIntensity: .zero, lightRegion: .zero,
                            directionalLightDirection: .zero, directionalLightColorIntensity: .zero)
        camera.textureFootprintScale = [textureFootprintScale.x, textureFootprintScale.y, 0, 0]
        encoder.label = "Street texture footprint probe"
        encoder.setRenderPipelineState(textureFootprintProbePipeline)
        vertices.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { encoder.setVertexBytes(base, length: bytes.count, index: 0) }
        }
        encoder.setFragmentBytes(&camera, length: MemoryLayout<Camera>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
        encoder.endEncoding()
        return true
    }

    package var supportsPackedStaticHistory: Bool {
        instanceCount <= RegisteredMeshMotionDiagnostic.packedStaticFaceLimit / 6
    }

    /// Offscreen probe, serial by default. Submit a successful encode in order.
    /// History requires the latest completed receipt. Pass nil on cuts, skips,
    /// errors or changed targets. Copy shared vectors inside their own command.
    /// Current pixels with multiple matching depth fragments emit zero.
    /// Alpha encodes a narrowly sampled previous visibility check.
    package func encodeRegisteredMeshMotion(snapshot: BoxSceneSnapshot, pass: MTLRenderPassDescriptor,
                                            command: any MTLCommandBuffer, diagnostic: RegisteredMeshMotionDiagnostic,
                                            previous: RegisteredMeshMotionDiagnostic.Frame?,
                                            rasterShiftPixels: SIMD2<Float> = .zero) -> RegisteredMeshMotionDiagnostic.Frame? {
        let output = diagnostic.texture
        guard supportsMeshMotionCoverage,
              !diagnostic.validatesStaticHistory || diagnostic.encoding == .unpackedReference || supportsPackedStaticHistory,
              let color = pass.colorAttachments[0].texture, let depth = pass.depthAttachment.texture,
              output.device === device, color.device === device, depth.device === device, command.retainedReferences,
              color.pixelFormat == sceneColorFormat,
              color.pixelFormat == ToneMapPass.outputFormat || color.pixelFormat == ToneMapPass.sceneFormat,
              depth.pixelFormat == Self.depthFormat,
              color.textureType == .type2D, depth.textureType == .type2D,
              color.sampleCount == 1, depth.sampleCount == 1, depth.storageMode != .memoryless,
              color.width == output.width, color.height == output.height,
              depth.width == output.width, depth.height == output.height,
              pass.colorAttachments[0].level == 0, pass.depthAttachment.level == 0,
              pass.depthAttachment.loadAction == .clear, pass.depthAttachment.clearDepth == 1,
              pass.depthAttachment.storeAction == .store,
              pass.renderTargetArrayLength <= 1, pass.rasterizationRateMap == nil,
              (pass.renderTargetWidth == 0 || pass.renderTargetWidth == output.width),
              (pass.renderTargetHeight == 0 || pass.renderTargetHeight == output.height),
              let raster = StreetReferenceRasterShift.matrix(rasterShiftPixels, width: output.width, height: output.height),
              command.commandQueue === queue, command.status == .notEnqueued,
              let history = diagnostic.prepare(previous: previous, command: command) else { return nil }
        let aspect = Float(output.width) / Float(output.height)
        let shift = rasterShiftPixels == .zero ? nil : raster
        guard encodeImpl(input: .boxes(snapshot), aspect: aspect, pass: pass, command: command, elapsed: nil,
                         motionDiagnostic: nil, referenceRasterTransform: shift) else { return nil }
        let poses = trackedMeshPoses(snapshot)
        let baseProjection = Self.projection(aspect) * Self.lookAt(snapshot.eye, snapshot.target)
        let viewProjection = shift.map { $0 * baseProjection } ?? baseProjection
        let prior = history.previous
        let projectsStatic = diagnostic.staticPipeline != nil && prior?.staticVersion === staticSceneVersion
        let drawsStatic = diagnostic.validatesStaticHistory || projectsStatic
        if drawsStatic || !poses.entries.isEmpty {
            guard encodeMeshMotionCoverage(snapshot: snapshot, depth: depth, viewProjection: viewProjection,
                                           diagnostic: diagnostic, command: command) else { return nil }
        }

        let vectors = MTLRenderPassDescriptor()
        vectors.colorAttachments[0].texture = output
        vectors.colorAttachments[0].loadAction = .clear
        vectors.colorAttachments[0].storeAction = .store
        vectors.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        vectors.colorAttachments[1].texture = diagnostic.sampledSurface[history.slot]
        vectors.colorAttachments[1].loadAction = .clear
        vectors.colorAttachments[1].storeAction = .store
        vectors.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0)
        vectors.depthAttachment.texture = depth
        vectors.depthAttachment.loadAction = .load
        vectors.depthAttachment.storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: vectors) else { return nil }
        encoder.label = "Registered mesh motion projection"
        encoder.setDepthStencilState(diagnostic.depthState)
        encoder.setFragmentTexture(diagnostic.coverage, index: 0)
        encoder.setFragmentTexture(diagnostic.sampledSurface[1 - history.slot], index: 1)
        if drawsStatic, let staticPipeline = diagnostic.staticPipeline {
            var camera = Camera(viewProjection: viewProjection, eye: SIMD4(snapshot.eye, 1), lightPositionRange: .zero,
                                lightColorIntensity: .zero, lightRegion: .zero,
                                directionalLightDirection: .zero, directionalLightColorIntensity: .zero)
            var uniform = StreetMotionUniform(previousViewProjection: prior?.viewProjection ?? viewProjection,
                                               viewportAndPair: [Float(output.width), Float(output.height),
                                                                 projectsStatic ? 1 : 0, 0])
            encoder.setRenderPipelineState(staticPipeline)
            encoder.setVertexBuffer(mesh, offset: 0, index: 0)
            encoder.setVertexBuffer(street, offset: 0, index: 1)
            encoder.setVertexBytes(&camera, length: MemoryLayout<Camera>.stride, index: 2)
            encoder.setVertexBytes(&uniform, length: MemoryLayout<StreetMotionUniform>.stride, index: 4)
            encoder.setFragmentBytes(&uniform, length: MemoryLayout<StreetMotionUniform>.stride, index: 0)
            if diagnostic.staticHistorySampling == .conservativeSubpixel {
                var eyes = StreetHistoryEyes(current: camera.eye, previousViewProjection: prior?.viewProjection)
                encoder.setFragmentBytes(&eyes, length: MemoryLayout<StreetHistoryEyes>.stride, index: 1)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: instanceCount)
        }
        encoder.setRenderPipelineState(diagnostic.pipeline)
        var currentMatrix = viewProjection
        encoder.setVertexBytes(&currentMatrix, length: MemoryLayout<simd_float4x4>.stride, index: 2)
        let previousSlots = Dictionary(uniqueKeysWithValues: (prior?.poses.entries ?? []).enumerated().map {
            ($0.element.actorID, UInt32($0.offset + 1))
        })
        let previousPoses = Dictionary(uniqueKeysWithValues: poses.rigidPairs(previous: prior?.poses).map {
            ($0.actorID, $0.previous)
        })
        for (index, entry) in poses.entries.enumerated() {
            let placement = entry.placement
            guard let handle = placement.resource, let mesh = meshResources[handle] else { continue }
            let previousPose = previousPoses[entry.actorID]
            let priorPlacement = previousPose ?? placement
            let previousSlot = previousPose == nil ? 0 : (previousSlots[entry.actorID] ?? 0)
            var slots = SIMD2(UInt32(index + 1), previousSlot)
            var uniform = StreetMotionUniform(previousViewProjection: prior?.viewProjection ?? viewProjection,
                                               viewportAndPair: [Float(output.width), Float(output.height),
                                                                 previousSlot == 0 ? 0 : 1, 0])
            var current = Instance(placement.translation, SIMD3(repeating: placement.uniformScale),
                                   .zero, heading: placement.headingRadians)
            var previousInstance = Instance(priorPlacement.translation, SIMD3(repeating: priorPlacement.uniformScale),
                                            .zero, heading: priorPlacement.headingRadians)
            encoder.setVertexBytes(&current, length: MemoryLayout<Instance>.stride, index: 1)
            encoder.setVertexBytes(&previousInstance, length: MemoryLayout<Instance>.stride, index: 3)
            encoder.setVertexBytes(&uniform, length: MemoryLayout<StreetMotionUniform>.stride, index: 4)
            encoder.setFragmentBytes(&uniform, length: MemoryLayout<StreetMotionUniform>.stride, index: 0)
            encoder.setFragmentBytes(&slots, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
            encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount, indexType: .uint16,
                                           indexBuffer: mesh.indices, indexBufferOffset: 0)
        }
        encoder.endEncoding()
        let frame = RegisteredMeshMotionDiagnostic.Frame(hasPreviousFrame: prior != nil, ticket: RegisteredMeshVersion(),
                                                         staticVersion: staticSceneVersion,
                                                         poses: poses, viewProjection: viewProjection)
        diagnostic.submitted(frame, slot: history.slot, command: command)
        return frame
    }

    private func encodeMeshMotionCoverage(snapshot: BoxSceneSnapshot, depth: any MTLTexture,
                                          viewProjection: simd_float4x4, diagnostic: RegisteredMeshMotionDiagnostic,
                                          command: any MTLCommandBuffer) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = diagnostic.coverage
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .load
        pass.depthAttachment.storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.label = "Registered mesh depth coverage"
        encoder.setRenderPipelineState(diagnostic.coveragePipeline)
        encoder.setDepthStencilState(diagnostic.depthState)
        var camera = Camera(viewProjection: viewProjection, eye: .zero, lightPositionRange: .zero,
                            lightColorIntensity: .zero, lightRegion: .zero,
                                directionalLightDirection: .zero, directionalLightColorIntensity: .zero)
        encoder.setVertexBytes(&camera, length: MemoryLayout<Camera>.stride, index: 2)
        encoder.setVertexBuffer(mesh, offset: 0, index: 0)
        encoder.setVertexBuffer(street, offset: 0, index: 1)
        // Replaying even culled procedural boxes can only increase the count.
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: instanceCount)
        let boxes = snapshot.boxes.map { Instance($0.center, $0.size, .zero, heading: $0.headingRadians) }
        if !boxes.isEmpty {
            boxes.withUnsafeBytes {
                if let address = $0.baseAddress { encoder.setVertexBytes(address, length: $0.count, index: 1) }
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: boxes.count)
        }
        func draw(_ mesh: Decoration, instance: Instance) {
            var instance = instance
            if let tangents = mesh.tangents {
                encoder.setRenderPipelineState(diagnostic.tangentCoveragePipeline)
                encoder.setVertexBuffer(tangents, offset: 0, index: 3)
            } else {
                encoder.setRenderPipelineState(diagnostic.coveragePipeline)
            }
            encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&instance, length: MemoryLayout<Instance>.stride, index: 1)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount, indexType: .uint16,
                                           indexBuffer: mesh.indices, indexBufferOffset: 0)
        }
        for placement in snapshot.meshPlacements ?? [] {
            let resource = placement.resource.map { meshResources[$0] } ?? decoration
            guard let resource else { continue }
            draw(resource, instance: Instance(placement.translation, SIMD3(repeating: placement.uniformScale),
                                              .zero, heading: placement.headingRadians))
        }
        encoder.endEncoding()
        return true
    }

    package func measureSkinUpload() { skinnedMesh?.pass.measurePaletteCopy = true }
    package var skinPaletteCopyMS: Double? { skinnedMesh?.pass.paletteCopyMS }

    /// Encodes deformation followed by the explicit scene. Commit the supplied command
    /// after this method returns. Present a drawable only for `.sceneEncoded`.
    /// A throw means no deformation slot was acquired by this call.
    package func abandonUnsubmittedSkin(_ command: any MTLCommandBuffer) {
        skinnedMesh?.pass.abandonUnsubmitted(command)
    }

    public func encodeSkinned(snapshot: BoxSceneSnapshot, pose: Skeleton.Pose, slot: Int, aspect: Float,
                              pass: MTLRenderPassDescriptor, command: any MTLCommandBuffer) throws -> StreetSkinSubmissionResult {
        try encodeSkin(snapshot: snapshot, pose: pose, slot: slot, aspect: aspect, pass: pass,
                       command: command, raster: nil)
    }

    /// Encode one on-foot gameplay frame with a game-supplied local pose.
    /// Submit the command even for deformationOnly to retire its slot, but
    /// present only sceneEncoded. While driving use encode(scene:...) instead.
    public func encodeSkinned(scene: SceneSnapshot, pose: Skeleton.Pose, slot: Int, aspect: Float,
                              pass: MTLRenderPassDescriptor, command: any MTLCommandBuffer,
                              elapsed: Float? = nil) throws -> StreetSkinSubmissionResult {
        cameraDiagnostic = nil
        guard streetActors != nil, let skinnedMesh, !scene.driving, aspect.isFinite, aspect > 0,
              Self.hasCompatibleRenderTargets(pass, colorFormat: colorPixelFormat) else {
            throw RenderError.badCommand("Invalid pedestrian skin submission")
        }
        let output = try skinnedMesh.pass.encode(pose: pose, slot: slot, command: command)
        let encoded = encodeImpl(input: .street(scene), aspect: aspect, pass: pass, command: command,
                                 elapsed: elapsed, motionDiagnostic: nil, referenceRasterTransform: nil,
                                 skinOutput: output)
        return encoded ? .sceneEncoded : .deformationOnly
    }

    /// Serial reference for measuring jitter on the same deformation and camera.
    package func encodeSkinRasterReference(snapshot: BoxSceneSnapshot, pose: Skeleton.Pose, slot: Int,
                                            pass: MTLRenderPassDescriptor, command: any MTLCommandBuffer,
                                            shift: SIMD2<Float>) throws -> StreetSkinSubmissionResult {
        guard let color = pass.colorAttachments[0].texture, color.pixelFormat == sceneColorFormat,
              let transform = StreetReferenceRasterShift.matrix(shift, width: color.width, height: color.height)
        else { throw RenderError.badCommand("Invalid skin reference target or shift") }
        return try encodeSkin(snapshot: snapshot, pose: pose, slot: slot, aspect: Float(color.width)/Float(color.height),
                              pass: pass, command: command, raster: transform)
    }

    package static func skinReferenceProjection(_ snapshot: BoxSceneSnapshot, aspect: Float) -> simd_float4x4 {
        projection(aspect) * lookAt(snapshot.eye, snapshot.target)
    }

    private func encodeSkin(snapshot: BoxSceneSnapshot, pose: Skeleton.Pose, slot: Int, aspect: Float,
                            pass: MTLRenderPassDescriptor, command: any MTLCommandBuffer,
                            raster: simd_float4x4?) throws -> StreetSkinSubmissionResult {
        guard let skinnedMesh, aspect.isFinite, aspect > 0, activeMotionDiagnostic == nil,
              let placements = snapshot.meshPlacements,
              placements.contains(where: { $0.resource == skinnedMesh.handle }),
              placements.allSatisfy({ placement in
                  if let handle = placement.resource { return meshResources[handle] != nil }
                  return decoration != nil
              }) else { throw RenderError.badCommand("Invalid explicit skin submission") }
        let output = try skinnedMesh.pass.encode(pose: pose, slot: slot, command: command)
        let encoded = encodeImpl(input: .boxes(snapshot), aspect: aspect, pass: pass, command: command, elapsed: nil,
                                 motionDiagnostic: nil, referenceRasterTransform: raster, skinOutput: output)
        return encoded ? .sceneEncoded : .deformationOnly
    }

    /// Opt-in callers must supply elapsed seconds since the last successful submission.
    /// A successful encode advances the session; callers must submit that command buffer.
    /// With directional shadows enabled, `command` must come from this renderer's queue.
    /// The pass must bind color slot zero and depth attachments using this renderer's formats
    /// and single-sample pipeline; extra color or stencil attachments and layered rendering are
    /// unsupported. Matching nonzero mip levels and valid slices/depth planes are allowed.
    /// A motion diagnostic additionally requires a full-size, single-sample 2D color/depth
    /// pass cleared with depth 1, no rasterization-rate map, and serial completion on this queue.
    @discardableResult
    public func encode(scene: SceneSnapshot, aspect: Float, pass: MTLRenderPassDescriptor,
                       command: any MTLCommandBuffer, elapsed: Float? = nil,
                       motionDiagnostic: StreetMotionDiagnostic? = nil) -> Bool {
        encodeImpl(input: .street(scene), aspect: aspect, pass: pass, command: command, elapsed: elapsed,
                   motionDiagnostic: motionDiagnostic, referenceRasterTransform: nil)
    }

    // Package-only, serial offscreen research seam. Positive shifts move
    // rasterized geometry right/down in target pixels. Its motion matrices
    // include that shift. It is not used by the native host or public API.
    @discardableResult
    package func encodeJitterReference(scene: SceneSnapshot, aspect: Float, pass: MTLRenderPassDescriptor,
                                       command: any MTLCommandBuffer, motionDiagnostic: StreetMotionDiagnostic,
                                       rasterShiftPixels: SIMD2<Float>) -> Bool {
        guard let transform = StreetReferenceRasterShift.matrix(rasterShiftPixels, width: motionDiagnostic.width,
                                                                 height: motionDiagnostic.height) else {
            motionDiagnostic.invalidate(.invalidInput); return false
        }
        return encodeImpl(input: .street(scene), aspect: aspect, pass: pass, command: command, elapsed: nil,
                          motionDiagnostic: motionDiagnostic, referenceRasterTransform: rasterShiftPixels == .zero ? nil : transform)
    }

    private func encodeImpl(input: FrameInput, aspect: Float, pass: MTLRenderPassDescriptor,
                            command: any MTLCommandBuffer, elapsed: Float?,
                            motionDiagnostic: StreetMotionDiagnostic?, referenceRasterTransform: simd_float4x4?,
                            textureFootprintScale: SIMD2<Float> = .one,
                            skinOutput: SkinDeformationPass.Output? = nil) -> Bool {
        cameraDiagnostic = nil
        guard aspect.isFinite && aspect > 0 else {
            cameraStatus = .invalidInput; (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput); return false
        }
        // Diagnostic passes need the specific resize reason before the
        // shared compatibility check rejects a partial viewport.
        let compatible = Self.hasCompatibleRenderTargets(pass, colorFormat: colorPixelFormat)
        if !compatible { cameraStatus = .invalidInput }
        if motionDiagnostic == nil && !compatible {
            activeMotionDiagnostic?.invalidate(.invalidInput)
            return false
        }
        // The tracked reusable shadow texture is synchronized only on this renderer's queue.
        guard shadow == nil || command.commandQueue === queue else {
            (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput); return false
        }
        if let active = activeMotionDiagnostic {
            if case .boxes = input { return false }
            guard command.commandQueue === queue, command.status == .notEnqueued else {
                active.invalidate(.invalidInput); return false
            }
            guard !active.hasPendingFrame else { return false }
        }
        if let diagnostic = motionDiagnostic {
            guard motionDiagnosticsEnabled, diagnostic.owner == ObjectIdentifier(self),
                  diagnostic.queue === queue, command.commandQueue === queue,
                  let color = pass.colorAttachments[0].texture,
                  let depth = pass.depthAttachment.texture,
                  pass.colorAttachments[0].level == 0, pass.colorAttachments[0].slice == 0,
                  pass.depthAttachment.level == 0, pass.depthAttachment.slice == 0,
                  pass.colorAttachments[0].loadAction == .clear, pass.depthAttachment.loadAction == .clear,
                  pass.depthAttachment.clearDepth == 1, color.textureType == .type2D, depth.textureType == .type2D,
                  pass.renderTargetArrayLength <= 1, pass.rasterizationRateMap == nil,
                  color.sampleCount == 1, depth.sampleCount == 1, depth.pixelFormat == Self.depthFormat,
                  depth.width == color.width, depth.height == color.height else {
                diagnostic.invalidate(.invalidInput); return false
            }
            guard !diagnostic.hasPendingFrame else { return false }
            guard color.width == diagnostic.width, color.height == diagnostic.height,
                  (pass.renderTargetWidth == 0 || pass.renderTargetWidth == diagnostic.width),
                  (pass.renderTargetHeight == 0 || pass.renderTargetHeight == diagnostic.height) else {
                cameraStatus = .invalidInput
                diagnostic.invalidate(.resize); return false
            }
            guard compatible else {
                diagnostic.invalidate(.invalidInput)
                return false
            }
        }
        var next = cameraSession
        let eye: SIMD3<Float>
        let target: SIMD3<Float>
        let moving: [Instance]
        let meshPlacements: [BoxSceneSnapshot.MeshPlacement]?
        switch input {
        case let .street(scene):
            if streetActors != nil && skinnedMesh != nil && !scene.driving && skinOutput == nil { return false }
            let cameraView = next.resolve(scene: scene, aspect: aspect, elapsed: elapsed)
            cameraStatus = cameraView.status
            cameraDiagnostic = next.lastDiagnostic
            guard let resolved = cameraView.eye else {
                // Persist rejected seeds and mode changes, but never render an unchecked eye.
                cameraSession = next
                (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput)
                return false
            }
            eye = resolved
            target = cameraView.target
            if let streetActors {
                typealias Placement = BoxSceneSnapshot.MeshPlacement
                func place(_ pose: Pose, _ handle: SceneMeshResourceTable.Handle) -> Placement? {
                    // Street.metal rotates local -Z to Pose.forward at positive heading.
                    Placement(translation: [pose.position.x, 0, pose.position.y],
                              headingRadians: pose.heading, resource: handle)
                }
                guard let car = place(scene.car, streetActors.vehicle) else { return false }
                var placements = [car]
                if decoration != nil {
                    guard let identity = Placement(translation: .zero) else { return false }
                    placements.append(identity)
                }
                if !scene.driving {
                    guard let player = place(scene.player, streetActors.pedestrian) else { return false }
                    placements.append(player)
                }
                moving = []
                meshPlacements = placements
            } else {
                moving = Self.actors(scene)
                meshPlacements = nil
            }
        case let .boxes(snapshot):
            guard snapshot.meshPlacements?.allSatisfy({ placement in
                if let handle = placement.resource { return meshResources[handle] != nil }
                return decoration != nil
            }) ?? true else { return false }
            eye = snapshot.eye
            target = snapshot.target
            cameraStatus = .legacy
            next.reset()
            moving = snapshot.boxes.map { Instance($0.center, $0.size, $0.linearColor, heading: $0.headingRadians) }
            meshPlacements = snapshot.meshPlacements
        }
        var batches: [SceneMeshResourceTable.Handle?: [Instance]] = [:]
        if let meshPlacements {
            for placement in meshPlacements {
                batches[placement.resource, default: []].append(
                    Instance(placement.translation, SIMD3(repeating: placement.uniformScale), .zero,
                             heading: placement.headingRadians))
            }
        }
        func forEachMesh(_ draw: (Decoration, [Instance]?, SkinDeformationPass.Output?) -> Void) {
            if meshPlacements == nil {
                if let decoration { draw(decoration, nil, nil) }
                return
            }
            if let decoration, let instances = batches[nil] { draw(decoration, instances, nil) }
            for handle in meshResourceOrder {
                if let instances = batches[handle], let asset = meshResources[handle] {
                    let deformation = skinOutput.flatMap { handle == skinnedMesh?.handle ? $0 : nil }
                    draw(asset, instances, deformation)
                }
            }
        }
        func bindMeshInstances(_ encoder: any MTLRenderCommandEncoder, tint: SIMD3<Float>,
                               instances: inout [Instance]?) {
            if let indices = instances?.indices {
                let color = SIMD4(tint, Float(InstancedSurface.legacy.rawValue))
                for index in indices { instances?[index].color = color }
                instances?.withUnsafeBytes {
                    if let bytes = $0.baseAddress { encoder.setVertexBytes(bytes, length: $0.count, index: 1) }
                }
            } else {
                var identity = Instance(.zero, SIMD3(repeating: 1), tint)
                encoder.setVertexBytes(&identity, length: MemoryLayout<Instance>.stride, index: 1)
            }
        }
        let projection = Self.projection(aspect)
        let viewMatrix = Self.lookAt(eye, target)
        var viewProjection = projection * viewMatrix
        if let referenceRasterTransform { viewProjection = referenceRasterTransform * viewProjection }
        var motionFrame: StreetMotionFrame?
        if let diagnostic = motionDiagnostic {
            guard let frame = diagnostic.prepare(matrix: viewProjection, cameraEpoch: cameraEpoch, driving: input.driving) else {
                diagnostic.invalidate(.invalidInput); return false
            }
            motionFrame = frame
        }
        guard var graphExecution = renderGraphPlans[motionDiagnostic != nil]?.makeExecution() else {
            (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput)
            return false
        }
        let frameShadow: ShadowUniform?
        if let resource = shadow {
            var uniform = resource.uniform
            uniform.viewProjection = resource.options.lightViewProjection(following: target)
            if case .cameraDepth = resource.options.anchor {
                guard let depth = resource.options.depthFrame(eye: eye, view: viewMatrix, nearPlane: Self.cameraNearPlane,
                                                              projectionScale: [projection[0].x, projection[1].y])
                else {
                    (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput)
                    return false
                }
                uniform.viewProjection = depth.near
                uniform.farViewProjection = depth.far
                uniform.farParameters = uniform.parameters
                uniform.parameters.w = depth.inverseDepthRanges.x
                uniform.parameters.x = resource.options.biasMeters * depth.inverseDepthRanges.x
                uniform.farParameters.w = depth.inverseDepthRanges.y
                uniform.farParameters.x = resource.options.biasMeters * depth.inverseDepthRanges.y
                uniform.depthPlane = depth.depthPlane
                uniform.depthSelection = depth.selection
            } else if let radius = resource.options.farRadius,
               let projection = resource.options.farLightViewProjection(following: target) {
                uniform.farViewProjection = projection
                uniform.farParameters = resource.uniform.parameters
                uniform.farParameters.x = resource.options.biasMeters / (4 * radius)
                uniform.farParameters.w = 1 / (4 * radius)
            }
            frameShadow = uniform
        } else {
            frameShadow = nil
        }
        var nearCasterStats: StreetShadowCasterStatistics?
        var farCasterStats: StreetShadowCasterStatistics?
        if let shadow, let frameShadow {
            guard graphExecution.enter(StreetRenderPassID.shadow.rawValue) else {
                (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput)
                return false
            }
            let shadowPass = MTLRenderPassDescriptor()
            shadowPass.depthAttachment.texture = shadow.texture
            shadowPass.depthAttachment.loadAction = .clear
            shadowPass.depthAttachment.storeAction = .store
            shadowPass.depthAttachment.clearDepth = 1
            guard let depthView = command.makeRenderCommandEncoder(descriptor: shadowPass) else {
                (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.submissionFailed); return false
            }
            depthView.label = "Street directional shadow"
            depthView.setRenderPipelineState(shadow.pipeline)
            depthView.setDepthStencilState(depthState)
            let tileSize = StreetDirectionalShadow.resolution
            let layerCount = shadow.options.mapCount
            for layer in 0..<layerCount {
                var uniform = frameShadow
                if layerCount == 2 {
                    let x = layer * tileSize
                    depthView.setViewport(MTLViewport(originX: Double(x), originY: 0, width: Double(tileSize),
                                                      height: Double(tileSize), znear: 0, zfar: 1))
                    depthView.setScissorRect(MTLScissorRect(x: x, y: 0, width: tileSize, height: tileSize))
                    if layer == 1 { uniform.viewProjection = uniform.farViewProjection }
                }
                depthView.setVertexBytes(&uniform, length: MemoryLayout<ShadowUniform>.stride, index: 2)
                depthView.setVertexBuffer(mesh, offset: 0, index: 0)
                let usedSelection: Bool
                if let bounds = shadowStaticBounds {
                    let frustum = StreetFrustum(worldToClip: uniform.viewProjection)
                    usedSelection = collectStreetShadowRuns(bounds, frustum: frustum, limit: Self.shadowRunLimit,
                                                            runs: &shadowCasterRuns)
                } else {
                    usedSelection = false
                }
                var submitted = instanceCount
                var drawCalls = 1
                if usedSelection {
                    submitted = 0
                    drawCalls = shadowCasterRuns.count
                    for range in shadowCasterRuns {
                        depthView.setVertexBuffer(street, offset: range.lowerBound * MemoryLayout<Instance>.stride, index: 1)
                        depthView.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: range.count)
                        submitted += range.count
                    }
                } else {
                    depthView.setVertexBuffer(street, offset: 0, index: 1)
                    depthView.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: instanceCount)
                }
                if shadowStaticBounds != nil {
                    let stats = StreetShadowCasterStatistics(total: instanceCount, submitted: submitted,
                                                             drawCalls: drawCalls, usedSelection: usedSelection)
                    if layer == 0 { nearCasterStats = stats } else { farCasterStats = stats }
                }
                if !moving.isEmpty {
                    moving.withUnsafeBytes {
                        if let base = $0.baseAddress { depthView.setVertexBytes(base, length: $0.count, index: 1) }
                    }
                    depthView.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: moving.count)
                }
                forEachMesh { decoration, instances, deformation in
                    var instances = instances
                    let meshCount = instances?.count ?? 1
                    depthView.setVertexBuffer(deformation?.vertices ?? decoration.vertices, offset: 0, index: 0)
                    bindMeshInstances(depthView, tint: decoration.firstTint, instances: &instances)
                    depthView.drawIndexedPrimitives(type: .triangle, indexCount: decoration.indexCount, indexType: .uint16,
                                                    indexBuffer: decoration.indices, indexBufferOffset: 0, instanceCount: meshCount)
                }
            }
            depthView.endEncoding()
        }
        guard graphExecution.enter(StreetRenderPassID.scene.rawValue) else {
            (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput)
            return false
        }
        guard let view = command.makeRenderCommandEncoder(descriptor: pass) else {
            (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.submissionFailed); return false
        }
        view.label = "Street rendering"
        let lightRegion = pointLight?.region
        var camera = Camera(viewProjection: viewProjection,
                            eye: SIMD4(eye, 1),
                            lightPositionRange: SIMD4(pointLight?.position ?? .zero, pointLight?.range ?? 1),
                            lightColorIntensity: SIMD4(pointLight?.linearColor ?? .zero, pointLight?.intensity ?? 0),
                            lightRegion: SIMD4(lightRegion?.lower.x ?? 0, lightRegion?.lower.y ?? 0,
                                               lightRegion?.upper.x ?? 0, lightRegion?.upper.y ?? 0),
                            directionalLightDirection: .zero,
                            directionalLightColorIntensity: .zero)
        camera.textureFootprintScale = [textureFootprintScale.x, textureFootprintScale.y, filterStreetGrain ? 1 : 0, 0]
        var submission = ColorSubmission()
        var boundPipeline: ObjectIdentifier?
        func bind(_ state: any MTLRenderPipelineState) {
            view.setRenderPipelineState(state)
            let identity = ObjectIdentifier(state)
            if let previous = boundPipeline, previous != identity { submission.pipelineChanges += 1 }
            boundPipeline = identity
            submission.pipelineBinds += 1
        }
        bind(pipeline)
        view.setDepthStencilState(depthState)
        view.setVertexBuffer(mesh, offset: 0, index: 0)
        view.setVertexBytes(&camera, length: MemoryLayout<Camera>.stride, index: 2)
        view.setFragmentBytes(&camera, length: MemoryLayout<Camera>.stride, index: 0)
        if var environment {
            view.setFragmentBytes(&environment, length: MemoryLayout<EnvironmentUniform>.stride, index: 3)
        }
        diffuseProbe?.shaderCoefficients.withUnsafeBytes {
            if let bytes = $0.baseAddress { view.setFragmentBytes(bytes, length: $0.count, index: 6) }
        }
        if let shadow, var uniform = frameShadow {
            view.setFragmentBytes(&uniform, length: MemoryLayout<ShadowUniform>.stride, index: 2)
            view.setFragmentTexture(shadow.texture, index: 3)
        }
        if var palette = instancedPalette {
            view.setFragmentBytes(&palette, length: MemoryLayout<InstancedMaterialPalette>.stride, index: 1)
        }
        var nextVisibilityStatistics: StreetVisibilityStatistics?
        if let frontage {
            // Only selected exterior parts use the additional pipeline. Preserve
            // static ordering and keep all other instances on their original shader.
            var actualDraws = 0
            func draw(_ range: Range<Int>) {
                guard !range.isEmpty else { return }
                view.setVertexBuffer(street, offset: range.lowerBound * MemoryLayout<Instance>.stride, index: 1)
                submission.draws += 1
                view.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: range.count)
                actualDraws += 1
            }
            func drawRun(_ range: Range<Int>) {
                frontage.selection.forEach(in: range) { part, selected in
                    guard selected else { draw(part); return }
                    bind(frontage.pipeline)
                    var parameters = frontage.parameters
                    var palette = instancedPalette ?? InstancedMaterialPalette(road: .zero, structures: .zero, vehicleBody: .zero)
                    view.setFragmentBytes(&palette, length: MemoryLayout<InstancedMaterialPalette>.stride, index: 1)
                    view.setFragmentBytes(&parameters, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
                    view.setFragmentTexture(frontage.baseColor, index: 0)
                    view.setFragmentTexture(frontage.metallicRoughness, index: 1)
                    draw(part)
                    bind(pipeline)
                }
            }
            if let staticBounds {
                let frustum = StreetFrustum(worldToClip: viewProjection)
                let counts = forEachStreetVisibleRun(staticBounds, frustum: frustum, drawRun)
                nextVisibilityStatistics = StreetVisibilityStatistics(total: instanceCount, submitted: counts.submitted,
                                                                       drawCalls: actualDraws, frustumUsable: frustum != nil)
            } else {
                drawRun(0..<instanceCount)
            }
        } else if let staticBounds {
            let frustum = StreetFrustum(worldToClip: viewProjection)
            // Draw contiguous visible runs from the immutable instance buffer;
            // do not copy per-frame buffers or change the shadow pass.
            let counts = forEachStreetVisibleRun(staticBounds, frustum: frustum) { range in
                view.setVertexBuffer(street, offset: range.lowerBound * MemoryLayout<Instance>.stride, index: 1)
                submission.draws += 1
                view.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: range.count)
            }
            nextVisibilityStatistics = StreetVisibilityStatistics(total: instanceCount, submitted: counts.submitted,
                                                                   drawCalls: counts.drawCalls, frustumUsable: frustum != nil)
        } else {
            view.setVertexBuffer(street, offset: 0, index: 1)
            submission.draws += 1
            view.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: instanceCount)
        }
        if !moving.isEmpty {
            moving.withUnsafeBytes {
                if let base = $0.baseAddress { view.setVertexBytes(base, length: $0.count, index: 1) }
            }
            submission.draws += 1
            view.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: moving.count)
        }
        func drawMesh(_ decoration: Decoration, _ instances: [Instance]?, _ deformation: SkinDeformationPass.Output?,
                      fringe: Bool) {
            var instances = instances
            let meshCount = instances?.count ?? 1
            view.setVertexBuffer(deformation?.vertices ?? decoration.vertices, offset: 0, index: 0)
            if let tangents = decoration.tangents { view.setVertexBuffer(deformation?.tangents ?? tangents, offset: 0, index: 3) }
            for draw in decoration.draws {
                guard fringe == (deformation != nil && draw.material == fibers?.material) else { continue }
                let material = decoration.materials[draw.material]!
                let skinPipeline = deformation == nil ? nil : material.skinPipeline
                bind(skinPipeline ?? material.materialPipeline ?? pipeline)
                if skinPipeline != nil, let diffusion = material.diffusion {
                    diffusion.samples.withUnsafeBytes { bytes in
                        // 129 float4 rows, constant across all frames of this stream.
                        view.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 9)
                    }
                }
                // Slot 7.w is reserved for opted-in skinned probe finishes.
                let finish = skinPipeline == nil ? 0 : Float(material.finish?.rawValue ?? 0)
                var emissiveFactor = SIMD4(material.emissiveFactor, finish)
                view.setFragmentBytes(&emissiveFactor, length: MemoryLayout<SIMD4<Float>>.stride, index: 7)
                var clearcoat = material.clearcoat
                view.setFragmentBytes(&clearcoat, length: MemoryLayout<SIMD2<Float>>.stride, index: 8)
                if let texture = material.texture { view.setFragmentTexture(texture, index: 0) }
                if let materialMap = material.metallicRoughnessMap { view.setFragmentTexture(materialMap, index: 1) }
                if let normalMap = material.normalMap { view.setFragmentTexture(normalMap, index: 2) }
                if let directions = material.normalDirections {
                    directions.withUnsafeBytes {
                        if let bytes = $0.baseAddress { view.setFragmentBytes(bytes, length: $0.count, index: 5) }
                    }
                }
                if material.normalDirections != nil {
                    var normalScale = material.normalScale
                    view.setFragmentBytes(&normalScale, length: MemoryLayout<Float>.stride, index: 4)
                }
                if let factors = material.metallicRoughness {
                    if material.mapped {
                        let scaleOrDirectionCount = material.normalDirections.map { Float($0.count) }
                            ?? material.normalScale
                        var mappedFactors = SIMD4(factors.x, factors.y, material.hasNormalMap ? 1 : 0,
                                                  scaleOrDirectionCount)
                        view.setFragmentBytes(&mappedFactors, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                    } else {
                        var scalarFactors = factors
                        view.setFragmentBytes(&scalarFactors, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
                    }
                }
                bindMeshInstances(view, tint: material.tint, instances: &instances)
                submission.draws += 1
                submission.meshInstances += meshCount
                view.drawIndexedPrimitives(type: .triangle, indexCount: draw.indexRange.count, indexType: .uint16,
                                           indexBuffer: decoration.indices,
                                           indexBufferOffset: draw.indexRange.lowerBound * MemoryLayout<UInt16>.stride,
                                           instanceCount: meshCount)
            }
        }
        forEachMesh { drawMesh($0, $1, $2, fringe: false) }
        // All opaque geometry must establish depth first. The small fringe group
        // self-blends in authored order and never occludes later fibers with its proxy.
        if let fibers, let skinOutput, let handle = skinnedMesh?.handle, let instances = batches[handle],
           let asset = meshResources[handle] {
            view.setDepthStencilState(fibers.depth)
            drawMesh(asset, instances, skinOutput, fringe: true)
        }
        view.endEncoding()
        if let diagnostic = motionDiagnostic, let frame = motionFrame {
            guard graphExecution.enter(StreetRenderPassID.motion.rawValue) else {
                diagnostic.invalidate(.invalidInput)
                return false
            }
            let motionPass = MTLRenderPassDescriptor()
            motionPass.colorAttachments[0].texture = diagnostic.texture
            motionPass.colorAttachments[0].loadAction = .clear
            motionPass.colorAttachments[0].storeAction = .store
            motionPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            if diagnostic.validateStaticHistory {
                guard let identity = diagnostic.currentIdentity else { diagnostic.invalidate(.submissionFailed); return false }
                motionPass.colorAttachments[1].texture = identity
                motionPass.colorAttachments[1].loadAction = .clear
                motionPass.colorAttachments[1].storeAction = .store
                motionPass.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0)
            }
            motionPass.depthAttachment.texture = diagnostic.depth
            motionPass.depthAttachment.loadAction = .clear
            motionPass.depthAttachment.storeAction = diagnostic.validateStaticHistory ? .store : .dontCare
            motionPass.depthAttachment.clearDepth = 1
            guard let motion = command.makeRenderCommandEncoder(descriptor: motionPass) else {
                diagnostic.invalidate(.submissionFailed); return false
            }
            motion.label = "Static motion diagnostic"
            motion.setRenderPipelineState(diagnostic.staticPipeline)
            motion.setDepthStencilState(diagnostic.depthState)
            var uniform = StreetMotionUniform(previousViewProjection: frame.previousViewProjection ?? frame.currentViewProjection,
                                               viewportAndPair: [Float(frame.width), Float(frame.height),
                                                                 frame.previousViewProjection == nil ? 0 : 1, 0])
            motion.setVertexBytes(&camera, length: MemoryLayout<Camera>.stride, index: 2)
            motion.setVertexBytes(&uniform, length: MemoryLayout<StreetMotionUniform>.stride, index: 4)
            motion.setFragmentBytes(&uniform, length: MemoryLayout<StreetMotionUniform>.stride, index: 0)
            if diagnostic.historySampling == .conservativeSubpixel {
                var eyes = StreetHistoryEyes(current: camera.eye, previousViewProjection: frame.previousViewProjection)
                motion.setFragmentBytes(&eyes, length: MemoryLayout<StreetHistoryEyes>.stride, index: 1)
            }
            if diagnostic.validateStaticHistory {
                guard let previousDepth = diagnostic.previousDepth, let previousIdentity = diagnostic.previousIdentity else {
                    motion.endEncoding(); diagnostic.invalidate(.submissionFailed); return false
                }
                motion.setFragmentTexture(previousDepth, index: 0)
                motion.setFragmentTexture(previousIdentity, index: 1)
            }
            motion.setVertexBuffer(mesh, offset: 0, index: 0)
            motion.setVertexBuffer(street, offset: 0, index: 1)
            motion.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: instanceCount)
            motion.setRenderPipelineState(diagnostic.unsupportedPipeline)
            moving.withUnsafeBytes {
                if let base = $0.baseAddress { motion.setVertexBytes(base, length: $0.count, index: 1) }
            }
            motion.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: moving.count)
            if let decoration {
                var identity = Instance(.zero, SIMD3(repeating: 1), decoration.firstTint)
                motion.setVertexBuffer(decoration.vertices, offset: 0, index: 0)
                motion.setVertexBytes(&identity, length: MemoryLayout<Instance>.stride, index: 1)
                motion.drawIndexedPrimitives(type: .triangle, indexCount: decoration.indexCount, indexType: .uint16,
                                             indexBuffer: decoration.indices, indexBufferOffset: 0)
            }
            motion.endEncoding()
            diagnostic.register(command, frame: frame, cameraEpoch: cameraEpoch)
        }
        guard graphExecution.isComplete else {
            (motionDiagnostic ?? activeMotionDiagnostic)?.invalidate(.invalidInput)
            return false
        }
        lastColorSubmission = submission
        if let nextVisibilityStatistics { visibilityStatistics = nextVisibilityStatistics }
        nearShadowCasters = nearCasterStats
        farShadowCasters = farCasterStats
        if motionDiagnostic == nil { activeMotionDiagnostic?.registerUntracked(command, cameraEpoch: cameraEpoch) }
        cameraSession = next
        return true
    }

    static func hasCompatibleRenderTargets(_ pass: MTLRenderPassDescriptor,
                                           colorFormat: MTLPixelFormat) -> Bool {
        RenderTargetCompatibility.hasCompatibleRenderTargets(pass, colorFormat: colorFormat,
                                                             depthFormat: Self.depthFormat)
    }

    static func occlusionAdjustedEye(anchor: SIMD2<Float>, target: SIMD3<Float>, eye: SIMD3<Float>,
                                     blockers: [Bounds], occluders: CameraOccluders, driving: Bool) -> SIMD3<Float> {
        guard !driving else { return eye }
        return FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                     blockers: blockers, occluders: occluders)
    }

    static let cameraNearPlane: Float = 0.08

    private static func projection(_ aspect: Float) -> simd_float4x4 {
        let near = cameraNearPlane, far: Float = 140
        let y = 1 / tan(Float.pi / 6)
        let r = far / (near - far)
        return simd_float4x4(columns: ([y/aspect,0,0,0], [0,y,0,0], [0,0,r,-1], [0,0,near*r,0]))
    }

    private static func lookAt(_ eye: SIMD3<Float>, _ target: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross([0,1,0], z))
        let y = simd_cross(z, x)
        return simd_float4x4(columns: ([x.x,y.x,z.x,0],[x.y,y.y,z.y,0],[x.z,y.z,z.z,0],
                                       [-simd_dot(x,eye),-simd_dot(y,eye),-simd_dot(z,eye),1]))
    }

    private static func box() -> [Vertex] {
        let p: [SIMD3<Float>] = [[-0.5,-0.5,-0.5],[0.5,-0.5,-0.5],[0.5,0.5,-0.5],[-0.5,0.5,-0.5],
                                 [-0.5,-0.5,0.5],[0.5,-0.5,0.5],[0.5,0.5,0.5],[-0.5,0.5,0.5]]
        let faces: [([Int], SIMD3<Float>)] = [
            ([0,1,2,3],[0,0,-1]),([5,4,7,6],[0,0,1]),([4,0,3,7],[-1,0,0]),
            ([1,5,6,2],[1,0,0]),([3,2,6,7],[0,1,0]),([4,5,1,0],[0,-1,0])
        ]
        return faces.flatMap { q, n in
            [q[0],q[1],q[2],q[0],q[2],q[3]].map { Vertex(point: SIMD4(p[$0],1), normal: SIMD4(n,0), texcoord: .zero) }
        }
    }

    private static func buildStreet(_ layout: StreetLayout, frontageBuilding: Int?) -> (instances: [Instance], frontageIndices: [Int]) {
        var frontageIndices: [Int] = []
        let center = (layout.footprint.lower + layout.footprint.upper) * 0.5
        let extent = layout.footprint.upper - layout.footprint.lower
        var result: [Instance] = [
            Instance([center.x,-0.14,center.y],[extent.x,0.26,extent.y],[0.25,0.24,0.21]),
            Instance([0,0,center.y],[15.8,0.07,extent.y],[0.095,0.10,0.11], surface: .road),
            Instance([-8.5,0.17,center.y],[1.9,0.35,extent.y],[0.46,0.41,0.34]),
            Instance([8.5,0.17,center.y],[1.9,0.35,extent.y],[0.46,0.41,0.34])
        ]
        for z in stride(from: Int(ceil(layout.footprint.lower.y))+4, through: Int(floor(layout.footprint.upper.y))-2, by: 4) {
            result.append(Instance([0,0.041,Float(z)],[0.11,0.01,2.1],[0.65,0.55,0.22],material: 5))
        }
        for x in stride(from: -6, through: 6, by: 2) {
            result.append(Instance([layout.goal.x + Float(x),0.043,layout.goal.y],[0.65,0.01,2.0],[0.29,0.66,0.54],material: 5))
        }
        let palette: [SIMD3<Float>] = [[0.47,0.34,0.28],[0.46,0.45,0.40],[0.33,0.35,0.33]]
        func roomPart(_ bounds: Bounds, above bottom: Float, to top: Float, color: SIMD3<Float>,
                      selectFrontage: Bool = false) {
            let c = (bounds.lower + bounds.upper) * 0.5
            let d = bounds.upper - bounds.lower
            if selectFrontage && d.x > 0 && d.y > 0 && top > bottom { frontageIndices.append(result.count) }
            result.append(Instance([c.x,(top+bottom)*0.5,c.y],[d.x,top-bottom,d.y],color, surface: .structures))
        }
        for (i, bounds) in layout.buildings.enumerated() {
            if let room = layout.interiors[i] {
                let selected = i == frontageBuilding
                for wall in room.streetFacingWalls {
                    roomPart(wall, above: 0, to: 3.4, color: [0.44,0.36,0.27], selectFrontage: selected)
                }
                for wall in room.walls.dropFirst(room.streetFacingWalls.count) {
                    roomPart(wall, above: 0, to: 3.4, color: [0.44,0.36,0.27])
                }
                roomPart(room.doorway, above: 2.85, to: 3.4, color: [0.44,0.36,0.27], selectFrontage: selected)
                roomPart(bounds, above: 3.4, to: 3.57, color: [0.26,0.24,0.21])
                roomPart(bounds, above: -0.03, to: 0.025, color: [0.30,0.24,0.19])
                continue
            }
            let center = (bounds.lower+bounds.upper)*0.5
            let d = bounds.upper-bounds.lower
            let h: Float = 9+Float(i%3)*2.5
            let sign: Float = center.x < 0 ? -1 : 1
            let wallX = sign < 0 ? bounds.upper.x : bounds.lower.x
            if i == frontageBuilding { frontageIndices.append(result.count) }
            result.append(Instance([center.x,h*0.5,center.y],[d.x,h,d.y],palette[i%palette.count], surface: .structures))
            for level in 0..<3 {
                let y = 2.4 + Float(level)*2.7
                result.append(Instance([wallX-sign*0.05,y-0.9,center.y],[0.20,0.25,d.y],[0.26,0.23,0.18]))
                for col in 0..<5 {
                    let z = center.y + (Float(col)-2)*d.y/6
                    result.append(Instance([wallX-sign*0.11,y,z],[0.12,1.15,1.36],[0.075,0.15,0.18],material: 4))
                }
            }
            result.append(Instance([wallX-sign*0.11,1.15,center.y],[0.22,1.9,1.7],[0.12,0.10,0.09]))
        }
        for z in [-35,-19,-3,12] {
            for sign: Float in [-1,1] {
                result.append(Instance([sign*8.2,2,Float(z)],[0.11,4.0,0.11],[0.13,0.14,0.15]))
                result.append(Instance([sign*7.93,4,Float(z)],[0.64,0.11,0.2],[0.72,0.58,0.36],material: 5))
            }
        }
        return (result, frontageIndices)
    }

    // Shared only with the bounded offscreen reference for this fixed lab car.
    // Slot ordering is not a general dynamic-entity identity contract.
    package static func rigidFixtureVertices() -> [StreetRigidFixtureVertex] {
        box().map { StreetRigidFixtureVertex(point:$0.point,normal:$0.normal,texcoord:$0.texcoord) }
    }
    package static func rigidFixtureCarParts(_ s: SceneSnapshot) -> [StreetRigidFixturePart]? {
        guard s.car.position.x.isFinite,s.car.position.y.isFinite,s.car.heading.isFinite,
              abs(s.car.position.x)<=1024,abs(s.car.position.y)<=1024,abs(s.car.heading)<=10_000 else { return nil }
        let parts=actors(s)
        guard parts.count == StreetRigidFixture.partCount + (s.driving ? 0 : 4) else { return nil }
        return parts.prefix(StreetRigidFixture.partCount).map {
            StreetRigidFixturePart(originHeading:$0.originHeading,scaleMaterial:$0.scaleMaterial,color:$0.color)
        }
    }

    private static func actors(_ s: SceneSnapshot) -> [Instance] {
        var a: [Instance] = []
        func add(_ local: SIMD3<Float>, _ size: SIMD3<Float>, _ c: SIMD3<Float>, _ material: Float = 0) {
            let p = s.car
            let sn = sin(-p.heading), cs = cos(-p.heading)
            let world = SIMD3(p.position.x+cs*local.x-sn*local.z,local.y,p.position.y+sn*local.x+cs*local.z)
            a.append(Instance(world, size, c, material: material, heading: -p.heading,
                              surface: material == 3 ? .vehicleBody : .legacy))
        }
        add([0,0.58,0],[1.81,0.58,4.27],[0.125,0.21,0.24],3)
        add([0,1.05,0.28],[1.57,0.53,2.16],[0.062,0.11,0.14],4)
        add([0,1.34,0.30],[1.56,0.08,1.72],[0.125,0.21,0.24],3)
        for x: Float in [-0.84,0.84] {
            for z: Float in [-1.37,1.38] {
                add([x,0.31,z],[0.27,0.63,0.63],[0.054,0.056,0.057])
            }
        }
        for x: Float in [-0.65,0.65] {
            add([x,0.64,-2.14],[0.37,0.15,0.05],[0.91,0.82,0.55],5)
            add([x,0.64,2.14],[0.37,0.15,0.05],[0.54,0.08,0.05],5)
        }
        if !s.driving {
            let p = s.player.position
            a.append(Instance([p.x,1.13,p.y],[0.55,0.76,0.34],[0.37,0.29,0.20],heading: -s.player.heading))
            a.append(Instance([p.x,1.67,p.y],[0.24,0.29,0.24],[0.54,0.37,0.29]))
            for x: Float in [-0.15,0.15] {
                a.append(Instance([p.x+x,0.41,p.y],[0.22,0.82,0.23],[0.16,0.20,0.22]))
            }
        }
        return a
    }
}
