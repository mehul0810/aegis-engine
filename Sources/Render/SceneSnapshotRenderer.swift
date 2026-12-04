import AegisCore
import Foundation
import Metal
import simd

private struct SnapshotVertex {
    let point: SIMD4<Float>
    let normal: SIMD4<Float>
    let texcoord: SIMD4<Float>
}

private enum SnapshotMaterialPipelineKind: Hashable {
    case legacy
    case legacyTextured
    case metallicRoughness
    case metallicRoughnessTextured
    case mapped
}

private struct SnapshotMaterialPipelineKey: Hashable {
    let kind: SnapshotMaterialPipelineKind
    let tangentInput: Bool
}

/// A bounded opaque Metal renderer that consumes game-owned scene snapshots.
/// One call renders one selected view to its caller-owned target.
/// Meshes and their material textures are resolved and retained by this renderer.
/// Calls to `encode` belong on one render thread. Each command must retain Metal
/// references and must be committed after encoding so its transform slot can return.
public final class SceneSnapshotRenderer {
    public let device: any MTLDevice
    public let queue: any MTLCommandQueue
    public let colorPixelFormat: MTLPixelFormat
    /// Planned vertex, index, texture-mip and three-frame transform bytes.
    /// Driver metadata and pipeline-state allocations are not included.
    public let logicalResourceByteCount: Int

    private static let framesInFlight = 3
    private static let whitePixel: [UInt8] = [255, 255, 255, 255]
    private static let flatNormalPixel: [UInt8] = [128, 128, 255, 255]

    private struct MaterialResources {
        let tint: SIMD4<Float>
        let factors: SceneMesh.MetallicRoughness?
        let mapped: Bool
        let pipeline: any MTLRenderPipelineState
        let baseColor: (any MTLTexture)?
        let metallicRoughness: (any MTLTexture)?
        let normalMap: (any MTLTexture)?
        let hasNormalMap: Bool
    }

    private struct MeshResources {
        let vertices: any MTLBuffer
        let indices: any MTLBuffer
        let tangents: (any MTLBuffer)?
        let materials: [SceneMesh.MaterialHandle: MaterialResources]
        let submeshes: [SceneMesh.Submesh]
        let hasTangents: Bool
    }

    private let budget: SceneSnapshotRendererBudget
    private let meshes: [SceneRenderIdentifier: MeshResources]
    private let meshIdentifiers: Set<SceneRenderIdentifier>
    private let submeshCounts: [SceneRenderIdentifier: Int]
    private let meshTriangleCounts: [SceneRenderIdentifier: Int]
    private let meshBoundingRadii: [SceneRenderIdentifier: Double]
    private let lodGroups: [SceneRenderIdentifier: SceneSnapshotLODGroupConfiguration]
    private let depthState: any MTLDepthStencilState
    private let materialTextureSampler: (any MTLSamplerState)?
    private let frameBuffers: [any MTLBuffer]
    private let frameSlotPool: SceneSnapshotFrameSlotPool

