import AegisCore
import Foundation
import Metal
import simd

private typealias SnapshotVertex = SkinDeformationPass.Vertex

private struct SnapshotMaterialPipelineKey: Hashable {
    let kind: SceneMesh.MaterialVariantV1
    enum Response {
        case standard, skin, glazing, receiver, complexion, complexionReceiver
        case eye, eyeReceiver, fiber, fiberReceiver
    }
    let response: Response
    let tangentInput: Bool
    let blendsVertices: Bool
    let filteredRibbon: Bool
}

/// A bounded opaque Metal renderer that consumes game-owned scene snapshots.
/// One call renders one selected view to its caller-owned target.
/// Meshes and their material textures are resolved and retained by this renderer.
/// Calls to `encode` belong on one render thread. Create a frame for each command
/// buffer, then submit or abandon it when encoding is finished. Submitted frames
/// retain their transform slots until Metal completes the command buffer.
public final class SceneSnapshotRenderer {
    public let device: any MTLDevice
    private let portraitResolve: (any MTLRenderPipelineState)?
    public let queue: any MTLCommandQueue
    /// Setup requests and successful pipeline creations for this fixed output format.
    public let materialPipelineStatistics: SceneMeshPipelineStatistics
    public let colorPixelFormat: MTLPixelFormat
    /// The selected shader-library path, or nil when the renderer has no meshes.
    public let shaderLibrarySelection: SceneSnapshotShaderLibrarySelection?
    /// Planned geometry, texture-mip, optional skin, shadow and three-frame transform bytes.
    /// Driver metadata and pipeline-state allocations are not included.
    public let logicalResourceByteCount: Int

    static let framesInFlight = 3
    private static let whitePixel: [UInt8] = [255, 255, 255, 255]
    private static let flatNormalPixel: [UInt8] = [128, 128, 255, 255]

    private struct MaterialResources {
        let tint: SIMD4<Float>
        let eye: Bool
        let portrait: Bool
        let response: SnapshotMaterialPipelineKey.Response
        let factors: SceneMesh.MetallicRoughness?
        let mapped: Bool
        let pipeline: any MTLRenderPipelineState
        let receiver: (any MTLRenderPipelineState)?
        let baseColor: (any MTLTexture)?
        let metallicRoughness: (any MTLTexture)?
        let normalMap: (any MTLTexture)?
        let hasNormalMap: Bool
        let normalScale: Float
        let emissiveFactor: SIMD3<Float>
        let clearcoat: SIMD2<Float>
    }

    private struct MeshResources {
        let vertices: any MTLBuffer
        let vertexTarget: SceneRenderIdentifier?
        let indices: any MTLBuffer
        let tangents: (any MTLBuffer)?
        let materials: [SceneMesh.MaterialHandle: MaterialResources]
        let submeshes: [SceneMesh.Submesh]
        let hasTangents: Bool
        let surface: SceneRenderMesh.Surface
        let fiberMask: (any MTLTexture)?
        let filteredRibbon: Bool
        var isShell: Bool {
            if case .glazing = surface { return true }
            return false
        }
    }

    private var hysteresisView: SceneRenderIdentifier?
    private var previousLOD: [SceneLODHistoryKey: SceneRenderIdentifier] = [:]

    /// Opt one view into V1 LOD hysteresis on the render thread. Coarser levels
    /// require 10% headroom. Call again after a camera cut or pass nil to disable.
    /// History tracks the last successfully encoded selection, not presentation.
    public func setLODHistoryView(_ view: SceneRenderIdentifier?) {
        hysteresisView = view
        previousLOD.removeAll()
    }

    private let budget: SceneSnapshotRendererBudget
    fileprivate let residencyLease: ResourceResidencyLease?
    private let meshes: [SceneRenderIdentifier: MeshResources]
    private let skin: SceneSnapshotSkin?
    private let skinParts: [SceneRenderIdentifier: SceneSnapshotSkin]
    private let portraitPlayer: PortraitPlayer?
    private let skinShadow: SceneSnapshotSkinShadowPass?
    private let motion: SceneSnapshotMotion?
    private let continuousBlendSources: Set<SceneRenderIdentifier>
    private let blendSources: Set<SceneRenderIdentifier>
    private let meshIdentifiers: Set<SceneRenderIdentifier>
    private let submeshCounts: [SceneRenderIdentifier: Int]
    private let meshTriangleCounts: [SceneRenderIdentifier: Int]
    private let meshBoundingRadii: [SceneRenderIdentifier: Double]
    private let lodGroups: [SceneRenderIdentifier: SceneSnapshotLODGroupConfiguration]
    private let glassPipeline: SceneRainPipeline?
    private let rainPipeline: SceneRainPipeline?
    private let depthState: any MTLDepthStencilState
    private let ribbonDepth: (any MTLDepthStencilState)?
    private let materialTextureSampler: (any MTLSamplerState)?
    private let frameBuffers: [any MTLBuffer]
    private let frameSlotPool: SceneSnapshotFrameSlotPool
    fileprivate let frameIdentity = SceneSnapshotRendererIdentity()