    /// Builds immutable mesh resources and optional game-authored levels. Every LOD level
    /// must refer to a mesh in `meshes`, so all levels count against the same renderer budgets.
    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
                color: MTLPixelFormat,
                meshes meshInputs: [SceneRenderMesh],
                budget: SceneSnapshotRendererBudget = .standard,
                lodGroups lodGroupInputs: [SceneRenderLODGroup] = []) throws {
        guard let device, let queue = device.makeCommandQueue() else {
            throw SceneSnapshotRendererError.unavailable
        }
        guard [.bgra8Unorm_srgb, .rgba8Unorm_srgb, .rgba16Float].contains(color),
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
        for input in meshInputs {
            meshBounds[input.identifier] = Self.conservativeBoundingRadiusMeters(input.mesh)
        }
        let resolvedLODGroups = try SceneSnapshotLODGroupConfiguration.resolve(
            lodGroupInputs, meshBounds: meshBounds
        )

        guard let textureCount = Self.textureObjectCount(meshInputs),
              textureCount <= budget.maximumTextures else {
            let required = Self.textureObjectCount(meshInputs) ?? Int.max
            throw SceneSnapshotRendererError.tooManyTextures(actual: required, limit: budget.maximumTextures)
        }
        let plannedBytes = try Self.admittedLogicalResourceBytes(meshInputs, budget: budget)
        let frameBufferBytes = budget.maximumInstances * MemoryLayout<SceneSnapshotInstanceUniform>.stride
        guard frameBufferBytes <= device.maxBufferLength else {
            throw SceneSnapshotRendererError.resourceBudgetExceeded(required: plannedBytes,
                                                                    limit: budget.maximumResourceBytes)
        }

        self.device = device
        self.queue = queue
        colorPixelFormat = color
        self.budget = budget
        lodGroups = resolvedLODGroups
        logicalResourceByteCount = plannedBytes

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        self.depthState = depthState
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
        if meshInputs.isEmpty {
            library = nil
        } else {
            guard let url = Bundle.module.url(forResource: "Street", withExtension: "metal",
                                              subdirectory: "Geometry") else {
                throw SceneSnapshotRendererError.resourceAllocation
            }
            do {
                library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
            } catch {
                throw SceneSnapshotRendererError.resourceAllocation
            }
        }

        var pipelines: [SnapshotMaterialPipelineKey: any MTLRenderPipelineState] = [:]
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
            let packedVertices = mesh.vertices.map { vertex in
                SnapshotVertex(point: SIMD4(vertex.position, 1), normal: SIMD4(vertex.normal, 0),
                               texcoord: [vertex.uv.x, vertex.uv.y, 0, 0])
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
            materialResources.reserveCapacity(mesh.materials.count)
            for material in mesh.materials {
                let mapped = material.metallicRoughnessMap != nil || material.normalMap != nil
                let kind: SnapshotMaterialPipelineKind
                if mapped {
                    kind = .mapped
                } else if material.metallicRoughness != nil, material.baseColor != nil {
                    kind = .metallicRoughnessTextured
                } else if material.metallicRoughness != nil {
                    kind = .metallicRoughness
                } else if material.baseColor != nil {
                    kind = .legacyTextured
                } else {
                    kind = .legacy
                }
                let key = SnapshotMaterialPipelineKey(kind: kind, tangentInput: hasTangents)
                if pipelines[key] == nil {
                    guard let library else { throw SceneSnapshotRendererError.resourceAllocation }
                    pipelines[key] = try Self.makePipeline(device: device, library: library,
                                                           color: color, key: key)
                }

                let baseTexture: (any MTLTexture)?
                if let image = material.baseColor {
                    baseTexture = try Self.uploadTexture(device: device, width: image.width, height: image.height,
                                                         rgba: image.rgba, format: .rgba8Unorm_srgb,
                                                         mipmapped: SceneSnapshotMaterialTexturePolicyV1
                                                            .usesMipChain(width: image.width, height: image.height),
                                                         label: "Scene / base color \(meshInput.identifier.rawValue)")
                } else {
                    baseTexture = mapped ? whiteBase : nil
                }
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
                    tint: SIMD4(material.linearColor, 1), factors: material.metallicRoughness,
                    mapped: mapped, pipeline: pipelines[key]!, baseColor: baseTexture,
                    metallicRoughness: metallicRoughnessTexture, normalMap: normalTexture,
                    hasNormalMap: material.normalMap != nil
                )
            }

            resourcesByIdentifier[meshInput.identifier] = MeshResources(
                vertices: vertexBuffer, indices: indexBuffer, tangents: tangentBuffer,
                materials: materialResources, submeshes: mesh.submeshes, hasTangents: hasTangents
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

    /// Encodes one view. Multiple views may use separate command buffers or separate encoders
    /// in one not-yet-committed command buffer; each view uses its own compatible target.
    /// A nil projected-error budget preserves full detail. Values from 0 through 64 pixels
    /// opt into the configured game-authored LOD groups. Camera-frustum culling is opt-in
    /// and uses conservative mesh bounds for this view only.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       layerMask: UInt64 = .max, pass: MTLRenderPassDescriptor,
                       command: any MTLCommandBuffer,
                       maximumProjectedErrorPixels: Float? = nil,
                       cameraFrustumCullingEnabled: Bool = false) throws -> SceneSnapshotRenderStatistics {
        guard snapshot.instances.count <= budget.maximumInstances else {
            throw SceneSnapshotRendererError.tooManyInstances(actual: snapshot.instances.count,
                                                              limit: budget.maximumInstances)
        }
        guard command.commandQueue === queue, command.status == .notEnqueued,
              command.retainedReferences else {
            throw SceneSnapshotRendererError.incompatibleCommandBuffer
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

        let plan = try SceneSnapshotSubmissionPlan.compile(
            snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: layerMask,
            resolvedMeshIdentifiers: meshIdentifiers, submeshCounts: submeshCounts,
            maximumInstances: budget.maximumInstances, maximumDrawCalls: budget.maximumDrawCalls,
            lodGroups: lodGroups, maximumProjectedErrorPixels: maximumProjectedErrorPixels,
            meshBoundingRadii: meshBoundingRadii,
            cameraFrustumCullingEnabled: cameraFrustumCullingEnabled,
            viewportWidth: color.width,
            viewportHeight: color.height
        )
        let targetAspect = Float(color.width) / Float(color.height)
        guard abs(targetAspect - plan.view.projection.aspectRatio) <= max(0.001, targetAspect * 0.001) else {
            throw SceneSnapshotRendererError.invalidRenderTarget
        }

        let preparedGroups = try plan.groups.map { group -> (SceneSnapshotMeshGroup, MeshResources) in
            guard let mesh = meshes[group.meshIdentifier],
                  mesh.submeshes.allSatisfy({ mesh.materials[$0.material] != nil }) else {
                throw SceneSnapshotRendererError.unresolvedMesh(group.meshIdentifier.rawValue)
            }
            return (group, mesh)
        }

        var frameBuffer: (any MTLBuffer)?
        var acquiredFrameSlot: Int?
        if !plan.instances.isEmpty {
            guard let slot = frameSlotPool.acquire(), frameBuffers.indices.contains(slot) else {
                throw SceneSnapshotRendererError.frameResourcesBusy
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
            if let acquiredFrameSlot { frameSlotPool.release(acquiredFrameSlot) }
            throw SceneSnapshotRendererError.resourceAllocation
        }
        encoder.label = "AEGIS generic scene snapshot"
        encoder.setDepthStencilState(depthState)
        if let materialTextureSampler {
            encoder.setFragmentSamplerState(materialTextureSampler, index: 0)
        }
        for (group, mesh) in preparedGroups {
            encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
            encoder.setVertexBuffer(frameBuffer, offset: 0, index: 1)
            if let tangents = mesh.tangents { encoder.setVertexBuffer(tangents, offset: 0, index: 3) }
            var camera = plan.camera
            encoder.setVertexBytes(&camera, length: MemoryLayout<SceneSnapshotCameraUniform>.stride, index: 2)
            encoder.setFragmentBytes(&camera, length: MemoryLayout<SceneSnapshotCameraUniform>.stride, index: 0)

            for submesh in mesh.submeshes {
                let material = mesh.materials[submesh.material]!
                encoder.setRenderPipelineState(material.pipeline)
                var tint = material.tint
                encoder.setVertexBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
                if material.mapped, let factors = material.factors {
                    var mappedFactors = SIMD4(factors.metallic, factors.roughness,
                                              material.hasNormalMap ? 1 : 0, 0)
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
                    instanceCount: group.instanceRange.count, baseVertex: 0,
                    baseInstance: group.instanceRange.lowerBound
                )
            }
        }
        encoder.endEncoding()
        if let acquiredFrameSlot {
            let slotPool = frameSlotPool
            command.addCompletedHandler { _ in slotPool.release(acquiredFrameSlot) }
        }
        return SceneSnapshotRenderStatistics(frameIdentifier: snapshot.frameIdentifier,
                                             viewIdentifier: viewIdentifier,
                                             submittedInstances: plan.instances.count,
                                             drawCalls: plan.drawCalls,
                                             submittedTriangles: plan.groups.reduce(0) { total, group in
                                                 total + meshTriangleCounts[group.meshIdentifier, default: 0]
                                                     * group.instanceRange.count
                                             })
    }

    /// Encodes into a tracked render-graph target generation and retains that generation
    /// until command completion. A resized target set is a new immutable generation.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       layerMask: UInt64 = .max, renderTargets: SceneSnapshotRenderTargetSet,
                       command: any MTLCommandBuffer,
                       maximumProjectedErrorPixels: Float? = nil,
                       cameraFrustumCullingEnabled: Bool = false) throws -> SceneSnapshotRenderStatistics {
        try encode(snapshot: snapshot, viewIdentifier: viewIdentifier, layerMask: layerMask,
                   renderTargets: renderTargets,
                   pass: renderTargets.makeRenderPassDescriptor(), command: command,
                   maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                   cameraFrustumCullingEnabled: cameraFrustumCullingEnabled)
    }

    /// Encodes into a caller-prepared pass that binds the exact textures owned by the target set.
    /// The pass may be reused for later command buffers on this renderer's single render thread.
    @discardableResult
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       layerMask: UInt64 = .max, renderTargets: SceneSnapshotRenderTargetSet,
                       pass: MTLRenderPassDescriptor,
                       command: any MTLCommandBuffer,
                       maximumProjectedErrorPixels: Float? = nil,
                       cameraFrustumCullingEnabled: Bool = false) throws -> SceneSnapshotRenderStatistics {
        guard renderTargets.device.registryID == device.registryID,
              renderTargets.colorPixelFormat == colorPixelFormat,
              pass.colorAttachments[0].texture === renderTargets.colorTexture,
              pass.depthAttachment.texture === renderTargets.depthTexture,
              pass.colorAttachments[0].level == 0, pass.colorAttachments[0].slice == 0,
              pass.depthAttachment.level == 0, pass.depthAttachment.slice == 0 else {
            throw SceneSnapshotRendererError.incompatibleRenderTargetSet
        }
        let statistics = try encode(snapshot: snapshot, viewIdentifier: viewIdentifier,
                                    layerMask: layerMask,
                                    pass: pass, command: command,
                                    maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                                    cameraFrustumCullingEnabled: cameraFrustumCullingEnabled)
        renderTargets.retainUntilCompleted(by: command)
        return statistics
    }

    private static func makePipeline(device: any MTLDevice, library: any MTLLibrary,
                                     color: MTLPixelFormat,
                                     key: SnapshotMaterialPipelineKey) throws -> any MTLRenderPipelineState {
        let vertexName = key.tangentInput ? "street_snapshot_vertex_tangent" : "street_snapshot_vertex"
        let fragmentName: String
        switch key.kind {
        case .legacy:
            fragmentName = color == .rgba16Float ? "street_fragment_hdr" : "street_fragment"
        case .legacyTextured:
            fragmentName = color == .rgba16Float
                ? "street_snapshot_fragment_textured_hdr" : "street_snapshot_fragment_textured"
        case .metallicRoughness:
            fragmentName = "street_fragment_material"
        case .metallicRoughnessTextured:
            fragmentName = "street_snapshot_fragment_material_textured"
        case .mapped:
            fragmentName = "street_snapshot_fragment_material_mapped"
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
                                      label: String) throws -> any MTLTexture {
        let levels: [MaterialMipChain.Level]
        if mipmapped {
            let encoding: MaterialMipChain.Encoding = format == .rgba8Unorm_srgb ? .sRGB : .linear
            guard let generated = MaterialMipChain.make(width: width, height: height,
                                                        rgba: rgba, encoding: encoding) else {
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
        guard let plannedBytes = logicalResourceBytes(meshes, budget: budget) else {
            throw SceneSnapshotRendererError.resourceBudgetExceeded(required: Int.max,
                                                                    limit: budget.maximumResourceBytes)
        }
        guard plannedBytes <= budget.maximumResourceBytes else {
            throw SceneSnapshotRendererError.resourceBudgetExceeded(required: plannedBytes,
                                                                    limit: budget.maximumResourceBytes)
        }
        return plannedBytes
    }

    private static func logicalResourceBytes(_ meshes: [SceneRenderMesh],
                                              budget: SceneSnapshotRendererBudget) -> Int? {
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
            if mesh.hasNormalMap {
                guard let tangentBytes = multiply(mesh.vertices.count, MemoryLayout<SIMD4<Float>>.stride),
                      let next = add(total, tangentBytes) else { return nil }
                total = next
            }

            for material in mesh.materials {
                let mapped = material.metallicRoughnessMap != nil || material.normalMap != nil
                if let image = material.baseColor {
                    guard let bytes = SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(
                        width: image.width, height: image.height
                    ),
                          let next = add(total, bytes) else { return nil }
                    total = next
                } else if mapped {
                    fallbackBase = true
                }
                if let image = material.metallicRoughnessMap {
                    guard let bytes = SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(
                        width: image.width, height: image.height
                    ),
                          let next = add(total, bytes) else { return nil }
                    total = next
                } else if mapped {
                    fallbackMetallicRoughness = true
                }
                if let image = material.normalMap {
                    guard let bytes = SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(
                        width: image.width, height: image.height
                    ),
                          let next = add(total, bytes) else { return nil }
                    total = next
                } else if mapped {
                    fallbackNormal = true
                }
            }
        }

        for needsFallback in [fallbackBase, fallbackMetallicRoughness, fallbackNormal] where needsFallback {
            guard let next = add(total, 4) else { return nil }
            total = next
        }
        return total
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
    public let drawCalls: Int
    package let submittedTriangles: Int
}