    /// Builds immutable mesh resources and optional game-authored levels. Every LOD level
    /// must refer to a mesh in `meshes`, so all levels count against the same renderer budgets.
    /// Pass `shaderLibraryBundle` with `.bundledWithSourceFallback` to opt into a
    /// consumer-owned `Geometry/Precompiled` resource pair. Source fallback remains in AegisMetal.
    public convenience init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
                            color: MTLPixelFormat, meshes: [SceneRenderMesh],
                            budget: SceneSnapshotRendererBudget = .standard,
                            lodGroups: [SceneRenderLODGroup] = [],
                            shaderLibraryMode: SceneSnapshotShaderLibraryMode = .source,
                            shaderLibraryBundle: Bundle? = nil) throws {
        try self.init(device: device, color: color, meshes: meshes, budget: budget, lodGroups: lodGroups,
                      shaderLibraryMode: shaderLibraryMode, shaderLibraryBundle: shaderLibraryBundle,
                      sharedBudget: nil)
    }

    /// Reserve planned renderer resources in a caller-owned shared ledger before
    /// allocating GPU objects. Each frame keeps that lease until it is abandoned or
    /// its Metal command retires. Driver and pipeline overhead are not included.
    public convenience init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
                            color: MTLPixelFormat, meshes: [SceneRenderMesh],
                            budget: SceneSnapshotRendererBudget = .standard,
                            lodGroups: [SceneRenderLODGroup] = [],
                            shaderLibraryMode: SceneSnapshotShaderLibraryMode = .source,
                            shaderLibraryBundle: Bundle? = nil,
                            sharedBudget: ResourceResidencyBudget?) throws {
        try self.init(device: device, color: color, meshes: meshes, budget: budget, lodGroups: lodGroups,
                      shaderLibraryMode: shaderLibraryMode, shaderLibraryBundle: shaderLibraryBundle,
                      sharedBudget: sharedBudget, requireArtifact: false)
    }

    /// Source-only sRGB scene with the optional 2x linear-light reduction
    /// used by portraits. Check canResolvePortrait before allocating the
    /// larger targets. Use the ordinary initializer for a direct fallback.
    public convenience init(device: any MTLDevice, spatialResolveMeshes meshes: [SceneRenderMesh],
                            budget: SceneSnapshotRendererBudget, sharedBudget: ResourceResidencyBudget? = nil) throws {
        try self.init(device: device, color: .bgra8Unorm_srgb, meshes: meshes, budget: budget,
                      sharedBudget: sharedBudget, requireArtifact: false, spatialResolve: true)
    }

    /// Opt into a single animated mesh alongside static geometry. The binding supplies
    /// the mesh and its topology. Use a pose-bearing encode for the selected view.
    /// This path compiles shader source and admits at most 4096 vertices and 256 joints.
    public convenience init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
                            color: MTLPixelFormat, staticMeshes: [SceneRenderMesh],
                            skinIdentifier: SceneRenderIdentifier, skin: SkinBinding,
                            deformation: StreetMeshSkin.Deformation = .linear,
                            budget: SceneSnapshotRendererBudget = .standard,
                            sharedBudget: ResourceResidencyBudget? = nil) throws {
        try self.init(device: device, color: color, staticMeshes: staticMeshes, skinIdentifier: skinIdentifier,
                      skin: skin, deformation: deformation, skinShadow: nil, budget: budget, sharedBudget: sharedBudget)
    }

    /// Opt into one posed directional caster. Only other standard metallic-roughness
    /// surfaces receive its shadow. Without an explicit sun the original pipelines run.
    public convenience init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
                            color: MTLPixelFormat, staticMeshes: [SceneRenderMesh],
                            skinIdentifier: SceneRenderIdentifier, skin: SkinBinding,
                            deformation: StreetMeshSkin.Deformation = .linear,
                            skinShadow: SceneSnapshotSkinShadow?,
                            budget: SceneSnapshotRendererBudget = .standard,
                            sharedBudget: ResourceResidencyBudget? = nil,
                            skinLimits: SceneSnapshotSkinLimits = .lab) throws {
        guard staticMeshes.count < budget.maximumMeshes,
              !staticMeshes.contains(where: { $0.vertexTarget == skinIdentifier }) else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        let mesh = SceneRenderMesh(identifier: skinIdentifier, mesh: skin.mesh)
        try self.init(device: device, color: color, meshes: staticMeshes + [mesh], budget: budget,
                      sharedBudget: sharedBudget, requireArtifact: false,
                      animation: (skinIdentifier, skin, deformation), shadow: skinShadow,
                      skinLimits: skinLimits)
    }

    /// Only the source-backed, serial multipart path may request these surfaces.
    public enum PortraitMaterial {
        case complexion(SkinDiffuseProfile)
        case eye
        case fiber
    }

    /// One pose across bounded, independently indexed parts. Serial direct draws
    /// only. Keep the single-mesh temporal history and shadow contracts separate.
    public convenience init(device: any MTLDevice, color: MTLPixelFormat,
                             staticMeshes: [SceneRenderMesh],
                             parts: [(SceneRenderIdentifier, SkinBinding)],
                             portrait: [SceneRenderIdentifier: PortraitMaterial] = [:],
                             skinShadow: SceneSnapshotSkinShadow? = nil,
                             budget: SceneSnapshotRendererBudget,
                             sharedBudget: ResourceResidencyBudget? = nil) throws {
        try self.init(device: device, color: color, staticMeshes: staticMeshes, parts: parts,
                      portrait: portrait, rig: nil, skinShadow: skinShadow, budget: budget, sharedBudget: sharedBudget)
    }

    /// Opt-in performance binding. The caller selects anatomical regions and
    /// supplies the validated fine-geometry policy when the source needs it.
    public convenience init(device: any MTLDevice, color: MTLPixelFormat,
                             staticMeshes: [SceneRenderMesh],
                             parts: [(SceneRenderIdentifier, SkinBinding)],
                             portrait: [SceneRenderIdentifier: PortraitMaterial], rig fit: PortraitRig?,
                             skinShadow: SceneSnapshotSkinShadow? = nil,
                             budget: SceneSnapshotRendererBudget,
                             sharedBudget: ResourceResidencyBudget? = nil) throws {
        try self.init(device: device, color: color, staticMeshes: staticMeshes, parts: parts,
                      portrait: portrait, rig: fit, filteredRibbons: [], skinShadow: skinShadow,
                      budget: budget, sharedBudget: sharedBudget)
    }

    // The colour vertex shader reads the other side with index ^ 1.
    // Admit only contiguous pairs forming complete, non-overlapping strips.
    private static func supportsRibbonCoverage(_ mesh: SceneMesh, material: PortraitMaterial?,
                                               region: PortraitRig.Region?) -> Bool {
        guard mesh.materials.count == 1, mesh.submeshes.count == 1,
              let source = mesh.materials.first, source.resolvedMetallicRoughness?.metallic == 0,
              mesh.indices.count.isMultiple(of: 6), mesh.vertices.count.isMultiple(of: 2) else { return false }
        switch material {
        case .fiber:
            guard region == nil || region == .eyelashes || region == .browAndLashes,
                  let tile = source.baseColor, tile.width <= 4, tile.height <= 4, tile.rgba[3] == 255,
                  tile.rgba.indices.allSatisfy({ tile.rgba[$0] == tile.rgba[$0 % 4] }) else { return false }
        case nil:
            guard region == nil, source.variantV1 == .metallicRoughness else { return false }
        default: return false
        }
        var next = 0
        for i in stride(from: 0, to: mesh.indices.count, by: 6) {
            let a = Int(mesh.indices[i])
            // Start a fresh quad or share the last cross-section.
            guard a == next || a == next - 2,
                  Int(mesh.indices[i+1]) == a+1, Int(mesh.indices[i+2]) == a+2,
                  Int(mesh.indices[i+3]) == a+2, Int(mesh.indices[i+4]) == a+1,
                  Int(mesh.indices[i+5]) == a+3
            else { return false }
            next = a + 4
        }
        return next == mesh.vertices.count
    }

    /// Opt into fractional colour coverage for paired, solid-pigment strips.
    /// Draw them over opaque depth without replacing it. Shadows keep the
    /// original mesh. Use the serial BGRA sRGB path with glazing disabled.
    public convenience init(device: any MTLDevice, color: MTLPixelFormat,
                             staticMeshes: [SceneRenderMesh],
                             parts: [(SceneRenderIdentifier, SkinBinding)],
                             portrait: [SceneRenderIdentifier: PortraitMaterial], rig fit: PortraitRig?,
                             filteredRibbons: Set<SceneRenderIdentifier>,
                             skinShadow: SceneSnapshotSkinShadow? = nil,
                             budget: SceneSnapshotRendererBudget,
                             sharedBudget: ResourceResidencyBudget? = nil) throws {
        guard (1...24).contains(parts.count), parts.count <= budget.maximumInstances,
              staticMeshes.count <= budget.maximumMeshes - parts.count,
              parts.reduce(0, { $0 + $1.1.mesh.submeshes.count }) <= budget.maximumDrawCalls,
              let rig = parts.first?.1.skeleton, rig.joints.count <= 256,
              parts.allSatisfy({ $0.1.skeleton.id == rig.id && $0.1.skeleton.joints == rig.joints }),
              staticMeshes.allSatisfy({ $0.vertexTarget == nil })
        else { throw SceneSnapshotRendererError.invalidBudget }
        guard filteredRibbons.count <= parts.count,
              filteredRibbons.isEmpty || (color == .bgra8Unorm_srgb && !budget.allowsGlazing) else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        for id in filteredRibbons {
            guard let part = parts.first(where: { $0.0 == id }),
                  Self.supportsRibbonCoverage(part.1.mesh, material: portrait[id], region: fit?.regions[id])
            else { throw SceneSnapshotRendererError.invalidBudget }
        }
        guard portrait.count <= parts.count, portrait.keys.allSatisfy({ id in
            parts.contains { $0.0 == id }
        }) else { throw SceneSnapshotRendererError.invalidBudget }
        if let fit {
            guard fit.regions.allSatisfy({ $0.value.accepts(portrait[$0.key]) }),
                  parts.allSatisfy({ id, part in
                      fit.regions[id] == nil || part.mesh.vertices.allSatisfy { $0.tangent == nil }
                  })
            else { throw SceneSnapshotRendererError.invalidBudget }
        }
        let meshes = try parts.map { id, binding in
            var mesh = SceneRenderMesh(identifier: id, mesh: binding.mesh)
            if let finish = portrait[id] {
                guard binding.mesh.materials.count == 1, binding.mesh.submeshes.count == 1,
                      let material = binding.mesh.materials.first,
                      material.variantV1 == .metallicRoughnessTextured,
                      material.resolvedMetallicRoughness?.metallic == 0
                else { throw SceneSnapshotRendererError.invalidBudget }
                if case .complexion(let profile) = finish {
                    guard profile.material == material.handle else { throw SceneSnapshotRendererError.invalidBudget }
                    mesh.surface = .skin(profile)
                }
            }
            return mesh
        }
        try self.init(device: device, color: color, meshes: staticMeshes + meshes, budget: budget,
                      sharedBudget: sharedBudget, requireArtifact: false, shadow: skinShadow, parts: parts,
                      portrait: portrait, fit: fit, filteredRibbons: filteredRibbons)
        if fit != nil { try applyPortrait(.neutral) }
    }

    /// For packaged scenes. A nonempty scene requires the verified Metal library.
    /// Missing or invalid artifacts fail setup without compiling shader source.
    public convenience init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
                            color: MTLPixelFormat, meshes: [SceneRenderMesh],
                            budget: SceneSnapshotRendererBudget = .standard,
                            lodGroups: [SceneRenderLODGroup] = [],
                            requiredShaderLibraryBundle: Bundle,
                            sharedBudget: ResourceResidencyBudget? = nil) throws {
        try self.init(device: device, color: color, meshes: meshes, budget: budget, lodGroups: lodGroups,
                      shaderLibraryMode: .bundledWithSourceFallback, shaderLibraryBundle: requiredShaderLibraryBundle,
                      sharedBudget: sharedBudget, requireArtifact: true)
    }

    /// A serial session can reuse its queue across fully drained renderer instances.
    package convenience init(queue: any MTLCommandQueue, color: MTLPixelFormat,
                             meshes: [SceneRenderMesh], budget: SceneSnapshotRendererBudget = .standard,
                             sharedBudget: ResourceResidencyBudget) throws {
        try self.init(device: queue.device, color: color, meshes: meshes, budget: budget,
                      sharedBudget: sharedBudget, requireArtifact: false, sessionQueue: queue)
    }

    private init(device: (any MTLDevice)?,
                color: MTLPixelFormat,
                meshes meshInputs: [SceneRenderMesh],
                budget: SceneSnapshotRendererBudget = .standard,
                lodGroups lodGroupInputs: [SceneRenderLODGroup] = [],
                shaderLibraryMode: SceneSnapshotShaderLibraryMode = .source,
                shaderLibraryBundle: Bundle? = nil,
                sharedBudget: ResourceResidencyBudget?, requireArtifact: Bool,
                animation: (SceneRenderIdentifier, SkinBinding, StreetMeshSkin.Deformation)? = nil,
                shadow: SceneSnapshotSkinShadow? = nil,
                parts: [(SceneRenderIdentifier, SkinBinding)] = [],
                portrait: [SceneRenderIdentifier: PortraitMaterial] = [:],
                fit: PortraitRig? = nil,
                filteredRibbons: Set<SceneRenderIdentifier> = [],
                sessionQueue: (any MTLCommandQueue)? = nil,
                spatialResolve: Bool = false,
                skinLimits: SceneSnapshotSkinLimits = .lab) throws {
        guard let device else { throw SceneSnapshotRendererError.unavailable }
        guard !budget.chargesUploadStaging || sharedBudget != nil,
              [.bgra8Unorm_srgb, .rgba8Unorm_srgb, .rgba16Float].contains(color),
              MemoryLayout<SnapshotVertex>.stride == 48,
              MemoryLayout<SceneSnapshotInstanceUniform>.stride == 48 else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        guard meshInputs.count <= budget.maximumMeshes else {
            throw SceneSnapshotRendererError.tooManyMeshes(actual: meshInputs.count, limit: budget.maximumMeshes)
        }

        var identifiers = Set<SceneRenderIdentifier>()
        identifiers.reserveCapacity(meshInputs.count)
        var meshBounds: [SceneRenderIdentifier: Double] = [:]
        meshBounds.reserveCapacity(meshInputs.count)
        for input in meshInputs where !identifiers.insert(input.identifier).inserted {
            throw SceneSnapshotRendererError.duplicateMeshIdentifier(input.identifier.rawValue)
        }
        var shellCount = 0
        for input in meshInputs {
            switch input.surface {
            case .standard: break
            case .skin, .skinSet:
                let profiles = input.surface.skinProfiles
                guard (1...8).contains(profiles.count), Set(profiles.map(\.material)).count == profiles.count,
                      profiles.allSatisfy({ profile in
                          input.mesh.materials.contains(where: {
                              $0.handle == profile.material && $0.variantV1 == .metallicRoughnessTextured &&
                                  $0.resolvedMetallicRoughness?.metallic == 0
                          })
                      }) else { throw SceneSnapshotRendererError.invalidBudget }
            case .glazing(let absorption):
                guard shellCount < budget.maximumGlazingShells, budget.allowsGlazing, (0...1).contains(absorption),
                      input.mesh.submeshes.count == 1, input.mesh.materials.count == 1,
                      input.mesh.materials[0].variantV1 == .metallicRoughness
                else { throw SceneSnapshotRendererError.invalidBudget }
                shellCount += 1
            }
            meshBounds[input.identifier] = Self.conservativeBoundingRadiusMeters(input.mesh)
        }
        // Capture the unexpanded radii. A target may itself start a new
        // segment, but one draw only reads the two adjacent vertex buffers.
        let radii = meshBounds
        let table = meshInputs.contains { $0.vertexTarget != nil }
            ? Dictionary(uniqueKeysWithValues: meshInputs.map { ($0.identifier, $0) }) : [:]
        var sources = Set<SceneRenderIdentifier>()
        for input in meshInputs {
            guard let id = input.vertexTarget else { continue }
            guard let target = table[id] else { throw SceneSnapshotRendererError.unresolvedMesh(id.rawValue) }
            guard id != input.identifier, case .standard = input.surface, case .standard = target.surface,
                  !input.mesh.hasNormalMap, !target.mesh.hasNormalMap,
                  input.mesh.indices == target.mesh.indices, input.mesh.submeshes == target.mesh.submeshes,
                  input.mesh.vertices.count == target.mesh.vertices.count,
                  zip(input.mesh.vertices, target.mesh.vertices).allSatisfy({ $0.uv == $1.uv })
            else { throw SceneSnapshotRendererError.invalidPose }
            sources.insert(input.identifier)
            meshBounds[input.identifier] = max(radii[input.identifier]!, radii[id]!)
        }
        blendSources = sources
        let resolvedLODGroups = try SceneSnapshotLODGroupConfiguration.resolve(
            lodGroupInputs, meshBounds: meshBounds
        )

        for group in lodGroupInputs where group.levels.contains(where: { sources.contains($0.meshIdentifier) }) {
            throw SceneSnapshotRendererError.invalidLODConfiguration
        }

        let shadowTextures = shadow == nil ? 0 : 1
        let atlasTextures = (fit?.atlas == nil ? 0 : 2) + (fit?.creases == nil ? 0 : 1)
        let textures = Self.textureObjectCount(meshInputs).map { $0 + shadowTextures + atlasTextures } ?? Int.max
        guard textures <= budget.maximumTextures else {
            throw SceneSnapshotRendererError.tooManyTextures(actual: textures, limit: budget.maximumTextures)
        }
        let upload = try Self.admittedUpload(meshInputs, budget: budget)
        let portraitBytes = (fit?.atlas?.mipByteCount ?? 0) + (fit?.creases?.mipByteCount ?? 0)
        let plannedBytes = upload.resident + shadowTextures * SceneSnapshotSkinShadow.logicalTextureBytes
            + portraitBytes
        guard plannedBytes <= budget.maximumResourceBytes else {
            throw SceneSnapshotRendererError.resourceBudgetExceeded(required: plannedBytes,
                                                                    limit: budget.maximumResourceBytes)
        }
        let frameBufferBytes = budget.maximumInstances * MemoryLayout<SceneSnapshotInstanceUniform>.stride
        guard frameBufferBytes <= device.maxBufferLength else {
            throw SceneSnapshotRendererError.resourceBudgetExceeded(required: plannedBytes,
                                                                    limit: budget.maximumResourceBytes)
        }

        // Texture equality may touch every byte. Compare only after
        // admission, before acquiring a lease or allocating GPU buffers.
        var correctives = [SceneRenderIdentifier: PoseCorrectives]()
        if let fit {
            // A contour or corrective can temporarily enlarge a tiny
            // triangle. Restoration must also work at its original scale.
            for (id, binding) in parts {
                guard let region = fit.regions[id], region.shape == nil else { continue }
                let mesh = binding.mesh
                guard SceneMesh(vertices: mesh.vertices, indices: mesh.indices, materials: mesh.materials,
                                submeshes: mesh.submeshes, trianglePolicy: fit.trianglePolicy) != nil
                else { throw SceneSnapshotRendererError.invalidPose }
            }
            for (id, visibility) in fit.skinVisibility {
                guard let part = parts.first(where: { $0.0 == id }), visibility.matches(part.1.mesh)
                else { throw SceneSnapshotRendererError.invalidPose }
            }
            for (id, chart) in fit.groom {
                guard let part = parts.first(where: { $0.0 == id }), chart.matches(part.1.mesh)
                else { throw SceneSnapshotRendererError.invalidPose }
            }
            for (id, program) in fit.correctives {
                guard let part = parts.first(where: { $0.0 == id }),
                      let bound = program.bound(to: part.1) else { throw SceneSnapshotRendererError.invalidPose }
                correctives[id] = bound
            }
        }
        let lease: ResourceResidencyLease?
        let staging: ResourceResidencyLease?
        if let sharedBudget, plannedBytes > 0 {
            let resident = ResourceResidencyEstimate(logicalByteCount: plannedBytes, estimatedByteCount: plannedBytes)!
            // Portrait uploads run before mesh packing. Count their full chains,
            // including copied level zero (associated pigment or packed relief).
            let portraitScratch = portraitBytes == 0 ? 0 : portraitBytes + MaterialMipChain.reductionTableBytes
            let scratch = max(upload.staging, portraitScratch)
            if budget.chargesUploadStaging, scratch > 0 {
                let estimate = ResourceResidencyEstimate(logicalByteCount: 0, estimatedByteCount: scratch)!
                let reservations = try sharedBudget.admitBatch([
                    .init(resident, to: .resident), .init(estimate, to: .staging)
                ])
                lease = reservations[0]
                staging = reservations[1]
            } else {
                lease = try sharedBudget.admit(resident, to: .resident)
                staging = nil
            }
        } else {
            lease = nil
            staging = nil
        }
        // The synchronous uploads below must finish, including all failure
        // paths, before the temporary charge can retire.
        defer { withExtendedLifetime(staging) {} }
        guard let queue = sessionQueue ?? device.makeCommandQueue() else { throw SceneSnapshotRendererError.unavailable }
        self.device = device
        self.queue = queue
        self.residencyLease = lease
        colorPixelFormat = color
        self.budget = budget
        lodGroups = resolvedLODGroups
        if let (id, binding, deformation) = animation {
            skin = try SceneSnapshotSkin(identifier: id, binding: binding, deformation: deformation, queue: queue,
                budgetBytes: budget.maximumResourceBytes - plannedBytes, ledger: sharedBudget, limits: skinLimits)
        } else {
            skin = nil
        }
        var streams = [SceneRenderIdentifier: SceneSnapshotSkin]()
        var total = plannedBytes + (skin?.logicalBytes ?? 0)
        for (id, binding) in parts {
            let stream = try SceneSnapshotSkin(identifier: id, binding: binding,
                deformation: fit?.deformation ?? .linear, queue: queue,
                budgetBytes: budget.maximumResourceBytes - total, ledger: sharedBudget)
            streams[id] = stream
            total += stream.logicalBytes
        }
        skinParts = streams
        if let fit {
            var pigment, detail, creases: (any MTLTexture)?
            if let atlas = fit.atlas {
                pigment = try Self.uploadTexture(device: device, width: atlas.edge, height: atlas.edge,
                    rgba: atlas.pigment, format: .rgba8Unorm_srgb, mipmapped: true,
                    portrait: atlas, label: "Portrait / pigment")
                let normal = atlas.normalRoughness
                detail = try Self.uploadTexture(device: device, width: normal.width, height: normal.height,
                    rgba: atlas.packedDetail, format: .rgba8Unorm, mipmapped: true, label: "Portrait / relief")
            }
            if let masks = fit.creases?.masks {
                creases = try Self.uploadTexture(device: device, width: masks.width, height: masks.height,
                    rgba: masks.rgba, format: .rgba8Unorm, mipmapped: true, label: "Portrait / crease depths")
            }
            portraitPlayer = PortraitPlayer(rig: fit, parts: parts, correctives: correctives,
                                              pigment: pigment, detail: detail, creases: creases)
        } else {
            portraitPlayer = nil
        }
        logicalResourceByteCount = total
        // Material equality can visit texture bytes. Bound that work by admission first.
        continuousBlendSources = sources.filter { id in
            guard let input = table[id], let next = input.vertexTarget, let target = table[next] else { return false }
            return input.mesh.materials == target.mesh.materials
        }

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        self.depthState = depthState
        if filteredRibbons.isEmpty {
            ribbonDepth = nil
        } else {
            depthDescriptor.isDepthWriteEnabled = false
            guard let state = device.makeDepthStencilState(descriptor: depthDescriptor) else {
                throw SceneSnapshotRendererError.resourceAllocation
            }
            ribbonDepth = state
        }
        let needsMaterialTextureSampler = meshInputs.contains { mesh in
            mesh.mesh.materials.contains { material in
                material.baseColor != nil || material.metallicRoughnessMap != nil || material.normalMap != nil
            }
        }
        let materialTextureSampler: (any MTLSamplerState)?
        if needsMaterialTextureSampler {
            guard let sampler = device.makeSamplerState(
                descriptor: SceneSnapshotMaterialTexturePolicyV1.samplerDescriptor()
            ) else {
                throw SceneSnapshotRendererError.resourceAllocation
            }
            materialTextureSampler = sampler
        } else {
            materialTextureSampler = nil
        }
        self.materialTextureSampler = materialTextureSampler

        let library: (any MTLLibrary)?
        if meshInputs.isEmpty && budget.maximumRainStreaks == 0 && !budget.allowsGlazing {
            library = nil
            shaderLibrarySelection = nil
        } else if spatialResolve || !portrait.isEmpty || !filteredRibbons.isEmpty {
            // These extra fragments are private to the lab. Keep the precompiled
            // snapshot ABI and all other source selections unchanged.
            guard !requireArtifact, shaderLibraryMode == .source else {
                throw SceneSnapshotRendererError.invalidBudget
            }
            let street = try MetalShaderResources.Source.street.load()
            let extensionSource = try MetalShaderResources.Source.portrait.load()
            library = try device.makeLibrary(
                source: street + "\n#define AEGIS_PORTRAIT_WITH_STREET 1\n" + extensionSource, options: nil)
            shaderLibrarySelection = .source
        } else {
            do {
                let loadedLibrary = try SceneSnapshotShaderLibraryLoader.load(
                    device: device, shaderLibraryBundle: shaderLibraryBundle, mode: shaderLibraryMode,
                    requireArtifact: requireArtifact
                )
                library = loadedLibrary.library
                shaderLibrarySelection = loadedLibrary.selection
            } catch let missing as MetalShaderResources.Unavailable {
                throw missing
            } catch SceneSnapshotShaderLibraryError.sourceUnavailable where !requireArtifact {
                throw MetalShaderResources.InvalidSource()
            } catch {
                throw SceneSnapshotRendererError.resourceAllocation
            }
        }

        // A missing optional motion pipeline must leave direct rendering usable.
        motion = meshInputs.isEmpty ? nil : SceneSnapshotMotion(device: device, library: library, color: color)
        if spatialResolve || !portrait.isEmpty, color == .bgra8Unorm_srgb, let library,
           let vertex = library.makeFunction(name: "portrait_resolve_vertex"),
           let fragment = library.makeFunction(name: "portrait_resolve_fragment") {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = color
            // Supersampling is optional. Keep the direct portrait path
            // usable even if only the final reduction pipeline fails.
            portraitResolve = try? device.makeRenderPipelineState(descriptor: descriptor)
        } else {
            portraitResolve = nil
        }
        if let shadow, let library {
            let hasFibers = portrait.values.contains { if case .fiber = $0 { return true }; return false }
            skinShadow = try SceneSnapshotSkinShadowPass(device: device, library: library, coverage: shadow,
                                                        hasFibers: hasFibers)
        } else {
            skinShadow = nil
        }
        if budget.allowsGlazing, let library {
            glassPipeline = try SceneRainPipeline(device: device, library: library, format: color, glazing: true)
        } else {
            glassPipeline = nil
        }
        if budget.maximumRainStreaks > 0, let library {
            rainPipeline = try SceneRainPipeline(device: device, library: library, format: color)
        } else {
            rainPipeline = nil
        }
        var statistics = SceneMeshPipelineStatistics()
        var pipelines: [SnapshotMaterialPipelineKey: any MTLRenderPipelineState] = [:]
        func pipeline(_ key: SnapshotMaterialPipelineKey) throws -> any MTLRenderPipelineState {
            statistics.requests += 1
            if let cached = pipelines[key] { return cached }
            guard let library else { throw SceneSnapshotRendererError.resourceAllocation }
            let created = try Self.makePipeline(device: device, library: library, color: color, key: key)
            pipelines[key] = created
            statistics.creations += 1
            return created
        }
        var resourcesByIdentifier: [SceneRenderIdentifier: MeshResources] = [:]
        resourcesByIdentifier.reserveCapacity(meshInputs.count)

        let needsWhiteBase = meshInputs.contains { mesh in
            mesh.mesh.materials.contains { material in
                (material.metallicRoughnessMap != nil || material.normalMap != nil) && material.baseColor == nil
            }
        }
        let needsWhiteMetallicRoughness = meshInputs.contains { mesh in
            mesh.mesh.materials.contains { material in
                (material.metallicRoughnessMap != nil || material.normalMap != nil)
                    && material.metallicRoughnessMap == nil
            }
        }
        let needsFlatNormal = meshInputs.contains { mesh in
            mesh.mesh.materials.contains { material in
                (material.metallicRoughnessMap != nil || material.normalMap != nil) && material.normalMap == nil
            }
        }
        let whiteBase = needsWhiteBase
            ? try Self.uploadTexture(device: device, width: 1, height: 1, rgba: Self.whitePixel,
                                     format: .rgba8Unorm_srgb, mipmapped: false, label: "Scene / fallback base color")
            : nil
        let whiteMetallicRoughness = needsWhiteMetallicRoughness
            ? try Self.uploadTexture(device: device, width: 1, height: 1, rgba: Self.whitePixel,
                                     format: .rgba8Unorm, mipmapped: false,
                                     label: "Scene / fallback metallic roughness")
            : nil
        let flatNormal = needsFlatNormal
            ? try Self.uploadTexture(device: device, width: 1, height: 1, rgba: Self.flatNormalPixel,
                                     format: .rgba8Unorm, mipmapped: false, label: "Scene / fallback normal")
            : nil

        for meshInput in meshInputs {
            let mesh = meshInput.mesh
            let filtered = filteredRibbons.contains(meshInput.identifier)
            let visibility = fit?.skinVisibility[meshInput.identifier]
            let groom = fit?.groom[meshInput.identifier]
            let packedVertices = mesh.vertices.enumerated().map { index, vertex in
                // Only portrait_vertex consumes the extra bind lanes. Negative
                // point.w labels a hair triangle. The two metric coordinates
                // occupy normal.w and the otherwise skin-only visibility lane.
                let hair = groom?.samples[index]
                let edge = hair?.surface == .lock ? groom?.edges?[index] : nil
                // Tags -1 to -3 are regular comb charts. A smoothed lock
                // reuses the root-distance lane and extends its tag with
                // the first index. Both are exact, validated mesh indices.
                let tag = edge.map { -4 - Float($0.x) } ?? hair.map { -Float($0.surface.rawValue) } ?? 1
                let reference = edge.map { Float($0.y) } ?? fit?.rootDistance(meshInput.identifier, vertex) ?? 0
                let coverage = visibility?.bindCoverage(at: index) ?? 0
                return SnapshotVertex(point: SIMD4(vertex.position, tag),
                                      normal: SIMD4(vertex.normal, hair?.acrossMetres ?? 0),
                                      texcoord: [vertex.uv.x, vertex.uv.y,
                                                 reference,
                                                 hair?.alongMetres ?? coverage])
            }
            let vertexBytes = packedVertices.count * MemoryLayout<SnapshotVertex>.stride
            let indexBytes = mesh.indices.count * MemoryLayout<UInt16>.stride
            guard vertexBytes <= device.maxBufferLength, indexBytes <= device.maxBufferLength,
                  let vertexBuffer = device.makeBuffer(bytes: packedVertices, length: vertexBytes,
                                                       options: .storageModeShared) else {
                throw SceneSnapshotRendererError.resourceAllocation
            }
            vertexBuffer.label = "Scene / mesh \(meshInput.identifier.rawValue) vertices"
            let indexBuffer: (any MTLBuffer)? = mesh.indices.withUnsafeBytes { bytes in
                guard let baseAddress = bytes.baseAddress, bytes.count == indexBytes else { return nil }
                return device.makeBuffer(bytes: baseAddress, length: bytes.count, options: .storageModeShared)
            }
            guard let indexBuffer else { throw SceneSnapshotRendererError.resourceAllocation }
            indexBuffer.label = "Scene / mesh \(meshInput.identifier.rawValue) indices"

            let hasTangents = mesh.hasNormalMap
            let tangentBuffer: (any MTLBuffer)?
            if hasTangents {
                let tangents = mesh.vertices.compactMap(\.tangent)
                let tangentBytes = tangents.count * MemoryLayout<SIMD4<Float>>.stride
                guard tangents.count == mesh.vertices.count, tangentBytes <= device.maxBufferLength,
                      let buffer = device.makeBuffer(bytes: tangents, length: tangentBytes,
                                                     options: .storageModeShared) else {
                    throw SceneSnapshotRendererError.resourceAllocation
                }
                buffer.label = "Scene / mesh \(meshInput.identifier.rawValue) tangents"
                tangentBuffer = buffer
            } else {
                tangentBuffer = nil
            }

            var materialResources: [SceneMesh.MaterialHandle: MaterialResources] = [:]
            var fiberMask: (any MTLTexture)?
            materialResources.reserveCapacity(mesh.materials.count)
            for material in mesh.materials {
                let factors = material.resolvedMetallicRoughness
                let kind = material.variantV1
                let mapped = kind == .mapped
                let response: SnapshotMaterialPipelineKey.Response
                switch (portrait[meshInput.identifier], meshInput.surface) {
                case (.complexion, _): response = .complexion
                case (.fiber, _): response = .fiber
                case (.eye, _): response = .eye
                case (_, .skin), (_, .skinSet):
                    response = meshInput.surface.skinProfile(for: material.handle) == nil ? .standard : .skin
                case (_, .glazing): response = .glazing
                default: response = .standard
                }
                func key(_ mode: SnapshotMaterialPipelineKey.Response) -> SnapshotMaterialPipelineKey {
                    .init(kind: kind, response: mode, tangentInput: hasTangents,
                          blendsVertices: meshInput.vertexTarget != nil, filteredRibbon: filtered)
                }
                let standard = try pipeline(key(response))
                let receives = shadow != nil && meshInput.identifier != animation?.0
                    && streams[meshInput.identifier] == nil && response == .standard
                    && kind != .legacy && kind != .legacyTextured
                let receiver: (any MTLRenderPipelineState)?
                if shadow != nil && response == .complexion {
                    receiver = try pipeline(key(.complexionReceiver))
                } else if shadow != nil, fit?.regions[meshInput.identifier] != nil, response == .eye || response == .fiber {
                    receiver = try pipeline(key(response == .eye ? .eyeReceiver : .fiberReceiver))
                } else {
                    receiver = receives ? try pipeline(key(.receiver)) : nil
                }

                let baseTexture: (any MTLTexture)?
                if let image = material.baseColor {
                    baseTexture = try Self.uploadTexture(device: device, width: image.width, height: image.height,
                                                         rgba: image.rgba, format: .rgba8Unorm_srgb,
                                                         mipmapped: SceneSnapshotMaterialTexturePolicyV1
                                                            .usesMipChain(width: image.width, height: image.height),
                                                         cutout: response == .fiber,
                                                         label: "Scene / base color \(meshInput.identifier.rawValue)")
                } else {
                    baseTexture = mapped ? whiteBase : nil
                }
                if response == .fiber { fiberMask = baseTexture }
                let metallicRoughnessTexture: (any MTLTexture)?
                if let image = material.metallicRoughnessMap {
                    metallicRoughnessTexture = try Self.uploadTexture(
                        device: device, width: image.width, height: image.height, rgba: image.rgba,
                        format: .rgba8Unorm,
                        mipmapped: SceneSnapshotMaterialTexturePolicyV1
                            .usesMipChain(width: image.width, height: image.height),
                        label: "Scene / metallic roughness \(meshInput.identifier.rawValue)")
                } else {
                    metallicRoughnessTexture = mapped ? whiteMetallicRoughness : nil
                }
                let normalTexture: (any MTLTexture)?
                if let image = material.normalMap {
                    normalTexture = try Self.uploadTexture(
                        device: device, width: image.width, height: image.height, rgba: image.rgba,
                        format: .rgba8Unorm,
                        mipmapped: SceneSnapshotMaterialTexturePolicyV1
                            .usesMipChain(width: image.width, height: image.height),
                        label: "Scene / normal map \(meshInput.identifier.rawValue)")
                } else {
                    normalTexture = mapped ? flatNormal : nil
                }

                materialResources[material.handle] = MaterialResources(
                    tint: SIMD4(material.linearColor, 1), eye: response == .eye,
                    portrait: portrait[meshInput.identifier] != nil, response: response, factors: factors,
                    mapped: mapped, pipeline: standard, receiver: receiver, baseColor: baseTexture,
                    metallicRoughness: metallicRoughnessTexture, normalMap: normalTexture,
                    hasNormalMap: material.normalMap != nil, normalScale: material.normalScale,
                    emissiveFactor: material.emissiveFactor,
                    clearcoat: SIMD2(material.clearcoatFactor, material.clearcoatRoughnessFactor)
                )
            }

            resourcesByIdentifier[meshInput.identifier] = MeshResources(
                vertices: vertexBuffer, vertexTarget: meshInput.vertexTarget, indices: indexBuffer, tangents: tangentBuffer,
                materials: materialResources, submeshes: mesh.submeshes, hasTangents: hasTangents,
                surface: meshInput.surface, fiberMask: fiberMask, filteredRibbon: filtered
            )
        }

        let frameBuffers: [any MTLBuffer]
        if budget.maximumInstances == 0 || meshInputs.isEmpty {
            frameBuffers = []
        } else {
            var buffers: [any MTLBuffer] = []
            buffers.reserveCapacity(Self.framesInFlight)
            for index in 0..<Self.framesInFlight {
                guard let buffer = device.makeBuffer(length: frameBufferBytes, options: .storageModeShared) else {
                    throw SceneSnapshotRendererError.resourceAllocation
                }
                buffer.label = "Scene / frame transforms \(index)"
                buffers.append(buffer)
            }
            frameBuffers = buffers
        }
        self.materialPipelineStatistics = statistics
        self.meshes = resourcesByIdentifier
        meshIdentifiers = Set(resourcesByIdentifier.keys)
        submeshCounts = resourcesByIdentifier.mapValues { $0.submeshes.count }
        meshTriangleCounts = resourcesByIdentifier.mapValues { mesh in
            mesh.submeshes.reduce(0) { $0 + $1.indexRange.count / 3 }
        }
        meshBoundingRadii = meshBounds
        self.frameBuffers = frameBuffers
        frameSlotPool = SceneSnapshotFrameSlotPool(count: frameBuffers.count)
    }

    /// Begins a generic scene frame and its private command buffer. The frame owns
    /// submission: use its scoped encoder methods for additional work, then call
    /// `submit()` or `abandon()` before the frame is released.
    public func beginFrame() throws -> SceneSnapshotFrame {
        guard let command = queue.makeCommandBuffer(), command.retainedReferences else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        return SceneSnapshotFrame(command: command, renderer: self,
                                  slotPool: frameSlotPool, maximumSlots: frameBuffers.count,
                                  maximumRetainedObjects: Self.framesInFlight)
    }

    /// Spatial reduction only. Both filters operate on one stored sRGB frame.
    public enum PortraitResolveFilter: Sendable {
        /// Equal weights within each 2 × 2 source block.
        case box
        /// A short, positive Gaussian kernel across neighbouring blocks.
        /// Reduces crawling on fine silhouettes at the cost of some contrast.
        case gaussian
    }

    /// Availability of the optional portrait reduction pass. The caller
    /// owns both attachments and budgets this single extra fullscreen draw
    /// separately from the scene's geometry and shadow submissions.
    public var canResolvePortrait: Bool { portraitResolve != nil }

    /// Reduce a stored, double-size portrait into a caller-supplied sRGB
    /// target in linear light. Encode after the last character on that frame.
    /// Use separate, tracked 2D textures without views or heap aliasing.
    public func encodePortraitResolve(source: any MTLTexture, destination: any MTLTexture,
                                      frame: SceneSnapshotFrame) throws {
        try encodePortraitResolve(source: source, destination: destination, filter: .box, frame: frame)
    }

    /// As above, with an explicit filter. No previous colour, depth or motion
    /// is read. Choose the filter per shot, after all actors have been drawn.
    public func encodePortraitResolve(source: any MTLTexture, destination: any MTLTexture,
                                      filter: PortraitResolveFilter, frame: SceneSnapshotFrame) throws {
        _ = try frame.commandBuffer(for: self)
        guard let pipeline = portraitResolve else { throw SceneSnapshotRendererError.unavailable }
        let w = destination.width, h = destination.height
        guard (w <= 1280 && h <= 1792) || (w <= 1920 && h <= 1080),
              source.width == 2*w, source.height == 2*h,
              !source.isFramebufferOnly, source.usage.contains(.shaderRead),
              destination.usage.contains(.renderTarget) else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        for texture in [source,destination] {
            guard texture.device === device, texture.textureType == .type2D,
                  texture.pixelFormat == .bgra8Unorm_srgb, texture.mipmapLevelCount == 1,
                  texture.parent == nil, texture.buffer == nil, texture.heap == nil,
                  texture.hazardTrackingMode != .untracked, texture.storageMode != .memoryless,
                  !frame.isScheduledGraphTexture(texture)
            else { throw SceneSnapshotRendererError.invalidRenderTarget }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        try frame.withRenderCommandEncoder(descriptor: pass) { encoder in
            encoder.setRenderPipelineState(pipeline)
            var gaussian: UInt32 = filter == .gaussian ? 1 : 0
            encoder.setFragmentBytes(&gaussian, length: MemoryLayout<UInt32>.size, index: 0)
            encoder.setFragmentTexture(source, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    /// Builds an optional index for all layers and registered LODs. Nil leaves the ordinary
    /// scan available, including when a hidden instance cannot be resolved in this view.
    public func makeCameraIndex(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier)
        -> SceneSnapshotCameraIndex? {
        guard snapshot.instances.count <= budget.maximumInstances,
              let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }) else { return nil }
        return SceneSnapshotCameraIndex(snapshot: snapshot, view: view, renderer: frameIdentity,
                                        blendSources: blendSources, meshBoundingRadii: meshBoundingRadii, lodGroups: lodGroups)
    }

    /// Refits the previous camera index for the same ordered actor/mesh roster
    /// and local frame. Drop the old index only after this succeeds. A changed
    /// roster, origin or renderer uses makeCameraIndex or the normal scan.
    /// The immutable previous index remains safe for earlier frames.
    public func refitCameraIndex(_ previous: SceneSnapshotCameraIndex, snapshot: RenderSceneSnapshot,
                                 viewIdentifier: SceneRenderIdentifier) -> SceneSnapshotCameraIndex? {
        guard snapshot.instances.count <= budget.maximumInstances,
              let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }) else { return nil }
        return SceneSnapshotCameraIndex(snapshot: snapshot, view: view, renderer: frameIdentity,
                                        blendSources: blendSources, meshBoundingRadii: meshBoundingRadii,
                                        lodGroups: lodGroups, refitting: previous)
    }

    /// Encodes one view. Multiple views may use separate command buffers or separate encoders
    /// in one not-yet-committed command buffer; each view uses its own compatible target.
    /// A nil projected-error budget preserves full detail. Values from 0 through 64 pixels
    /// opt into the configured game-authored LOD groups. Camera-frustum culling is opt-in
    /// and uses conservative mesh bounds and local light ranges for this view only.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       layerMask: UInt64 = .max, pass: MTLRenderPassDescriptor,
                       frame: SceneSnapshotFrame,
                       maximumProjectedErrorPixels: Float? = nil,
                       cameraFrustumCullingEnabled: Bool = false) throws -> SceneSnapshotRenderStatistics {
        try encode(snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: layerMask,
                   pass: pass, frame: frame, maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                   cameraFrustumCullingEnabled: cameraFrustumCullingEnabled, cameraIndex: nil)
    }

    /// Supplying a matching index accelerates opt-in camera culling. Stale or foreign
    /// indices fall back to the complete scan. A disabled culling policy ignores the index.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       layerMask: UInt64 = .max, pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                       maximumProjectedErrorPixels: Float? = nil, cameraFrustumCullingEnabled: Bool = true,
                       cameraIndex: SceneSnapshotCameraIndex?) throws -> SceneSnapshotRenderStatistics {
        _ = try frame.commandBuffer(for: self)
        guard !frame.usesScheduledGraphTextures(in: pass) else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        return try encode(snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: layerMask,
                          pass: pass, frame: frame,
                          maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                          cameraFrustumCullingEnabled: cameraFrustumCullingEnabled,
                          cameraIndex: cameraIndex, graphTargets: nil)
    }

    /// A complete rest-shape replacement on the serial multipart path. Topology,
    /// material layout and skeleton are immutable. Eye masks use normalized UVs.
    /// Optional edits in the rest frame of a calibrated, chart-based
    /// portrait. Never infer identity from the transform of a posed frame.
    package struct PortraitAppearance {
        package enum Surface: UInt8 { case face = 1, eye, locks, ribbons, brows, neck }
        let surface: Surface
        let origin: SIMD4<Float>
        let proportions: SIMD4<Float>
        let detail: SIMD4<Float>
        let optics: SIMD4<Float>
        let groom: SIMD4<Float>
        let browDensity: Float
        let eyeFinish: Float

        package init?(surface: Surface, eyeMidpointCM: SIMD3<Float>, scale: SIMD3<Float>,
                      maturity: Float, weathering: Float, freckles: Float, pattern: Float,
                      creases: Float, silver: Float, iris: Float, lightness: Float,
                      irisPattern: Float, rim: Float,
                      hairline: (latitude: Float, fringe: Float, sweep: Float)? = nil,
                      complexion: Float = 1, browDensity: Float = 0, eyeFinish: Float = 0) {
            if let hairline, !(0.5...1.5).contains(hairline.latitude) { return nil }
            let edge = hairline ?? (latitude: 0, fringe: 0, sweep: 0)
            let values = [weathering, freckles, pattern, creases, silver, iris, lightness, irisPattern, rim,
                          edge.fringe, edge.sweep]
            guard eyeMidpointCM.indices.allSatisfy({ abs(eyeMidpointCM[$0]) <= 230 }),
                  scale.indices.allSatisfy({ (0.5...2).contains(scale[$0]) }),
                  (0...1).contains(maturity), (0...1).contains(complexion), (0...1).contains(browDensity),
                  (0...1).contains(eyeFinish), values.allSatisfy({ (-1...1).contains($0) })
            else { return nil }
            self.surface = surface
            origin = SIMD4(eyeMidpointCM, scale.x)
            proportions = [scale.y, scale.z, maturity, weathering]
            detail = [freckles, pattern, creases, silver]
            optics = [iris, lightness, irisPattern, rim]
            groom = [edge.latitude, edge.fringe, edge.sweep, complexion]
            self.browDensity = browDensity
            self.eyeFinish = eyeFinish
        }
    }

    package struct PartEdit {
        let vertices: [SceneMesh.Vertex]
        let gain: SIMD3<Float>
        let centers: SIMD4<Float>
        let radii: SIMD2<Float>
        let appearance: PortraitAppearance?
        let groomInfluences: [SkinBinding.Influences]?

        package init(vertices: [SceneMesh.Vertex], gain: SIMD3<Float> = .one,
                     centers: SIMD4<Float> = .zero, radii: SIMD2<Float> = .zero,
                     appearance: PortraitAppearance? = nil, groomInfluences: [SkinBinding.Influences]? = nil) {
            self.vertices = vertices
            self.gain = gain
            self.centers = centers
            self.radii = radii
            self.appearance = appearance
            self.groomInfluences = groomInfluences
        }
    }

    private struct Finish {
        let gain: SIMD3<Float>
        let centers: SIMD4<Float>
        let radii: SIMD2<Float>
        let appearance: PortraitAppearance?
    }
    private var finishes = [SceneRenderIdentifier: Finish]()

    package func editParts(_ replacements: [SceneRenderIdentifier: PartEdit]) throws {
        guard portraitPlayer == nil, !skinParts.isEmpty, replacements.count == skinParts.count else {
            throw SceneSnapshotRendererError.invalidPose
        }
        var pending = [(SceneSnapshotSkin, PartEdit, SIMD3<Float>)]()
        var next = [SceneRenderIdentifier: Finish]()
        for (id, skin) in skinParts {
            guard let edit = replacements[id],
                  edit.gain.indices.allSatisfy({ (0...16).contains(edit.gain[$0]) }),
                  edit.centers.indices.allSatisfy({ (0...1).contains(edit.centers[$0]) }),
                  edit.radii == .zero || (edit.radii.x >= 0 && edit.radii.y <= 1 &&
                      edit.radii.y - edit.radii.x >= 0.01 && meshes[id]?.materials.values.first?.eye == true)
            else { throw SceneSnapshotRendererError.invalidPose }
            if let value = edit.appearance {
                let response: SnapshotMaterialPipelineKey.Response
                switch value.surface {
                case .face, .neck: response = .complexion
                case .eye: response = .eye
                case .locks, .ribbons, .brows: response = .fiber
                }
                guard let materials = meshes[id]?.materials.values, !materials.isEmpty,
                      materials.allSatisfy({ $0.response == response }),
                      response != .eye || edit.radii != .zero else { throw SceneSnapshotRendererError.invalidPose }
            }
            if edit.groomInfluences != nil {
                guard let role = edit.appearance?.surface, role == .ribbons || role == .locks
                else { throw SceneSnapshotRendererError.invalidPose }
            }
            let extent = try skin.validateEdit(edit.vertices, influences: edit.groomInfluences)
            pending.append((skin, edit, extent))
            next[id] = Finish(gain: edit.gain, centers: edit.centers, radii: edit.radii, appearance: edit.appearance)
        }
        for (skin, edit, extent) in pending {
            skin.installEdit(edit.vertices, extent: extent, influences: edit.groomInfluences)
        }
        finishes = next
    }

    /// Update every fitted region as one transaction between frames. Busy
    /// buffers or a rejected triangle leave geometry and surface state intact.
    /// Supply bind-space corrections for the hair, clothing and exposed
    /// body only. Omission restores those parts to their neutral geometry.
    public func applyPortrait(_ pose: PortraitExpression, condition: CharacterSurfaceState = .init(),
                              contours: [SceneRenderIdentifier: SkinContour] = [:]) throws {
        try updatePortrait(pose, skeletonPose: nil, detailWeight: 0, condition: condition, contours: contours)
    }

    /// Drive sparse bind-space offsets and crease masks from one pose.
    /// Encode that same pose until the next successful update. Zero detail
    /// removes both effects. The expression-only overload also releases the
    /// pose constraint and restores independent skeletal animation.
    public func applyPortrait(_ pose: PortraitExpression, skeletonPose: Skeleton.Pose, detailWeight: Float = 1,
                              condition: CharacterSurfaceState = .init(),
                              contours: [SceneRenderIdentifier: SkinContour] = [:]) throws {
        try updatePortrait(pose, skeletonPose: skeletonPose, detailWeight: detailWeight,
                           condition: condition, contours: contours)
    }

    private func updatePortrait(_ pose: PortraitExpression, skeletonPose: Skeleton.Pose?, detailWeight: Float,
                                condition: CharacterSurfaceState, contours: [SceneRenderIdentifier: SkinContour]) throws {
        guard let player = portraitPlayer, (0...1).contains(detailWeight), contours.count <= player.regions.count,
              contours.keys.allSatisfy({ player.regions[$0]?.shape == nil && player.regions[$0] != nil })
        else { throw SceneSnapshotRendererError.invalidPose }
        let palette = try skeletonPose.map { try player.palette(for: $0) }
        var pending = [SceneRenderIdentifier: (stream: SceneSnapshotSkin, vertices: [SceneMesh.Vertex], extent: SIMD3<Float>)]()
        var adjusted = Set(contours.keys)
        var creases = [SceneRenderIdentifier: SIMD4<Float>]()
        for (id, region) in player.regions {
            let program = player.correctives[id]
            var weights: [PoseCorrectives.Weight] = []
            if let program, let skeletonPose, detailWeight > 0 {
                guard let values = program.weights(for: skeletonPose, facial: pose.sample, detailWeight: detailWeight)
                else { throw SceneSnapshotRendererError.invalidPose }
                weights = values
                if region.shape == nil, weights.contains(where: { $0.geometry > 0 }) { adjusted.insert(id) }
                for value in weights where value.wrinkle > 0 {
                    guard let lane = player.creaseIDs.firstIndex(of: value.id)
                    else { throw SceneSnapshotRendererError.invalidPose }
                    creases[id, default: .zero][lane] = value.wrinkle
                }
            }
            guard region.shape != nil || adjusted.contains(id) || player.adjusted.contains(id) else { continue }
            guard let stream = skinParts[id], var vertices = player.bind[id] else {
                throw SceneSnapshotRendererError.invalidPose
            }
            if let shape = region.shape {
                vertices = try vertices.map { vertex in
                    guard let next = player.anatomy.deform(vertex, region: shape, pose: pose)
                    else { throw SceneSnapshotRendererError.invalidPose }
                    return next
                }
            }
            if let program, !weights.isEmpty {
                guard let corrected = program.applying(weights, to: vertices)
                else { throw SceneSnapshotRendererError.invalidPose }
                vertices = corrected
            }
            if let contour = contours[id] {
                vertices = try vertices.map { vertex in
                    guard let next = contour.apply(vertex) else { throw SceneSnapshotRendererError.invalidPose }
                    return next
                }
            }
            let extent = try stream.validateEdit(vertices, policy: player.policy, preserveWinding: region.shape == nil)
            pending[id] = (stream, vertices, extent)
        }
        if let palette {
            // Even unchanged partitions must remain drawable. Include the
            // candidate extents before committing a single changed stream.
            for (id, stream) in skinParts {
                guard stream.fitsMeshBounds(palette, replacing: pending[id]?.extent)
                else { throw SceneSnapshotRendererError.invalidPose }
            }
        }
        for edit in pending.values {
            edit.stream.installEdit(edit.vertices, extent: edit.extent)
        }
        player.pose = pose
        player.condition = condition
        player.skeletonPose = skeletonPose
        player.creaseWeights = creases
        player.adjusted = adjusted
    }

    /// Every part must be present exactly once at the same placement. Validate
    /// the entire selection before acquiring any deformation slots.
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                        pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                        multipartPose: Skeleton.Pose) throws -> SceneSnapshotRenderStatistics {
        guard !skinParts.isEmpty, !frame.usesScheduledGraphTextures(in: pass),
              snapshot.instances.count <= budget.maximumInstances,
              let view = snapshot.views.first(where: { $0.identifier == viewIdentifier })
        else { throw SceneSnapshotRendererError.invalidBudget }
        if ribbonDepth != nil && (pass.colorAttachments[0].loadAction == .dontCare ||
                                  pass.depthAttachment.loadAction == .dontCare) {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        if let expected = portraitPlayer?.skeletonPose {
            guard expected.skeletonID == multipartPose.skeletonID, expected.locals == multipartPose.locals
            else { throw SceneSnapshotRendererError.invalidPose }
        }
        var selected = Set<SceneRenderIdentifier>()
        var first: SceneRenderInstance?
        for item in snapshot.instances where skinParts[item.meshIdentifier] != nil {
            guard item.isVisible(in: view), item.vertexBlend == 0,
                  selected.insert(item.meshIdentifier).inserted else { throw SceneSnapshotRendererError.invalidPose }
            if let first {
                guard item.previousPose == first.previousPose, item.currentPose == first.currentPose
                else { throw SceneSnapshotRendererError.invalidPose }
            } else { first = item }
        }
        guard selected.count == skinParts.count else { throw SceneSnapshotRendererError.invalidPose }
        let samples: [SceneRenderIdentifier: SceneSnapshotSkin.Sample]
        do {
            let command = try frame.beginEncoding(for: self)
            defer { frame.endEncoding() }
            samples = try skinParts.mapValues {
                try $0.encode(multipartPose, previous: nil, frame: frame, command: command)
            }
        }
        return try encode(snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: .max, pass: pass,
                          frame: frame, maximumProjectedErrorPixels: nil, cameraFrustumCullingEnabled: false,
                          graphTargets: nil, partSamples: samples)
    }

    /// Serial, full-detail fallback for one visible skinned instance. This also
    /// breaks continuity with the previous temporal submission.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                       skinPose: Skeleton.Pose) throws -> SceneSnapshotRenderStatistics {
        guard !frame.usesScheduledGraphTextures(in: pass),
              let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }) else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        let sample = try deform(snapshot, in: view, pose: skinPose, previous: nil, frame: frame)
        return try encode(snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: .max, pass: pass,
                          frame: frame, maximumProjectedErrorPixels: nil, cameraFrustumCullingEnabled: false,
                          graphTargets: nil, sample: sample)
    }

    private func deform(_ snapshot: RenderSceneSnapshot, in view: SceneRenderView, pose: Skeleton.Pose,
                        previous: SceneSnapshotSkin.Generation?, frame: SceneSnapshotFrame) throws -> SceneSnapshotSkin.Sample {
        guard let skin, snapshot.instances.count <= budget.maximumInstances else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        var found = false
        for instance in snapshot.instances where instance.meshIdentifier == skin.identifier && instance.isVisible(in: view) {
            guard !found, instance.vertexBlend == 0 else { throw SceneSnapshotRendererError.invalidPose }
            found = true
        }
        guard found else { throw SceneSnapshotRendererError.invalidPose }
        let command = try frame.beginEncoding(for: self)
        defer { frame.endEncoding() }
        return try skin.encode(pose, previous: previous, frame: frame, command: command)
    }

    /// Serial, full-detail opaque snapshots. Use a dedicated nonreactive scaler,
    /// store both targets, and consume the result on this frame before submitting.
    /// Wait for completion before reuse. Recreate the scaler after abandoning a frame.
    /// Advance cameraCutEpoch for teleports, lighting discontinuities and semantic edits.
    public func encodeTemporal(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                               pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                               scaler: HDRTemporalUpscalePass, cameraCutEpoch: UInt64,
                               jitter: SIMD2<Float> = .zero, reset: Bool = false) throws -> any MTLTexture {
        try temporal(snapshot, viewIdentifier: viewIdentifier, pass: pass, frame: frame, scaler: scaler,
                     cameraCutEpoch: cameraCutEpoch, jitter: jitter, reset: reset, pose: nil)
    }

    /// Deform once on this frame's queue. Color, depth and velocity use the same
    /// result. Submit and wait before reusing this renderer's pose stream.
    public func encodeTemporal(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                               pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                               scaler: HDRTemporalUpscalePass, cameraCutEpoch: UInt64,
                               skinPose: Skeleton.Pose, jitter: SIMD2<Float> = .zero,
                               reset: Bool = false) throws -> any MTLTexture {
        try temporal(snapshot, viewIdentifier: viewIdentifier, pass: pass, frame: frame, scaler: scaler,
                     cameraCutEpoch: cameraCutEpoch, jitter: jitter, reset: reset, pose: skinPose)
    }

    private func temporal(_ snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                          pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                          scaler: HDRTemporalUpscalePass, cameraCutEpoch: UInt64,
                          jitter: SIMD2<Float>, reset: Bool, pose: Skeleton.Pose?) throws -> any MTLTexture {
        typealias History = HDRTemporalUpscalePass.SnapshotHistory
        let previous = scaler.takeSnapshotHistory()
        let invalid = SceneSnapshotRendererError.invalidRenderTarget
        guard snapshot.instances.count <= min(1024, budget.maximumInstances),
              snapshot.glazing == nil, snapshot.rasterPanes.isEmpty, snapshot.rain == nil,
              scaler.requiredReactiveUsage == nil, scaler.motion.device === device,
              let color = pass.colorAttachments[0].texture, let depth = pass.depthAttachment.texture,
              color.width == scaler.inputWidth, color.height == scaler.inputHeight,
              color.usage.contains(scaler.requiredInputUsage), depth.usage.contains(scaler.requiredDepthUsage),
              pass.colorAttachments[0].loadAction == .clear, pass.depthAttachment.loadAction == .clear,
              pass.depthAttachment.clearDepth == 1,
              let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }),
              let key = TemporalHistoryFrameKey(view: viewIdentifier, width: scaler.inputWidth,
                  height: scaler.inputHeight, worldOrigin: view.worldOrigin, cameraCutEpoch: cameraCutEpoch)
        else { throw invalid }

        let clear = pass.colorAttachments[0].clearColor
        let clearColor = SIMD4<Double>(clear.red, clear.green, clear.blue, clear.alpha)
        guard (0..<4).allSatisfy({ clearColor[$0].isFinite }) else { throw invalid }
        let scene = History.SceneSignature(clearColor: clearColor, visibilityMask: view.visibilityMask,
            lightIdentifiers: (snapshot.lightsByView[viewIdentifier] ?? []).map { $0.light.identifier },
            explicitAtmosphere: snapshot.atmospheres[viewIdentifier] != nil,
            directionalLight: view.directionalLight != nil, diffuseProbe: view.diffuseIrradianceProbe != nil,
            specularResponse: view.specularResponse)
        var compatible = !reset && previous?.owner === frameIdentity && previous?.scene == scene &&
            snapshot.frameIdentifier > 0 && previous?.frame == snapshot.frameIdentifier - 1 &&
            TemporalHistoryContract.frameDecision(previous: previous?.key, current: key) == .framesCompatible
        let sample = try pose.map {
            try deform(snapshot, in: view, pose: $0, previous: compatible ? previous?.skinGeneration : nil, frame: frame)
        }
        if sample != nil && sample?.previous == nil { compatible = false }
        var placements = [SceneRenderIdentifier: History.Placement]()
        var draws = [SceneSnapshotMotion.Draw]()
        var remaining = 2_000_000
        for item in snapshot.instances where item.isVisible(in: view) {
            let id = item.meshIdentifier
            guard let mesh = meshes[id], !mesh.isShell, let triangles = meshTriangleCounts[id],
                  triangles <= remaining / 3,
                  let pose = item.pose(at: snapshot.interpolationAlpha),
                  let local = item.localPosition(in: view, at: snapshot.interpolationAlpha),
                  SceneSnapshotSubmissionPlan.validatedScale(pose, local: local) != nil
            else { throw invalid }
            remaining -= triangles * 3
            let instance = SceneSnapshotInstanceUniform(pose: pose, local: local, blend: item.vertexBlend)
            placements[item.identifier] = .init(entity: item.entityIdentifier, mesh: id, instance: instance)
            guard compatible, let old = previous?.placements[item.identifier],
                  old.entity == item.entityIdentifier, let prior = meshes[old.mesh],
                  old.mesh == id || (prior.vertexTarget == id && continuousBlendSources.contains(old.mesh))
                    || (mesh.vertexTarget == old.mesh && continuousBlendSources.contains(id))
            else { compatible = false; continue }
            let animated = sample?.identifier == id ? sample : nil
            if animated == nil, old.mesh == id, old.instance == instance { continue }
            let vertices = animated?.output.vertices ?? mesh.vertices
            let priorVertices = animated?.previous ?? prior.vertices
            // Mesh registration checks all indices and blend topology. A skin
            // generation substitutes positions only, preserving vertex count.
            guard vertices.length >= mesh.vertices.length, priorVertices.length >= mesh.vertices.length,
                  triangles * 3 <= mesh.indices.length / MemoryLayout<UInt16>.stride else { throw invalid }
            draws.append(.init(vertices: vertices,
                target: mesh.vertexTarget.flatMap { meshes[$0]?.vertices } ?? vertices,
                previous: priorVertices,
                previousTarget: prior.vertexTarget.flatMap { meshes[$0]?.vertices } ?? priorVertices,
                indices: mesh.indices, count: triangles * 3, instance: instance, oldInstance: old.instance))
        }
        compatible = compatible && previous?.placements.count == placements.count
        if !placements.isEmpty && motion == nil { throw SceneSnapshotRendererError.resourceAllocation }
        var receiver: SceneSnapshotSkinShadowPass.Receiver?
        let camera = try encodeTemporalInput(snapshot: snapshot, viewIdentifier: viewIdentifier, pass: pass,
                                             frame: frame, jitter: jitter, sample: sample) { receiver = $0 }
        let history = History(owner: frameIdentity, frame: snapshot.frameIdentifier, camera: camera, key: key,
                              scene: scene, placements: placements, skinGeneration: sample?.generation)
        let command = try frame.beginEncoding(for: self)
        defer { frame.endEncoding() }
        let output = scaler.encodeSnapshot(history, source: color, depth: depth,
            reset: !compatible, jitter: jitter, command: command, receiver: receiver) { target in
            guard !draws.isEmpty else { return true }
            guard let previous, let motion else { return false }
            return motion.encode(draws, current: camera, previous: previous.camera, jitter: jitter,
                                 depth: depth, motion: target, command: command)
        }
        guard let output else { throw invalid }
        return output
    }

    /// Serial HDR camera-only reconstruction. Return the unshifted matrix used
    /// by the depth reprojection pass. Jitter is in input pixels, positive Y down.
    package func encodeTemporalInput(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                                     pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                                     jitter: SIMD2<Float>) throws -> simd_float4x4 {
        try encodeTemporalInput(snapshot: snapshot, viewIdentifier: viewIdentifier, pass: pass,
                                frame: frame, jitter: jitter, sample: nil).viewProjection
    }

    private func encodeTemporalInput(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                                     pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                                     jitter: SIMD2<Float>, sample: SceneSnapshotSkin.Sample?,
                                     captureReceiver: (SceneSnapshotSkinShadowPass.Receiver) -> Void = { _ in }) throws -> SceneSnapshotCameraUniform {
        _ = try frame.commandBuffer(for: self)
        guard !frame.usesScheduledGraphTextures(in: pass),
              colorPixelFormat == .rgba16Float, pass.depthAttachment.storeAction == .store,
              pass.colorAttachments[0].storeAction == .store,
              abs(jitter.x) <= 0.5, abs(jitter.y) <= 0.5,
              let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }),
              let camera = SceneSnapshotCameraMath.uniform(for: view, alpha: snapshot.interpolationAlpha)
        else { throw SceneSnapshotRendererError.invalidRenderTarget }
        _ = try encode(snapshot: snapshot,viewIdentifier: viewIdentifier,layerMask: .max,pass: pass,
                       frame: frame,maximumProjectedErrorPixels: nil,cameraFrustumCullingEnabled: false,
                       graphTargets: nil, jitter: jitter, sample: sample, captureReceiver: captureReceiver)
        return camera
    }

    private func submissionPlan(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                                layerMask: UInt64, color: any MTLTexture,
                                maximumProjectedErrorPixels: Float? = nil,
                                cameraFrustumCullingEnabled: Bool = false,
                                cameraIndex: SceneSnapshotCameraIndex? = nil,
                                maximumInstances: Int = .max,
                                maximumDrawCalls: Int = .max) throws -> SceneSnapshotSubmissionPlan {
        let tracksLOD = hysteresisView == viewIdentifier
        let policy = tracksLOD ? maximumProjectedErrorPixels.flatMap {
            SceneSnapshotLODSelectionPolicy(maximumProjectedErrorPixels: Double($0))
        } : nil
        let plan = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: layerMask,
            resolvedMeshIdentifiers: meshIdentifiers, submeshCounts: submeshCounts,
            maximumInstances: min(budget.maximumInstances, maximumInstances),
            maximumDrawCalls: min(budget.maximumDrawCalls, maximumDrawCalls),
            blendSources: blendSources, lodGroups: lodGroups, maximumProjectedErrorPixels: maximumProjectedErrorPixels,
            lodPolicy: policy, previousSelections: previousLOD,
            meshBoundingRadii: meshBoundingRadii,
            cameraFrustumCullingEnabled: cameraFrustumCullingEnabled,
            cameraIndex: cameraIndex, rendererIdentity: frameIdentity,
            viewportWidth: color.width,
            viewportHeight: color.height
        )
        let targetAspect = Float(color.width) / Float(color.height)
        guard abs(targetAspect - plan.view.projection.aspectRatio) <= max(0.001, targetAspect * 0.001) else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        return plan
    }

    private func prepareGroups(_ plan: SceneSnapshotSubmissionPlan,
                               sample: SceneSnapshotSkin.Sample? = nil,
                               partSamples: [SceneRenderIdentifier: SceneSnapshotSkin.Sample] = [:])
        throws -> [(SceneSnapshotMeshGroup, MeshResources)] {
        try plan.groups.map { group in
            if (group.meshIdentifier == skin?.identifier && sample == nil) ||
                (skinParts[group.meshIdentifier] != nil && partSamples[group.meshIdentifier] == nil) {
                throw SceneSnapshotRendererError.invalidPose
            }
            guard let mesh = meshes[group.meshIdentifier],
                  mesh.submeshes.allSatisfy({ mesh.materials[$0.material] != nil }) else {
                throw SceneSnapshotRendererError.unresolvedMesh(group.meshIdentifier.rawValue)
            }
            return (group, mesh)
        }
    }

    private func bindView(_ plan: SceneSnapshotSubmissionPlan, to encoder: SceneDrawEncoder,
                          color: any MTLTexture, jitter: SIMD2<Float> = .zero) {
        plan.environment.bind(to: encoder)
        var camera = plan.camera.rasterized(jitter: jitter, width: color.width, height: color.height)
        encoder.setVertexBytes(&camera, length: MemoryLayout<SceneSnapshotCameraUniform>.stride, index: 2)
        encoder.setFragmentBytes(&camera, length: MemoryLayout<SceneSnapshotCameraUniform>.stride, index: 0)
    }

    private func drawMeshGroup(_ group: SceneSnapshotMeshGroup, _ mesh: MeshResources,
                               encoder: SceneDrawEncoder, frameBuffer: (any MTLBuffer)?,
                               deformed: SkinDeformationPass.Output? = nil, shadowed: Bool = false) {
        encoder.setVertexBuffer(deformed?.vertices ?? mesh.vertices, offset: 0, index: 0)
        if let frameBuffer { encoder.setVertexBuffer(frameBuffer, offset: 0, index: 1) }
        if let target = mesh.vertexTarget {
            encoder.setVertexBuffer(meshes[target]!.vertices, offset: 0, index: 3)
        } else if let tangents = mesh.tangents {
            encoder.setVertexBuffer(deformed?.tangents ?? tangents, offset: 0, index: 3)
        }

        for submesh in mesh.submeshes {
            let material = mesh.materials[submesh.material]!
            encoder.setRenderPipelineState(shadowed ? material.receiver ?? material.pipeline : material.pipeline)
            var tint = material.tint
            let finish = finishes.isEmpty ? nil : finishes[group.meshIdentifier]
            if material.portrait || mesh.filteredRibbon {
                encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 5)
            }
            if material.portrait {
                var values = portraitPlayer?.uniforms(group.meshIdentifier) ?? PortraitPlayer.Uniforms()
                if let look = finish?.appearance {
                    values.chartOrigin = look.origin
                    values.proportions = look.proportions
                    values.detail = look.detail
                    values.optics = look.optics
                    values.groom = look.groom
                    values.chart = UInt32(look.surface.rawValue)
                    values.browDensity = look.browDensity
                    values.eyeFinish = look.eyeFinish
                }
                encoder.setFragmentBytes(&values, length: MemoryLayout<PortraitPlayer.Uniforms>.stride, index: 11)
                encoder.setFragmentTexture(portraitPlayer?.pigment ?? material.baseColor, index: 4)
                encoder.setFragmentTexture(portraitPlayer?.detail ?? material.baseColor, index: 5)
                encoder.setFragmentTexture(portraitPlayer?.creases ?? material.baseColor, index: 6)
            }
            if material.eye {
                let radii = finish?.radii ?? .zero
                var mask = (finish?.centers ?? .zero, SIMD4<Float>(radii.x, radii.y, 0, 0),
                            SIMD4<Float>(finish?.gain ?? .one, 1))
                encoder.setFragmentBytes(&mask, length: 3 * MemoryLayout<SIMD4<Float>>.stride, index: 10)
            }
            if let finish, finish.radii == .zero { tint *= SIMD4(finish.gain, 1) }
            encoder.setVertexBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
            var emissiveFactor = material.emissiveFactor
            encoder.setFragmentBytes(&emissiveFactor, length: MemoryLayout<SIMD3<Float>>.stride, index: 7)
            var clearcoat = material.clearcoat
            encoder.setFragmentBytes(&clearcoat, length: MemoryLayout<SIMD2<Float>>.stride, index: 8)
            if let profile = mesh.surface.skinProfile(for: submesh.material) {
                profile.samples.withUnsafeBytes { bytes in
                    encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 9)
                }
            }
            if case .glazing(var absorption) = mesh.surface, let glassPipeline {
                encoder.setDepthStencilState(glassPipeline.depth)
                encoder.setFragmentBytes(&absorption, length: MemoryLayout<Float>.stride, index: 1)
            } else if material.mapped, let factors = material.factors {
                var mappedFactors = SIMD4(factors.metallic, factors.roughness,
                                          material.hasNormalMap ? 1 : 0, material.normalScale)
                encoder.setFragmentBytes(&mappedFactors, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                encoder.setFragmentTexture(material.baseColor, index: 0)
                encoder.setFragmentTexture(material.metallicRoughness, index: 1)
                encoder.setFragmentTexture(material.normalMap, index: 2)
            } else if let factors = material.factors {
                var scalarFactors = SIMD2(factors.metallic, factors.roughness)
                encoder.setFragmentBytes(&scalarFactors, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
                if let texture = material.baseColor { encoder.setFragmentTexture(texture, index: 0) }
            } else if let texture = material.baseColor {
                encoder.setFragmentTexture(texture, index: 0)
            }

            encoder.drawIndexedPrimitives(
                type: .triangle, indexCount: submesh.indexRange.count, indexType: .uint16,
                indexBuffer: mesh.indices,
                indexBufferOffset: submesh.indexRange.lowerBound * MemoryLayout<UInt16>.stride,
                instanceCount: group.instanceRange.count,
                baseInstance: group.instanceRange.lowerBound
            )
        }
    }

    @available(macOS 26.0, *)
    func makeGraphSampler() throws -> (any MTLSamplerState)? {
        guard colorPixelFormat == .bgra8Unorm_srgb, skin == nil, skinParts.isEmpty,
              blendSources.isEmpty, lodGroups.isEmpty, meshes.values.allSatisfy({ mesh in
                  if case .standard = mesh.surface { return !mesh.filteredRibbon }
                  return false
              }) else { throw Metal4SnapshotGraph.Failure.unsupported }
        guard materialTextureSampler != nil else { return nil }
        let descriptor = SceneSnapshotMaterialTexturePolicyV1.samplerDescriptor()
        descriptor.supportArgumentBuffers = true
        guard let sampler = device.makeSamplerState(descriptor: descriptor) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        return sampler
    }

    @available(macOS 26.0, *)
    func encodeMetal4Graph(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                           sampler: (any MTLSamplerState)?, frame: Metal4Frame,
                           targets: SceneSnapshotRenderTargetSet, output: any MTLTexture,
                           clearColor: MTLClearColor, feedback: Metal4SnapshotGraph.Feedback)
        throws -> SceneSnapshotRenderStatistics {
        guard snapshot.glazing == nil, snapshot.rasterPanes.isEmpty, snapshot.rain == nil else {
            throw Metal4SnapshotGraph.Failure.unsupported
        }
        let plan = try submissionPlan(snapshot: snapshot, viewIdentifier: viewIdentifier,
                                      layerMask: .max, color: targets.colorTexture,
                                      maximumInstances: 1024, maximumDrawCalls: 1024)
        let groups = try prepareGroups(plan)
        let pass = try frame.scenePass()
        try pass.renderGraph(renderer: self, targets: targets, output: output,
                             clear: clearColor, feedback: feedback) { encoder in
            encoder.setDepthStencilState(depthState)
            if let sampler { encoder.setGraphSampler(sampler) }
            bindView(plan, to: encoder, color: targets.colorTexture)
            // Slot 1 belongs to this frame's constants until terminal feedback.
            plan.instances.withUnsafeBytes { bytes in
                if !bytes.isEmpty { encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 1) }
            }
            for (group, mesh) in groups {
                drawMeshGroup(group, mesh, encoder: encoder, frameBuffer: nil)
            }
        }
        return SceneSnapshotRenderStatistics(
            frameIdentifier: snapshot.frameIdentifier, viewIdentifier: viewIdentifier,
            submittedInstances: plan.instances.count, submittedLocalLights: plan.environment.lightCount,
            drawCalls: plan.drawCalls, usedCameraIndex: plan.usedCameraIndex,
            submittedTriangles: plan.groups.reduce(0) {
                $0 + meshTriangleCounts[$1.meshIdentifier, default: 0] * $1.instanceRange.count
            }
        )
    }

    private func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                        layerMask: UInt64, pass: MTLRenderPassDescriptor,
                        frame: SceneSnapshotFrame,
                        maximumProjectedErrorPixels: Float?,
                        cameraFrustumCullingEnabled: Bool,
                        cameraIndex: SceneSnapshotCameraIndex? = nil,
                        graphTargets: SceneSnapshotRenderTargetSet?, jitter: SIMD2<Float> = .zero,
                        sample: SceneSnapshotSkin.Sample? = nil,
                        partSamples: [SceneRenderIdentifier: SceneSnapshotSkin.Sample] = [:],
                        captureReceiver: (SceneSnapshotSkinShadowPass.Receiver) -> Void = { _ in }) throws -> SceneSnapshotRenderStatistics {
        let command = try frame.beginEncoding(for: self)
        defer { frame.endEncoding() }
        guard snapshot.instances.count <= budget.maximumInstances else {
            throw SceneSnapshotRendererError.tooManyInstances(actual: snapshot.instances.count,
                                                              limit: budget.maximumInstances)
        }
        guard RenderTargetCompatibility.hasCompatibleRenderTargets(pass, colorFormat: colorPixelFormat,
                                                                   depthFormat: RenderTargetCompatibility.depthFormat),
              let color = pass.colorAttachments[0].texture,
              let depth = pass.depthAttachment.texture,
              pass.colorAttachments[0].level == 0, pass.colorAttachments[0].slice == 0,
              color.device.registryID == device.registryID,
              depth.device.registryID == device.registryID else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        if let graphTargets,
           !frame.canEnterGraphPass(schedule: graphTargets.renderGraphSchedule,
                                    renderTargets: graphTargets, passIdentifier: "scene.opaque") {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }

        let tracksLOD = hysteresisView == viewIdentifier
        let plan = try submissionPlan(snapshot: snapshot, viewIdentifier: viewIdentifier,
                                      layerMask: layerMask, color: color,
                                      maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                                      cameraFrustumCullingEnabled: cameraFrustumCullingEnabled,
                                      cameraIndex: cameraIndex)

        var precipitation: SceneRainPipeline.Draw?
        if let rain = snapshot.rain, rain.intensity > 0,
           rain.visibilityMask & layerMask & plan.view.visibilityMask != 0 {
            guard let rainPipeline, rain.streaks <= budget.maximumRainStreaks else {
                throw SceneSnapshotRendererError.invalidBudget
            }
            guard plan.drawCalls < budget.maximumDrawCalls else {
                throw SceneSnapshotRendererError.tooManyDrawCalls(actual: plan.drawCalls + 1,
                                                                  limit: budget.maximumDrawCalls)
            }
            let view = plan.view
            guard let low = rain.minimum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                  let high = rain.maximum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters)
            else { throw SceneSnapshotRendererError.invalidView }
            precipitation = SceneRainPipeline.Draw(pipeline: rainPipeline, count: rain.streaks,
                minimumPhase: SIMD4(low, rain.phase), extentIntensity: SIMD4(high - low, rain.intensity),
                viewport: [Float(color.width), Float(color.height)], driftMeters: rain.driftMeters)
        }
        var sheets: [[SIMD4<Float>]] = []
        var glassCount = 0
        var draws = plan.drawCalls + (precipitation == nil ? 0 : 1)
        let panes = snapshot.rasterPanes + [snapshot.glazing].compactMap { $0 }
        for sheet in panes where sheet.visibilityMask & layerMask & plan.view.visibilityMask != 0 {
            guard glassPipeline != nil else { throw SceneSnapshotRendererError.invalidBudget }
            draws += 1
            guard draws <= budget.maximumDrawCalls else {
                throw SceneSnapshotRendererError.tooManyDrawCalls(actual: draws, limit: budget.maximumDrawCalls)
            }
            let view = plan.view
            guard let low = sheet.minimum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                  let high = sheet.maximum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters)
            else { throw SceneSnapshotRendererError.invalidView }
            sheets.append([SIMD4(low, sheet.openingFraction), SIMD4(high, sheet.absorption),
                     SIMD4(sheet.upper, 0), SIMD4(sheet.lower, 0)])
            glassCount += sheet.openingFraction > 0 ? 2 : 1
        }
        let preparedGroups = try prepareGroups(plan, sample: sample, partSamples: partSamples)

        // Preserve opaque order. Transparent layers are only supported when
        // their conservative Z intervals are strictly separated; no triangle
        // sorting or order-independent compositing is implied.
        guard sheets.count <= 8 else { throw SceneSnapshotRendererError.invalidBudget }
        let eyeZ = Double(plan.camera.eye.z)
        var layerBounds: [(lower: Double, upper: Double)] = []
        var ordered: [(distance: Double, sheet: Int?, shell: Int?)] = []
        for (index, sheet) in sheets.enumerated() {
            let z = Double(sheet[0].z)
            layerBounds.append((z, z))
            ordered.append((abs(z - eyeZ), index, nil))
        }
        let opaqueGroups = preparedGroups.filter { !$0.1.isShell && !$0.1.filteredRibbon }
        var shellGroups: [(SceneSnapshotMeshGroup, MeshResources)] = []
        for (group, mesh) in preparedGroups where mesh.isShell {
            guard glassPipeline != nil,
                  let bound = meshBoundingRadii[group.meshIdentifier],
                  group.instanceRange.count <= budget.maximumGlazingShells - shellGroups.count else {
                throw SceneSnapshotRendererError.invalidBudget
            }
            // One draw per shell, including separate instances of a registered
            // mesh. Charge extra draw calls before acquiring frame resources.
            draws += group.instanceRange.count - 1
            guard draws <= budget.maximumDrawCalls else {
                throw SceneSnapshotRendererError.tooManyDrawCalls(actual: draws, limit: budget.maximumDrawCalls)
            }
            for index in group.instanceRange {
                let instance = plan.instances[index]
                let z = Double(instance.origin.z)
                let scale = instance.scale
                let radius = bound * Double(max(abs(scale.x), abs(scale.y), abs(scale.z)))
                guard radius.isFinite, z.isFinite,
                      budget.maximumGlazingShells == 1 || abs(z - eyeZ) > radius else {
                    throw SceneSnapshotRendererError.invalidView
                }
                layerBounds.append((z - radius, z + radius))
                ordered.append((abs(z - eyeZ), nil, shellGroups.count))
                shellGroups.append((SceneSnapshotMeshGroup(meshIdentifier: group.meshIdentifier,
                                                           instanceRange: index..<(index + 1)), mesh))
            }
        }
        // Coplanar sheets are ambiguous only if their XY boxes overlap.
        // An exact Z tie on disjoint sheets keeps authored index order.
        for i in layerBounds.indices {
            for j in (i + 1)..<layerBounds.count {
                let a = layerBounds[i], b = layerBounds[j]
                if a.upper < b.lower || b.upper < a.lower { continue }
                if i < sheets.count, j < sheets.count {
                    // Preserve established sheet-only compositing unless the
                    // caller opts into the expanded separated-layer contract.
                    if budget.maximumGlazingShells == 1 { continue }
                    let a = sheets[i], b = sheets[j]
                    if a[1].x <= b[0].x || b[1].x <= a[0].x ||
                       a[1].y <= b[0].y || b[1].y <= a[0].y { continue }
                }
                throw SceneSnapshotRendererError.invalidView
            }
        }
        ordered.sort {
            if $0.distance != $1.distance { return $0.distance > $1.distance }
            // Distinct opposite-side layers cannot share a camera ray.
            return ($0.sheet ?? sheets.count + ($0.shell ?? 0)) <
                   ($1.sheet ?? sheets.count + ($1.shell ?? 0))
        }

        var receiver: SceneSnapshotSkinShadowPass.Receiver?
        var shadowTriangles = 0
        if let skinShadow, let light = plan.view.directionalLight, light.intensity > 0,
           sample != nil || !partSamples.isEmpty {
            let count = partSamples.count + (sample == nil ? 0 : 1)
            guard draws + count <= budget.maximumDrawCalls else {
                throw SceneSnapshotRendererError.tooManyDrawCalls(actual: draws + count, limit: budget.maximumDrawCalls)
            }
            var casters = [SceneSnapshotSkinShadowPass.Caster]()
            var placement: SceneSnapshotInstanceUniform?
            // A multipart submission has already verified a common placement.
            for (group, mesh) in preparedGroups {
                let id = group.meshIdentifier
                guard let part = id == sample?.identifier ? sample : partSamples[id] else { continue }
                guard group.instanceRange.count == 1, let triangles = meshTriangleCounts[id] else {
                    throw SceneSnapshotRendererError.invalidPose
                }
                placement = plan.instances[group.instanceRange.lowerBound]
                casters.append(.init(vertices: part.output.vertices, indices: mesh.indices,
                                     indexCount: triangles * 3, fiberMask: mesh.fiberMask))
                shadowTriangles += triangles
            }
            guard let placement, casters.count == count else { throw SceneSnapshotRendererError.invalidPose }
            receiver = try skinShadow.encode(command: command, depthState: depthState, camera: plan.camera,
                                              light: light, instance: placement, casters: casters)
            draws += count
        }
        var frameBuffer: (any MTLBuffer)?
        var acquiredFrameSlot: Int?
        if !plan.instances.isEmpty {
            let slot = try frame.acquireSlot(for: self)
            guard frameBuffers.indices.contains(slot) else {
                frame.cancelAcquiredSlot(slot)
                throw SceneSnapshotRendererError.resourceAllocation
            }
            acquiredFrameSlot = slot
            frameBuffer = frameBuffers[slot]
            plan.instances.withUnsafeBytes { bytes in
                if let baseAddress = bytes.baseAddress {
                    frameBuffer!.contents().copyMemory(from: baseAddress, byteCount: bytes.count)
                }
            }
        }

        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            if let acquiredFrameSlot { frame.cancelAcquiredSlot(acquiredFrameSlot) }
            throw SceneSnapshotRendererError.resourceAllocation
        }
        if let graphTargets,
           !frame.enterGraphPass(schedule: graphTargets.renderGraphSchedule,
                                 renderTargets: graphTargets, passIdentifier: "scene.opaque") {
            encoder.endEncoding()
            if let acquiredFrameSlot { frame.cancelAcquiredSlot(acquiredFrameSlot) }
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        encoder.label = "AEGIS generic scene snapshot"
        encoder.setDepthStencilState(depthState)
        if let materialTextureSampler {
            encoder.setFragmentSamplerState(materialTextureSampler, index: 0)
        }
        let drawsEncoder = SceneDrawEncoder(encoder)
        bindView(plan, to: drawsEncoder, color: color, jitter: jitter)
        if let receiver {
            receiver.bind(to: encoder)
            captureReceiver(receiver)
        }
        func drawSheets(_ layers: ArraySlice<[SIMD4<Float>]>) {
            guard !layers.isEmpty, let glassPipeline else { return }
            encoder.setRenderPipelineState(glassPipeline.pipeline)
            encoder.setDepthStencilState(glassPipeline.depth)
            for glass in layers {
                glass.withUnsafeBytes {
                    encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0)
                    encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1)
                }
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                                       instanceCount: glass[0].w > 0 ? 2 : 1)
            }
        }
        func drawGroup(_ group: SceneSnapshotMeshGroup, _ mesh: MeshResources) {
            let deformed = group.meshIdentifier == sample?.identifier ? sample?.output : partSamples[group.meshIdentifier]?.output
            drawMeshGroup(group, mesh, encoder: drawsEncoder, frameBuffer: frameBuffer,
                          deformed: deformed, shadowed: receiver != nil)
        }
        for (group, mesh) in opaqueGroups { drawGroup(group, mesh) }
        if let ribbonDepth {
            // Only the visible pass expands the silhouette. Keep the original
            // caster and leave opaque depth available behind partial pixels.
            encoder.setDepthStencilState(ribbonDepth)
            var size = SIMD2(Float(color.width), Float(color.height))
            encoder.setVertexBytes(&size, length: MemoryLayout<SIMD2<Float>>.stride, index: 6)
            for (group, mesh) in preparedGroups where mesh.filteredRibbon {
                drawGroup(group, mesh)
            }
        }
        for entry in ordered {
            if let index = entry.sheet {
                drawSheets(sheets[index...index])
            } else if let index = entry.shell {
                let (group, mesh) = shellGroups[index]
                drawGroup(group, mesh)
            }
        }
        precipitation?.encode(encoder)
        encoder.endEncoding()
        if tracksLOD { previousLOD = plan.lodSelections }
        return SceneSnapshotRenderStatistics(frameIdentifier: snapshot.frameIdentifier,
                                             viewIdentifier: viewIdentifier,
                                             submittedInstances: plan.instances.count,
                                             submittedLocalLights: plan.environment.lightCount,
                                             drawCalls: draws,
                                             usedCameraIndex: plan.usedCameraIndex,
                                             submittedTriangles: plan.groups.reduce(shadowTriangles + 2 * (glassCount + (precipitation?.count ?? 0))) { total, group in
                                                 total + meshTriangleCounts[group.meshIdentifier, default: 0]
                                                     * group.instanceRange.count
                                             })
    }

    /// Encodes into a tracked render-graph target generation and retains that generation
    /// until command completion. A resized target set is a new immutable generation.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       layerMask: UInt64 = .max, renderTargets: SceneSnapshotRenderTargetSet,
                       frame: SceneSnapshotFrame,
                       maximumProjectedErrorPixels: Float? = nil,
                       cameraFrustumCullingEnabled: Bool = false) throws -> SceneSnapshotRenderStatistics {
        try encode(snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: layerMask,
                   renderTargets: renderTargets,
                   pass: renderTargets.makeRenderPassDescriptor(), frame: frame,
                   maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                   cameraFrustumCullingEnabled: cameraFrustumCullingEnabled)
    }

    /// Encodes into a caller-prepared pass that binds the exact textures owned by the target set.
    /// The pass may be reused for later command buffers on this renderer's single render thread.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       layerMask: UInt64 = .max, renderTargets: SceneSnapshotRenderTargetSet,
                       pass: MTLRenderPassDescriptor,
                       frame: SceneSnapshotFrame,
                       maximumProjectedErrorPixels: Float? = nil,
                       cameraFrustumCullingEnabled: Bool = false) throws -> SceneSnapshotRenderStatistics {
        _ = try frame.commandBuffer(for: self)
        guard !frame.hasStartedGraph(for: renderTargets) else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        guard renderTargets.device.registryID == device.registryID,
              renderTargets.colorPixelFormat == colorPixelFormat,
              pass.colorAttachments[0].texture === renderTargets.colorTexture,
              pass.depthAttachment.texture === renderTargets.depthTexture,
              pass.colorAttachments[0].level == 0, pass.colorAttachments[0].slice == 0,
              pass.depthAttachment.level == 0, pass.depthAttachment.slice == 0 else {
            throw SceneSnapshotRendererError.incompatibleRenderTargetSet
        }
        let retainedForFrame = try frame.retainUntilCompleted(renderTargets)
        do {
            return try encode(snapshot: snapshot, viewIdentifier: viewIdentifier,
                              layerMask: layerMask,
                              pass: pass, frame: frame,
                              maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                              cameraFrustumCullingEnabled: cameraFrustumCullingEnabled)
        } catch {
            if retainedForFrame { frame.releaseBeforeSubmission(renderTargets) }
            throw error
        }
    }

    /// Encodes the validated opaque/depth pass for the generic graph route. The existing
    /// render-target overload remains compatible with caller-selected attachment actions
    /// before scheduled execution starts. After this call enters the opaque pass, do not write
    /// either target texture with a custom encoder before `encodeResolve` enters the resolve pass.
    @discardableResult
    public func encodeScheduled(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                                layerMask: UInt64 = .max,
                                renderTargets: SceneSnapshotRenderTargetSet,
                                pass: MTLRenderPassDescriptor,
                                frame: SceneSnapshotFrame,
                                maximumProjectedErrorPixels: Float? = nil,
                                cameraFrustumCullingEnabled: Bool = false)
        throws -> SceneSnapshotRenderStatistics {
        try encodeScheduled(snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: layerMask,
                            renderTargets: renderTargets, pass: pass, frame: frame,
                            maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                            cameraFrustumCullingEnabled: cameraFrustumCullingEnabled, cameraIndex: nil)
    }

    /// Serial offscreen diagnostics for the scheduled opaque pass. The frame
    /// retains command ownership. Use a fresh profiler or one whose previous
    /// command has been read. On abandonment discard the unsubmitted capture.
    /// A rejected attachment leaves the profiler's previous capture intact.
    @discardableResult
    public func encodeScheduled(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                                layerMask: UInt64 = .max, renderTargets: SceneSnapshotRenderTargetSet,
                                frame: SceneSnapshotFrame, profiler: SerialRenderPassProfiler,
                                maximumProjectedErrorPixels: Float? = nil,
                                cameraFrustumCullingEnabled: Bool = false,
                                cameraIndex: SceneSnapshotCameraIndex? = nil)
        throws -> SceneSnapshotRenderStatistics {
        let command = try frame.commandBuffer(for: self)
        let pass = renderTargets.makeRenderPassDescriptor()
        guard profiler.attachFirstPass(to: pass, command: command) else {
            throw SerialRenderPassProfiler.Failure.invalidCommand
        }
        do {
            return try encodeScheduled(snapshot: snapshot, viewIdentifier: viewIdentifier,
                                       layerMask: layerMask, renderTargets: renderTargets,
                                       pass: pass, frame: frame,
                                       maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                                       cameraFrustumCullingEnabled: cameraFrustumCullingEnabled,
                                       cameraIndex: cameraIndex)
        } catch {
            // The attachment belongs to this command. Its pass may never
            // write samples, so none of this command's counters can be trusted.
            try profiler.discardUnsubmittedCommand()
            throw error
        }
    }

    /// Scheduled graph equivalent of the opt-in indexed camera pass.
    @discardableResult
    public func encodeScheduled(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                                layerMask: UInt64 = .max, renderTargets: SceneSnapshotRenderTargetSet,
                                pass: MTLRenderPassDescriptor, frame: SceneSnapshotFrame,
                                maximumProjectedErrorPixels: Float? = nil,
                                cameraFrustumCullingEnabled: Bool = true, cameraIndex: SceneSnapshotCameraIndex?)
        throws -> SceneSnapshotRenderStatistics {
        _ = try frame.commandBuffer(for: self)
        guard renderTargets.device.registryID == device.registryID,
              renderTargets.colorPixelFormat == colorPixelFormat,
              pass.colorAttachments[0].texture === renderTargets.colorTexture,
              pass.depthAttachment.texture === renderTargets.depthTexture,
              renderTargets.hasScheduledOpaqueActions(pass),
              pass.colorAttachments[0].level == 0, pass.colorAttachments[0].slice == 0,
              pass.depthAttachment.level == 0, pass.depthAttachment.slice == 0 else {
            throw SceneSnapshotRendererError.incompatibleRenderTargetSet
        }
        let retainedForFrame = try frame.retainUntilCompleted(renderTargets)
        do {
            return try encode(snapshot: snapshot, viewIdentifier: viewIdentifier,
                              layerMask: layerMask,
                              pass: pass, frame: frame,
                              maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                              cameraFrustumCullingEnabled: cameraFrustumCullingEnabled,
                              cameraIndex: cameraIndex, graphTargets: renderTargets)
        } catch {
            if retainedForFrame { frame.releaseBeforeSubmission(renderTargets) }
            throw error
        }
    }

    /// Executes the scheduled graph resolve copy into a compatible caller-owned output.
    /// Call after encoding this target generation into the same frame and queue.
    public func encodeResolve(renderTargets: SceneSnapshotRenderTargetSet,
                              to destination: any MTLTexture,
                              frame: SceneSnapshotFrame) throws {
        let command = try frame.beginEncoding(for: self)
        defer { frame.endEncoding() }
        guard renderTargets.device.registryID == device.registryID,
              renderTargets.colorPixelFormat == colorPixelFormat,
              renderTargets.renderGraphSchedule.queuePolicy == .single,
              renderTargets.acceptsPresentationTexture(destination),
              destination.device.registryID == device.registryID else {
            throw SceneSnapshotRendererError.incompatibleRenderTargetSet
        }
        guard !frame.isScheduledGraphTexture(destination) else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        guard frame.canEnterGraphPass(schedule: renderTargets.renderGraphSchedule,
                                      renderTargets: renderTargets, passIdentifier: "scene.resolve") else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        guard let encoder = command.makeBlitCommandEncoder() else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        guard frame.enterGraphPass(schedule: renderTargets.renderGraphSchedule,
                                   renderTargets: renderTargets, passIdentifier: "scene.resolve") else {
            encoder.endEncoding()
            throw SceneSnapshotRendererError.invalidRenderTarget
        }
        encoder.label = "AEGIS generic scene resolve"
        encoder.copy(from: renderTargets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                     sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                     sourceSize: MTLSize(width: renderTargets.width, height: renderTargets.height, depth: 1),
                     to: destination, destinationSlice: 0, destinationLevel: 0,
                     destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        encoder.endEncoding()
    }

    private static func makePipeline(device: any MTLDevice, library: any MTLLibrary,
                                     color: MTLPixelFormat,
                                     key: SnapshotMaterialPipelineKey) throws -> any MTLRenderPipelineState {
        let portrait = [.complexion, .complexionReceiver, .eye, .eyeReceiver, .fiber, .fiberReceiver].contains(key.response)
        let vertexName = key.filteredRibbon ? "portrait_ribbon_vertex"
            : portrait ? "portrait_vertex" : key.blendsVertices ? "street_snapshot_vertex_blend"
            : key.tangentInput ? "street_snapshot_vertex_tangent" : "street_snapshot_vertex"
        let fragmentName: String
        switch key.kind {
        case .legacy:
            fragmentName = color == .rgba16Float ? "street_snapshot_fragment_hdr" : "street_snapshot_fragment"
        case .legacyTextured:
            fragmentName = color == .rgba16Float
                ? "street_snapshot_fragment_textured_hdr" : "street_snapshot_fragment_textured"
        case .metallicRoughness:
            fragmentName = key.filteredRibbon ? "portrait_ribbon_solid"
                : key.response == .receiver ? "street_snapshot_receiver_material"
                : key.response == .glazing ? "street_snapshot_fragment_shell" : "street_snapshot_fragment_material"
        case .metallicRoughnessTextured:
            switch key.response {
            case .receiver: fragmentName = "street_snapshot_receiver_textured"
            case .skin: fragmentName = "street_snapshot_fragment_diffuse_skin"
            case .complexion: fragmentName = "portrait_skin"
            case .complexionReceiver: fragmentName = "portrait_skin_receiver"
            case .eye: fragmentName = "portrait_eye"
            case .eyeReceiver: fragmentName = "portrait_eye_receiver"
            case .fiber: fragmentName = "portrait_fiber"
            case .fiberReceiver: fragmentName = "portrait_fiber_receiver"
            default: fragmentName = "street_snapshot_fragment_material_textured"
            }
        case .mapped:
            fragmentName = key.response == .receiver ? "street_snapshot_receiver_mapped" : "street_snapshot_fragment_material_mapped"
        }
        guard let vertex = library.makeFunction(name: vertexName),
              let fragment = library.makeFunction(name: fragmentName) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "AEGIS snapshot / \(key.kind)"
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = color
        if key.response == .glazing || key.filteredRibbon {
            let target = descriptor.colorAttachments[0]!
            target.isBlendingEnabled = true
            target.sourceRGBBlendFactor = key.filteredRibbon ? .sourceAlpha : .one
            target.destinationRGBBlendFactor = .oneMinusSourceAlpha
            target.writeMask = [.red,.green,.blue]
        }
        descriptor.depthAttachmentPixelFormat = RenderTargetCompatibility.depthFormat
        do {
            return try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw SceneSnapshotRendererError.resourceAllocation
        }
    }

    private static func conservativeBoundingRadiusMeters(_ mesh: SceneMesh) -> Double {
        mesh.vertices.reduce(0.0) { radius, vertex in
            let x = Double(vertex.position.x)
            let y = Double(vertex.position.y)
            let z = Double(vertex.position.z)
            return max(radius, sqrt(x * x + y * y + z * z))
        }
    }

    private static func uploadTexture(device: any MTLDevice, width: Int, height: Int,
                                      rgba: [UInt8], format: MTLPixelFormat, mipmapped: Bool,
                                      cutout: Bool = false, portrait: PortraitRig.FaceAtlas? = nil,
                                      label: String) throws -> any MTLTexture {
        let levels: [MaterialMipChain.Level]
        if let portrait {
            guard let generated = MaterialMipChain.makePortrait(portrait) else {
                throw SceneSnapshotRendererError.resourceAllocation
            }
            levels = generated
        } else if mipmapped {
            let encoding: MaterialMipChain.Encoding = format == .rgba8Unorm_srgb ? .sRGB : .linear
            let generated = cutout
                ? MaterialMipChain.makeCutout(width: width, height: height, rgba: rgba, cutoff: 0.31, factor: 1)
                : MaterialMipChain.make(width: width, height: height, rgba: rgba, encoding: encoding)
            guard let generated else {
                throw SceneSnapshotRendererError.resourceAllocation
            }
            levels = generated
        } else {
            levels = [MaterialMipChain.Level(width: width, height: height, rgba: rgba)]
        }
        guard let first = levels.first,
              first.width == width, first.height == height,
              rgba.count == width * height * 4 else {
            throw SceneSnapshotRendererError.resourceAllocation
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                   height: height, mipmapped: mipmapped)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor),
              levels.count == texture.mipmapLevelCount else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        texture.label = label
        for (index, level) in levels.enumerated() {
            level.rgba.withUnsafeBytes { bytes in
                guard let baseAddress = bytes.baseAddress else { return }
                texture.replace(region: MTLRegionMake2D(0, 0, level.width, level.height),
                                mipmapLevel: index, withBytes: baseAddress,
                                bytesPerRow: level.width * 4)
            }
        }
        return texture
    }

    static func admittedLogicalResourceBytes(_ meshes: [SceneRenderMesh],
                                             budget: SceneSnapshotRendererBudget) throws -> Int {
        try admittedUpload(meshes, budget: budget).resident
    }

    private static func admittedUpload(_ meshes: [SceneRenderMesh],
                                       budget: SceneSnapshotRendererBudget) throws -> (resident: Int, staging: Int) {
        guard meshes.count <= budget.maximumMeshes else {
            throw SceneSnapshotRendererError.tooManyMeshes(actual: meshes.count, limit: budget.maximumMeshes)
        }
        guard let upload = uploadBytes(meshes, budget: budget) else {
            throw SceneSnapshotRendererError.resourceBudgetExceeded(required: Int.max,
                                                                    limit: budget.maximumResourceBytes)
        }
        guard upload.resident <= budget.maximumResourceBytes else {
            throw SceneSnapshotRendererError.resourceBudgetExceeded(required: upload.resident,
                                                                    limit: budget.maximumResourceBytes)
        }
        return upload
    }

    private static func uploadBytes(_ meshes: [SceneRenderMesh],
                                    budget: SceneSnapshotRendererBudget) -> (resident: Int, staging: Int)? {
        func multiply(_ count: Int, _ stride: Int) -> Int? {
            let result = count.multipliedReportingOverflow(by: stride)
            return result.overflow ? nil : result.partialValue
        }
        func add(_ lhs: Int, _ rhs: Int) -> Int? {
            let result = lhs.addingReportingOverflow(rhs)
            return result.overflow ? nil : result.partialValue
        }
        let frameBytes: Int
        if meshes.isEmpty {
            frameBytes = 0
        } else {
            guard let frameBytesPerBuffer = multiply(budget.maximumInstances,
                                                     MemoryLayout<SceneSnapshotInstanceUniform>.stride),
                  let totalFrameBytes = multiply(frameBytesPerBuffer, Self.framesInFlight) else { return nil }
            frameBytes = totalFrameBytes
        }
        var total = frameBytes
        var staging = 0
        var fallbackBase = false
        var fallbackMetallicRoughness = false
        var fallbackNormal = false

        for meshInput in meshes {
            let mesh = meshInput.mesh
            guard let vertexBytes = multiply(mesh.vertices.count, MemoryLayout<SnapshotVertex>.stride),
                  let indexBytes = multiply(mesh.indices.count, MemoryLayout<UInt16>.stride),
                  let nextVertices = add(total, vertexBytes),
                  let nextIndices = add(nextVertices, indexBytes) else { return nil }
            total = nextIndices
            var packed = vertexBytes
            // Include the retained, immutable response tables in the
            // same logical residency budget as other material resources.
            for profile in meshInput.surface.skinProfiles {
                guard let bytes = multiply(profile.samples.count, MemoryLayout<SIMD4<Float>>.stride),
                      let next = add(total, bytes) else { return nil }
                total = next
            }
            if mesh.hasNormalMap {
                guard let tangentBytes = multiply(mesh.vertices.count, MemoryLayout<SIMD4<Float>>.stride),
                      let next = add(total, tangentBytes),
                      let both = add(packed, tangentBytes) else { return nil }
                total = next
                packed = both
            }

            // Conversion arrays can overlap vertex packing. Each texture is
            // uploaded before reducing the next and level zero is caller-owned.
            var reduction = 0
            func includeTexture(_ width: Int, _ height: Int, _ base: Int) -> Bool {
                guard let bytes = SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(
                    width: width, height: height), let next = add(total, bytes), bytes >= base else { return false }
                total = next
                if budget.chargesUploadStaging && bytes > base {
                    guard let work = add(bytes - base, MaterialMipChain.reductionTableBytes) else { return false }
                    reduction = max(reduction, work)
                }
                return true
            }
            for material in mesh.materials {
                let mapped = material.metallicRoughnessMap != nil || material.normalMap != nil
                if let image = material.baseColor {
                    guard includeTexture(image.width, image.height, image.rgba.count) else { return nil }
                } else if mapped {
                    fallbackBase = true
                }
                if let image = material.metallicRoughnessMap {
                    guard includeTexture(image.width, image.height, image.rgba.count) else { return nil }
                } else if mapped {
                    fallbackMetallicRoughness = true
                }
                if let image = material.normalMap {
                    guard includeTexture(image.width, image.height, image.rgba.count) else { return nil }
                } else if mapped {
                    fallbackNormal = true
                }
            }
            if budget.chargesUploadStaging {
                guard let work = add(packed, reduction) else { return nil }
                staging = max(staging, work)
            }
        }

        for needsFallback in [fallbackBase, fallbackMetallicRoughness, fallbackNormal] where needsFallback {
            guard let next = add(total, 4) else { return nil }
            total = next
        }
        return (total, staging)
    }

    private static func textureObjectCount(_ meshes: [SceneRenderMesh]) -> Int? {
        var count = 0
        var fallbackBase = false
        var fallbackMetallicRoughness = false
        var fallbackNormal = false
        for mesh in meshes {
            for material in mesh.mesh.materials {
                let mapped = material.metallicRoughnessMap != nil || material.normalMap != nil
                if material.baseColor != nil { count += 1 }
                else if mapped { fallbackBase = true }
                if material.metallicRoughnessMap != nil { count += 1 }
                else if mapped { fallbackMetallicRoughness = true }
                if material.normalMap != nil { count += 1 }
                else if mapped { fallbackNormal = true }
            }
        }
        if fallbackBase { count += 1 }
        if fallbackMetallicRoughness { count += 1 }
        if fallbackNormal { count += 1 }
        return count
    }
}

public struct SceneSnapshotRenderStatistics: Equatable, Sendable {
    public let frameIdentifier: UInt64
    public let viewIdentifier: SceneRenderIdentifier
    public let submittedInstances: Int
    public let submittedLocalLights: Int
    public let drawCalls: Int
    public let usedCameraIndex: Bool
    package let submittedTriangles: Int
}

/// Owns the submit-or-abandon lifetime of one private command buffer.
/// Encode every view that belongs to this command through the same frame. `submit()`
/// commits the command buffer; `abandon()` releases transform slots immediately and
/// makes further encoding or submission through this frame invalid. The command buffer
/// is never exposed, so work cannot be submitted around the frame's lifetime checks.
final class SceneSnapshotRendererIdentity {}

public final class SceneSnapshotFrame {
    fileprivate weak var renderer: SceneSnapshotRenderer?
    private let rendererIdentity: SceneSnapshotRendererIdentity
    private let resources: SceneSnapshotFrameResources
    private var graphExecutions: [ObjectIdentifier: RenderGraphPassScheduleExecution] = [:]
    private var scheduledGraphTextureIdentifiers: Set<ObjectIdentifier> = []

    fileprivate init(command: any MTLCommandBuffer, renderer: SceneSnapshotRenderer,
                     slotPool: SceneSnapshotFrameSlotPool, maximumSlots: Int,
                     maximumRetainedObjects: Int) {
        self.renderer = renderer
        rendererIdentity = renderer.frameIdentity
        resources = SceneSnapshotFrameResources(command: command, slotPool: slotPool,
                                                maximumSlots: maximumSlots,
                                                maximumRetainedObjects: maximumRetainedObjects,
                                                rendererLease: renderer.residencyLease)
        let resources = self.resources
        command.addCompletedHandler { completed in
            resources.complete(status: completed.status, error: completed.error,
                               gpuStartTime: completed.gpuStartTime, gpuEndTime: completed.gpuEndTime)
        }
    }

    // Device identity for bounded custom passes; the command remains private.
    var customEncodingDevice: (any MTLDevice)? { renderer?.device }

    /// The current Metal submission status, or `.notEnqueued` after abandonment.
    public var status: MTLCommandBufferStatus { resources.commandStatus }

    /// The Metal error from a completed submission, if one occurred.
    public var error: (any Error)? { resources.commandError }

    /// GPU start timestamp reported by Metal, or zero until available.
    public var gpuStartTime: CFTimeInterval { resources.commandGPUStartTime }

    /// GPU end timestamp reported by Metal, or zero until available.
    public var gpuEndTime: CFTimeInterval { resources.commandGPUEndTime }

    /// Commits the private command buffer after all render and custom encoder work is complete.
    /// Calling this after abandonment, completion, or an earlier submission throws.
    public func submit() throws {
        try resources.submit()
    }

    /// Abandons an unsubmitted frame and returns its transform slots immediately.
    /// Repeated abandonment is safe. Submitted work keeps its slots and target generations
    /// until completion. No command buffer is exposed to submit after abandonment.
    public func abandon() {
        resources.abandon()
    }

    /// Encodes custom blit work in a scoped encoder that is ended before this method returns.
    /// Do not write scheduled graph target textures between `encodeScheduled` and `encodeResolve`.
    public func withBlitCommandEncoder<Result>(
        _ encode: (any MTLBlitCommandEncoder) throws -> Result
    ) throws -> Result {
        let command = try resources.beginCommandEncoding()
        defer { resources.endEncoding() }
        guard let encoder = command.makeBlitCommandEncoder() else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        defer { encoder.endEncoding() }
        return try encode(encoder)
    }

    /// Encodes custom render work in a scoped encoder that is ended before this method returns.
    /// Do not write scheduled graph target textures between `encodeScheduled` and `encodeResolve`.
    public func withRenderCommandEncoder<Result>(
        descriptor: MTLRenderPassDescriptor,
        _ encode: (any MTLRenderCommandEncoder) throws -> Result
    ) throws -> Result {
        let command = try resources.beginCommandEncoding()
        defer { resources.endEncoding() }
        guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        defer { encoder.endEncoding() }
        return try encode(encoder)
    }

    /// Encodes custom compute work in a scoped encoder that is ended before this method returns.
    /// Do not write scheduled graph target textures between `encodeScheduled` and `encodeResolve`.
    public func withComputeCommandEncoder<Result>(
        descriptor: MTLComputePassDescriptor? = nil,
        _ encode: (any MTLComputeCommandEncoder) throws -> Result
    ) throws -> Result {
        let command = try resources.beginCommandEncoding()
        defer { resources.endEncoding() }
        let encoder: (any MTLComputeCommandEncoder)?
        if let descriptor {
            encoder = command.makeComputeCommandEncoder(descriptor: descriptor)
        } else {
            encoder = command.makeComputeCommandEncoder()
        }
        guard let encoder else { throw SceneSnapshotRendererError.resourceAllocation }
        defer { encoder.endEncoding() }
        return try encode(encoder)
    }

    /// Adds an event wait before the frame's encoded work.
    public func wait(for event: any MTLEvent, value: UInt64) throws {
        try withCommandEncoding { $0.encodeWaitForEvent(event, value: value) }
    }

    /// Keep the tick's complete sector alive through submission using the frame's bounded
    /// retention slots. Abandonment or Metal completion releases the reference.
    package func retainSector<R: Sendable, C: Sendable, W: Sendable>(
        _ snapshot: WorldSectorActivation<R, C, W>.Snapshot
    ) throws {
        _ = try retainUntilCompleted(snapshot)
    }

    /// Presents a drawable after the frame's render and blit encoders.
    public func present(_ drawable: any MTLDrawable) throws {
        try withCommandEncoding { $0.present(drawable) }
    }

    /// Registers a callback for a submitted frame. Registration before `submit()` is rejected,
    /// so an unsubmitted frame cannot retain a callback that captures the frame itself.
    public func addCompletedHandler(
        _ handler: @escaping (MTLCommandBufferStatus, (any Error)?) -> Void
    ) throws {
        try resources.addCompletedHandler(handler)
    }

    /// Waits for Metal completion and renderer-owned resource retirement.
    /// Abandoned or not-yet-submitted frames throw.
    public func waitUntilCompleted() throws {
        try resources.waitUntilCompleted()
    }

    fileprivate func commandBuffer(for renderer: SceneSnapshotRenderer) throws -> any MTLCommandBuffer {
        guard self.renderer === renderer, rendererIdentity === renderer.frameIdentity else {
            throw SceneSnapshotRendererError.incompatibleFrame
        }
        return try resources.commandBufferForEncoding()
    }

    fileprivate func beginEncoding(for renderer: SceneSnapshotRenderer) throws -> any MTLCommandBuffer {
        guard self.renderer === renderer, rendererIdentity === renderer.frameIdentity else {
            throw SceneSnapshotRendererError.incompatibleFrame
        }
        return try resources.beginFrameEncoding()
    }

    fileprivate func acquireSlot(for renderer: SceneSnapshotRenderer) throws -> Int {
        guard self.renderer === renderer, rendererIdentity === renderer.frameIdentity else {
            throw SceneSnapshotRendererError.incompatibleFrame
        }
        return try resources.acquireSlot()
    }

    fileprivate func cancelAcquiredSlot(_ slot: Int) {
        resources.cancelSlot(slot)
    }

    fileprivate func canEnterGraphPass(schedule: RenderGraphPassSchedule,
                                       renderTargets: SceneSnapshotRenderTargetSet,
                                       passIdentifier: String) -> Bool {
        let key = ObjectIdentifier(renderTargets)
        return (graphExecutions[key] ?? schedule.makeExecution()).canEnter(passIdentifier)
    }

    fileprivate func isScheduledGraphTexture(_ texture: any MTLTexture) -> Bool {
        var candidate: (any MTLTexture)? = texture
        while let current = candidate {
            if scheduledGraphTextureIdentifiers.contains(ObjectIdentifier(current as AnyObject)) {
                return true
            }
            candidate = current.parent
        }
        return false
    }

    fileprivate func hasStartedGraph(for renderTargets: SceneSnapshotRenderTargetSet) -> Bool {
        graphExecutions[ObjectIdentifier(renderTargets)] != nil
    }

    fileprivate func usesScheduledGraphTextures(in pass: MTLRenderPassDescriptor) -> Bool {
        if let color = pass.colorAttachments[0].texture, isScheduledGraphTexture(color) {
            return true
        }
        if let depth = pass.depthAttachment.texture, isScheduledGraphTexture(depth) {
            return true
        }
        return false
    }

    fileprivate func enterGraphPass(schedule: RenderGraphPassSchedule,
                                    renderTargets: SceneSnapshotRenderTargetSet,
                                    passIdentifier: String) -> Bool {
        let key = ObjectIdentifier(renderTargets)
        var execution = graphExecutions[key] ?? schedule.makeExecution()
        guard execution.enter(passIdentifier) else { return false }
        graphExecutions[key] = execution
        scheduledGraphTextureIdentifiers.insert(ObjectIdentifier(renderTargets.colorTexture as AnyObject))
        scheduledGraphTextureIdentifiers.insert(ObjectIdentifier(renderTargets.depthTexture as AnyObject))
        return true
    }

    fileprivate func endEncoding() {
        resources.endEncoding()
    }

    fileprivate func retainUntilCompleted(_ object: AnyObject) throws -> Bool {
        try resources.retainUntilCompleted(object)
    }

    fileprivate func releaseBeforeSubmission(_ object: AnyObject) {
        resources.releaseBeforeSubmission(object)
    }

    // Observe the submission without preventing automatic abandonment on frame drop.
    struct Observation {
        fileprivate let resources: SceneSnapshotFrameResources
        var wasAbandoned: Bool { resources.wasAbandoned }
        var status: MTLCommandBufferStatus { resources.commandStatus }
        var gpuStartTime: CFTimeInterval { resources.commandGPUStartTime }
        var gpuEndTime: CFTimeInterval { resources.commandGPUEndTime }
    }

    var observation: Observation { Observation(resources: resources) }

    func validateEncoding(for renderer: SceneSnapshotRenderer) throws {
        _ = try beginEncoding(for: renderer)
        endEncoding()
    }

    func sampleAdaptiveScene(_ sample: AdaptiveSceneResolution.Sample, observation: Observation,
                             input: any MTLTexture, scaled: any MTLTexture, tone: ToneMapPass) throws -> Bool {
        guard observation.resources === resources else { return false }
        _ = try retainUntilCompleted(sample)
        return try withCommandEncoding { command in
            tone.encode(source: input, output: sample.internalImage, command: command)
                && tone.encode(source: scaled, output: sample.outputImage, command: command)
        }
    }

    func resolveAdaptiveScene(owner: AnyObject, input: any MTLTexture, scaler: HDRSpatialUpscalePass?,
                              tone: ToneMapPass, output: any MTLTexture) throws {
        _ = try retainUntilCompleted(owner)
        try withCommandEncoding { command in
            let source: any MTLTexture
            if let scaler {
                guard let scaled = scaler.encode(source: input, command: command) else {
                    throw AdaptiveSceneResolution.Failure.resolve
                }
                source = scaled
            } else {
                source = input
            }
            guard tone.encode(source: source, output: output, command: command) else {
                throw AdaptiveSceneResolution.Failure.resolve
            }
        }
    }

    private func withCommandEncoding<Result>(
        _ encode: (any MTLCommandBuffer) throws -> Result
    ) throws -> Result {
        let command = try resources.beginCommandEncoding()
        defer { resources.endEncoding() }
        return try encode(command)
    }

    deinit {
        resources.abandon()
    }
}

private final class SceneSnapshotFrameResources: @unchecked Sendable {
    private enum State {
        case encoding
        case submitted
        case retiring
        case abandoned
        case completed
    }

    private let lock = NSLock()
    private let retirementBarrier = SceneSnapshotFrameRetirementBarrier()
    private let slotPool: SceneSnapshotFrameSlotPool
    private let maximumRetainedObjects: Int
    private var command: (any MTLCommandBuffer)?
    private var state: State = .encoding
    private var isEncoding = false
    private var slots: [Int] = []
    private var retainedObjects: [ObjectIdentifier: AnyObject] = [:]
    // Separate from caller retention slots. A dropped renderer can outlive its
    // public owner through a submitted command, so its accounting follows it.
    private var rendererLease: ResourceResidencyLease?
    private var completionHandlers: [(MTLCommandBufferStatus, (any Error)?) -> Void] = []
    private var terminalStatus: MTLCommandBufferStatus?
    private var terminalError: (any Error)?
    private var terminalGPUStartTime: CFTimeInterval = 0
    private var terminalGPUEndTime: CFTimeInterval = 0

    init(command: any MTLCommandBuffer, slotPool: SceneSnapshotFrameSlotPool,
         maximumSlots: Int, maximumRetainedObjects: Int, rendererLease: ResourceResidencyLease?) {
        self.command = command
        self.slotPool = slotPool
        self.maximumRetainedObjects = maximumRetainedObjects
        self.rendererLease = rendererLease
        slots.reserveCapacity(maximumSlots)
        retainedObjects.reserveCapacity(maximumRetainedObjects)
    }

    var wasAbandoned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .abandoned
    }

    var commandStatus: MTLCommandBufferStatus {
        lock.lock()
        defer { lock.unlock() }
        return command?.status ?? terminalStatus ?? .notEnqueued
    }

    var commandError: (any Error)? {
        lock.lock()
        defer { lock.unlock() }
        return command?.error ?? terminalError
    }

    var commandGPUStartTime: CFTimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return command?.gpuStartTime ?? terminalGPUStartTime
    }

    var commandGPUEndTime: CFTimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return command?.gpuEndTime ?? terminalGPUEndTime
    }

    func commandBufferForEncoding() throws -> any MTLCommandBuffer {
        lock.lock()
        defer { lock.unlock() }
        guard case .encoding = state, !isEncoding, let command, command.status == .notEnqueued,
              command.retainedReferences else { throw SceneSnapshotRendererError.frameTerminated }
        return command
    }

    func beginFrameEncoding() throws -> any MTLCommandBuffer {
        try beginCommandEncoding()
    }

    func beginCommandEncoding() throws -> any MTLCommandBuffer {
        lock.lock()
        defer { lock.unlock() }
        guard case .encoding = state, !isEncoding,
              let command, command.status == .notEnqueued, command.retainedReferences else {
            throw SceneSnapshotRendererError.frameTerminated
        }
        isEncoding = true
        return command
    }

    func submit() throws {
        lock.lock()
        guard case .encoding = state, !isEncoding,
              let command, command.status == .notEnqueued, command.retainedReferences else {
            lock.unlock()
            throw SceneSnapshotRendererError.frameTerminated
        }
        state = .submitted
        lock.unlock()
        command.commit()
    }

    func waitUntilCompleted() throws {
        lock.lock()
        let currentState = state
        let command = self.command
        lock.unlock()
        switch currentState {
        case .completed:
            return
        case .submitted:
            guard let command else { throw SceneSnapshotRendererError.frameTerminated }
            command.waitUntilCompleted()
            retirementBarrier.waitUntilRetired()
        case .retiring:
            retirementBarrier.waitUntilRetired()
        case .encoding, .abandoned:
            throw SceneSnapshotRendererError.frameTerminated
        }
    }

    func addCompletedHandler(_ handler: @escaping (MTLCommandBufferStatus, (any Error)?) -> Void) throws {
        lock.lock()
        var immediateResult: (MTLCommandBufferStatus, (any Error)?)?
        switch state {
        case .submitted, .retiring:
            completionHandlers.append(handler)
        case .completed:
            immediateResult = (terminalStatus ?? .completed, terminalError)
        case .encoding, .abandoned:
            lock.unlock()
            throw SceneSnapshotRendererError.frameTerminated
        }
        lock.unlock()
        if let immediateResult { handler(immediateResult.0, immediateResult.1) }
    }

    func retainUntilCompleted(_ object: AnyObject) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .encoding = state else { throw SceneSnapshotRendererError.frameTerminated }
        let identifier = ObjectIdentifier(object)
        if retainedObjects[identifier] != nil { return false }
        guard retainedObjects.count < maximumRetainedObjects else {
            throw SceneSnapshotRendererError.frameResourcesBusy
        }
        retainedObjects[identifier] = object
        return true
    }

    func releaseBeforeSubmission(_ object: AnyObject) {
        lock.lock()
        guard case .encoding = state else {
            lock.unlock()
            return
        }
        let released = retainedObjects.removeValue(forKey: ObjectIdentifier(object))
        lock.unlock()
        withExtendedLifetime(released) {}
    }

    func acquireSlot() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard case .encoding = state, isEncoding else {
            throw SceneSnapshotRendererError.frameTerminated
        }
        guard let slot = slotPool.acquire() else {
            throw SceneSnapshotRendererError.frameResourcesBusy
        }
        slots.append(slot)
        return slot
    }

    func cancelSlot(_ slot: Int) {
        lock.lock()
        let index = slots.firstIndex(of: slot)
        if let index { slots.remove(at: index) }
        lock.unlock()
        if index != nil { slotPool.release(slot) }
    }

    func endEncoding() {
        lock.lock()
        isEncoding = false
        let slotsToRelease = takeSlotsIfTerminated()
        lock.unlock()
        slotsToRelease.forEach(slotPool.release)
    }

    func abandon() {
        var discardedCommand: (any MTLCommandBuffer)?
        var discardedLease: ResourceResidencyLease?
        var discardedObjects: [AnyObject] = []
        var discardedHandlers: [(MTLCommandBufferStatus, (any Error)?) -> Void] = []
        lock.lock()
        guard case .encoding = state else {
            lock.unlock()
            return
        }
        state = .abandoned
        let slotsToRelease = takeSlotsIfTerminated()
        discardedCommand = command
        command = nil
        discardedLease = rendererLease
        rendererLease = nil
        discardedObjects = Array(retainedObjects.values)
        retainedObjects.removeAll(keepingCapacity: true)
        discardedHandlers = completionHandlers
        completionHandlers.removeAll(keepingCapacity: true)
        terminalStatus = .notEnqueued
        lock.unlock()
        slotsToRelease.forEach(slotPool.release)
        withExtendedLifetime((discardedCommand, discardedObjects, discardedHandlers, discardedLease)) {}
    }

    func complete(status: MTLCommandBufferStatus, error: (any Error)?,
                  gpuStartTime: CFTimeInterval, gpuEndTime: CFTimeInterval) {
        var completedObjects: [AnyObject] = []
        var completedLease: ResourceResidencyLease?
        var handlers: [(MTLCommandBufferStatus, (any Error)?) -> Void] = []
        lock.lock()
        guard case .submitted = state else {
            lock.unlock()
            return
        }
        state = .retiring
        terminalStatus = status
        terminalError = error
        terminalGPUStartTime = gpuStartTime
        terminalGPUEndTime = gpuEndTime
        let slotsToRelease = takeSlotsIfTerminated()
        completedObjects = Array(retainedObjects.values)
        retainedObjects.removeAll(keepingCapacity: false)
        completedLease = rendererLease
        rendererLease = nil
        command = nil
        lock.unlock()

        retirementBarrier.finish(after: {
            slotsToRelease.forEach(slotPool.release)
            completedObjects.removeAll(keepingCapacity: false)
            withExtendedLifetime(completedLease) {}
            completedLease = nil
            lock.lock()
            state = .completed
            handlers = completionHandlers
            completionHandlers.removeAll(keepingCapacity: false)
            lock.unlock()
        })

        handlers.forEach { $0(status, error) }
    }

    private func takeSlotsIfTerminated() -> [Int] {
        guard !isEncoding else { return [] }
        switch state {
        case .encoding, .submitted:
            return []
        case .abandoned, .retiring, .completed:
            let result = Array(slots)
            slots.removeAll(keepingCapacity: true)
            return result
        }
    }
}

final class SceneSnapshotFrameRetirementBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private var isRetired = false

    func finish(after cleanup: () -> Void) {
        cleanup()
        condition.lock()
        isRetired = true
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilRetired() {
        condition.lock()
        while !isRetired { condition.wait() }
        condition.unlock()
    }
}
