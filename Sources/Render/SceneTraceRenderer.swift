import AegisCore
import Foundation
import Metal
import simd

/// Synchronous, opt-in lighting reference. One renderer owns one fixed mesh
/// registry and output extent. Recreate on mesh replacement or resize.
/// Supports one snapshot glazing sheet and CPU-deformed meshes.
public final class SceneTraceRenderer {
    public struct Result {
        /// Scene-linear RGB. Alpha records the number of accepted samples.
        public let pixels: [SIMD4<Float16>]
        public let history: TemporalHistoryFrameDecision
        public let triangles: Int
    }

    private typealias Row = SIMD4<Float>
    private struct GeometryKey: Equatable {
        let instances: [SceneRenderInstance]
        let overrides: [SceneRenderIdentifier: SceneMesh]
        let origin: WorldPosition
        let limit: Double
        let mask: UInt64
    }
    private struct Geometry {
        let key: GeometryKey
        let buffers: [any MTLBuffer]
        let triangles: Int
    }
    private struct History {
        let key: TemporalHistoryFrameKey
        let frame: UInt64
        let camera: [Row]
        let lighting: [Row]
        let slot: Int
    }

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let meshes: [SceneRenderMesh]
    private let width, height: Int
    private let native4K: Bool
    private let extendedGeometry: Bool
    private let opacity: [SceneRenderIdentifier: Float]
    private let motion: any MTLTexture
    public let outputWidth, outputHeight: Int
    private let trace, filter, resolve: any MTLComputePipelineState
    private let raw, direct, irradiance, weight, reflection: any MTLTexture
    private let colors, hits, mirrors: [any MTLTexture]
    private var geometry: Geometry?
    private var history: History?

    /// Package diagnostics only. The guide contains view-local hit position in
    /// XYZ and an internal hit tag in W. Opaque hits use a one-based primitive
    /// ordinal; a sheet crossing adds 32,768. Nonpositive W represents a miss
    /// or mixed coverage. Tags are not stable public identities.
    /// Call serially after a successful render; a failed render invalidates it.
    /// Bound the optional readback to at most 8 MiB of element payload before allocating.
    package func copyLastPrimaryHitGuide(maximumPixels: Int) throws -> [SIMD4<Float>] {
        let maximumDiagnosticPixels = 524_288
        guard (1...maximumDiagnosticPixels).contains(maximumPixels),
              width <= maximumPixels / height else { throw SceneSnapshotRendererError.invalidBudget }
        guard let history else { throw SceneSnapshotRendererError.invalidView }
        var output = [SIMD4<Float>](repeating: .zero, count: width * height)
        output.withUnsafeMutableBytes {
            hits[history.slot].getBytes($0.baseAddress!, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride,
                                       from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return output
    }

    /// Native 4K reserves full-size guides for serial offline comparisons.
    /// Opacity is straight alpha per registered mesh. Recreate to change it.
    public convenience init(device: any MTLDevice, meshes: [SceneRenderMesh], width: Int, height: Int,
                reconstructionScale: Int = 1, native4K: Bool = false,
                opacity: [SceneRenderIdentifier: Float] = [:]) throws {
        try self.init(device: device, meshes: meshes, width: width, height: height,
                      reconstructionScale: reconstructionScale, native4K: native4K,
                      extendedGeometry: false, opacity: opacity)
    }

    /// Permit up to 32,768 triangles using a wider tree. Per-command visit
    /// and band limits still apply to the actual node count and lighting.
    public init(device: any MTLDevice, meshes: [SceneRenderMesh], width: Int, height: Int,
                reconstructionScale: Int = 1, native4K: Bool = false, extendedGeometry: Bool,
                opacity: [SceneRenderIdentifier: Float] = [:]) throws {
        self.extendedGeometry = extendedGeometry
        let standard = (1...1024).contains(width) && (1...1024).contains(height) && width * height <= 524_288
        let uhd = width == 3840 && height == 2160 && reconstructionScale == 1 &&
            device.hasUnifiedMemory && device.recommendedMaxWorkingSetSize >= 4 * 1024 * 1024 * 1024
        guard (1...2).contains(reconstructionScale), native4K ? uhd : standard,
              opacity.count <= 64,
              (1...64).contains(meshes.count),
              meshes.reduce(0, { $0 + $1.mesh.logicalByteCount }) <= 48 * 1024 * 1024
        else { throw SceneSnapshotRendererError.invalidBudget }
        guard opacity.allSatisfy({ key, value in
            (0...1).contains(value) && meshes.contains { $0.identifier == key }
        }) else { throw SceneSnapshotRendererError.invalidView }
        self.native4K = native4K
        self.opacity = opacity.filter { $0.value < 1 }
        guard let queue = device.makeCommandQueue() else { throw RenderError.resources }
        self.device = device
        self.queue = queue
        self.width = width
        self.height = height
        outputWidth = width * reconstructionScale
        outputHeight = height * reconstructionScale
        self.meshes = meshes
        func pipeline(_ resource: MetalShaderResources.Source, _ name: String) throws -> any MTLComputePipelineState {
            let library = try device.makeLibrary(source: resource.load(), options: nil)
            guard let function = library.makeFunction(name: name) else { throw RenderError.resources }
            return try device.makeComputePipelineState(function: function)
        }
        trace = try pipeline(.sceneTrace, "scene_trace")
        filter = try pipeline(.sceneTrace, "scene_trace_filter")
        resolve = try pipeline(.sceneTraceResolve, "scene_trace_resolve")
        func texture(_ format: MTLPixelFormat, scale: Int = 1) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width * scale, height: height * scale, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .shared
            guard let result = device.makeTexture(descriptor: d) else { throw RenderError.resources }
            return result
        }
        motion = try texture(.rgba32Float)
        direct = try texture(.rgba16Float)
        irradiance = try texture(.rgba16Float)
        weight = try texture(.rgba16Float)
        reflection = try texture(.rgba16Float)
        raw = try texture(.rgba16Float)
        colors = try [texture(.rgba16Float, scale: reconstructionScale),
                      texture(.rgba16Float, scale: reconstructionScale)]
        mirrors = try [texture(.rgba32Float), texture(.rgba32Float)]
        hits = try [texture(.rgba32Float), texture(.rgba32Float)]
    }

    private func upload<T>(_ values: [T]) throws -> any MTLBuffer {
        try values.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress,
                  let buffer = device.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
            else { throw RenderError.resources }
            return buffer
        }
    }

    /// Overrides replace vertex streams only. Do not accept material, topology
    /// or registry changes as animation. Compare before reusing the previous BVH.
    private func overrides(_ inputs: [SceneRenderMesh], skinnedHistory: Bool) throws -> [SceneRenderIdentifier: SceneMesh] {
        guard inputs.count <= meshes.count,
              inputs.reduce(0, { $0 + $1.mesh.logicalByteCount }) <= 48 * 1024 * 1024
        else { throw SceneSnapshotRendererError.invalidBudget }
        var result = [SceneRenderIdentifier: SceneMesh]()
        for input in inputs {
            guard result[input.identifier] == nil,
                  let base = meshes.first(where: { $0.identifier == input.identifier })?.mesh,
                  input.mesh.vertices.count == base.vertices.count,
                  input.mesh.indices == base.indices, input.mesh.submeshes == base.submeshes,
                  input.mesh.materials == base.materials else { throw SceneSnapshotRendererError.invalidPose }
            // A UV remap does not preserve material correspondence.
            if skinnedHistory && !zip(input.mesh.vertices, base.vertices).allSatisfy({ $0.uv == $1.uv }) {
                throw SceneSnapshotRendererError.invalidPose
            }
            result[input.identifier] = input.mesh
        }
        return result
    }

    /// Frame IDs must be consecutive for history reuse. Supply a new epoch
    /// on camera cuts. Rigid pose or lighting changes discard the old solution.
    public func render(_ snapshot: RenderSceneSnapshot, viewID: SceneRenderIdentifier,
                       cameraCutEpoch: UInt64, seed: UInt32, jitter: SIMD2<Float> = .zero,
                       diffuse: Bool = true, reflections: Bool = true,
                       spatialFilter: Bool = false, secondBounce: Bool = false,
                       stableReflections: Bool = false, glazing: Bool = false,
                       deformedMeshes: [SceneRenderMesh] = [],
                       edgeAntialiasing: Bool = false, skinnedHistory: Bool = false,
                       denoiseReflections: Bool = false) throws -> Result {
        let prior = history
        history = nil
        guard opacity.isEmpty || !glazing || snapshot.glazing == nil,
              !edgeAntialiasing || outputWidth == width,
              let view = snapshot.views.first(where: { $0.identifier == viewID }),
              abs(view.projection.aspectRatio - Float(width) / Float(height)) < 0.001,
              snapshot.instances.count <= 64, abs(jitter.x) <= 0.5, abs(jitter.y) <= 0.5,
              let pose = view.cameraPose(at: snapshot.interpolationAlpha),
              let eye = pose.position.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
              simd_abs(eye).max() <= 65_536,
              let key = TemporalHistoryFrameKey(view: viewID, width: outputWidth, height: outputHeight,
                  worldOrigin: view.worldOrigin, cameraCutEpoch: cameraCutEpoch)
        else { throw SceneSnapshotRendererError.invalidView }
        // Key by the rendered pose so changing tick interpolation alone does
        // not force a rebuild or discard stationary lighting history.
        let placements = try snapshot.instances.filter { $0.isVisible(in: view) }.map { instance in
            guard instance.vertexBlend == 0, let resolved = instance.pose(at: snapshot.interpolationAlpha) else {
                throw SceneSnapshotRendererError.invalidPose
            }
            return SceneRenderInstance(identifier: instance.identifier, entityIdentifier: instance.entityIdentifier,
                meshIdentifier: instance.meshIdentifier, previousPose: resolved, currentPose: resolved)
        }.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        let replacements = try overrides(deformedMeshes, skinnedHistory: skinnedHistory)
        let geometryKey = GeometryKey(instances: placements, overrides: replacements, origin: view.worldOrigin,
                                      limit: view.maximumAxisOffsetMeters, mask: view.visibilityMask)
        let oldGeometry = geometry
        let changed = oldGeometry?.key != geometryKey
        // Primitive ordinals only correspond across a vertex-only update.
        // A different placement, layer set, origin or clipping limit resets.
        let canReproject = changed && skinnedHistory && oldGeometry?.key.instances == placements &&
            oldGeometry?.key.origin == view.worldOrigin && oldGeometry?.key.mask == view.visibilityMask &&
            oldGeometry?.key.limit == view.maximumAxisOffsetMeters
        if changed {
            let resolvedMeshes = meshes.map { input in
                SceneRenderMesh(identifier: input.identifier, mesh: replacements[input.identifier] ?? input.mesh)
            }
            let data = try SceneTraceGeometry(meshes: resolvedMeshes, snapshot: snapshot, view: view,
                                              opacity: opacity, extendedGeometry: extendedGeometry)
            let buffers = try [upload(data.nodes), upload(data.triangles), upload(data.materials), upload(data.texels)]
            geometry = Geometry(key: geometryKey, buffers: buffers, triangles: data.triangles.count / 8)
        }
        guard let geometry else { throw RenderError.resources }
        let rotation = simd_quatf(vector: pose.orientation.xyzw)
        let projection = view.projection
        let tangent = tan(projection.verticalFieldOfViewRadians * 0.5)
        let camera = [Row(eye, projection.nearPlaneMeters), Row(rotation.act([1,0,0]), tangent * projection.aspectRatio),
                      Row(rotation.act([0,1,0]), tangent), Row(rotation.act([0,0,-1]), projection.farPlaneMeters)]
        let sun = view.directionalLight
        let lights = snapshot.lightsByView[viewID] ?? []
        // Worst case: every primary and secondary ray visits the entire
        // tree, then tests a shadow ray for the sun and each selected light.
        let bounces = diffuse ? (secondBounce ? 2 : 1) : 0
        let samples = reflections ? (stableReflections ? 4 : 1) : 0
        let paneRay = reflections && (!opacity.isEmpty || (glazing && snapshot.glazing != nil)) ? 1 : 0
        let traversals = opacity.isEmpty ? 1 : 9
        let paths = (1 + bounces + samples + paneRay) * (traversals + 1 + lights.count) + (samples == 4 ? 1 : 0)
        // Preserve the original command budget. Larger workloads use disjoint
        // scanline bands with a completion fence before any neighborhood reads.
        let nodes = SceneTraceGeometry.nodeCount(geometry.triangles)
        let visitsPerRow = width * nodes * paths
        let rows = min(height, 150_000_000_000 / visitsPerRow)
        let extended = outputWidth != width || bounces > 1 || samples > 1 || paneRay > 0
        let maxBands = native4K ? 256 : (extended || !opacity.isEmpty ? 16 : 1)
        guard rows > 0, height <= rows * maxBands else { throw SceneSnapshotRendererError.invalidBudget }
        let sky = snapshot.atmospheres[viewID]
        var lighting = [Row(sun?.directionTowardLight ?? [0,1,0], sun?.intensity ?? 0),
                        Row(sun?.linearColor ?? .zero, Float(lights.count)),
                        Row(sky?.linearHazeColor ?? .zero, sky?.wetness ?? 0),
                        Row(Float(nodes), spatialFilter ? 1 : 0, diffuse ? 1 : 0, reflections ? 1 : 0),
                        Row(0, 0, sky?.usesWetnessMask == true ? 1 : 0, sky?.reflectsWetSurfaces == true ? 1 : 0)]
        for selection in lights {
            let light = selection.light
            let cone = light.spotCone
            lighting += [Row(selection.localPosition, light.rangeMeters), Row(light.linearColor, light.intensity),
                         Row(cone?.direction ?? .zero, cone?.outerCosine ?? -1), Row(cone?.innerCosine ?? 0,0,0,0)]
        }
        let transport = lighting.count
        var glass = [Row](repeating: .zero, count: 4)
        if glazing, let sheet = snapshot.glazing, sheet.visibilityMask & view.visibilityMask != 0 {
            guard let lo = sheet.minimum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                  let hi = sheet.maximum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                  simd_abs(lo).max() <= 65_536, simd_abs(hi).max() <= 65_536
            else { throw SceneSnapshotRendererError.invalidView }
            glass = [Row(lo, sheet.openingFraction), Row(hi, sheet.absorption),
                     Row(sheet.upper, 0), Row(sheet.lower, 0)]
        }
        lighting.append(Row(Float(bounces), Float(samples), glass[1].x > glass[0].x ? 1 : 0, 0))
        lighting += glass
        let quality = Row(opacity.isEmpty ? 0 : 1, denoiseReflections ? 1 : 0,
                          skinnedHistory ? 1 : 0, edgeAntialiasing ? 1 : 0)
        lighting.append(quality)
        var decision = TemporalHistoryContract.frameDecision(previous: prior?.key, current: key)
        if decision == .framesCompatible, let prior {
            if prior.frame == .max || snapshot.frameIdentifier != prior.frame + 1 {
                decision = .currentFrameOnly(.skippedFrame)
            } else if (changed && !canReproject) || prior.lighting != lighting || camera[1].w != prior.camera[1].w ||
                        camera[2].w != prior.camera[2].w || camera[0].w != prior.camera[0].w || camera[3].w != prior.camera[3].w {
                decision = .currentFrameOnly(.streamedSceneChanged)
            }
        }
        let slot = 1 - (prior?.slot ?? 1)
        let sample = Row(jitter.x,jitter.y,0,0)
        var uniforms = camera + lighting
        let deforming = canReproject && decision == .framesCompatible
        uniforms[4 + transport + 5].z = deforming ? 1 : 0
        uniforms[8].x = jitter.x
        uniforms[8].y = jitter.y
        uniforms[7].y = Float(seed % 4096)
        func submit(_ command: any MTLCommandBuffer) throws {
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw RenderError.resources }
        }
        func encode(_ command: any MTLCommandBuffer, _ pipeline: any MTLComputePipelineState, _ parameters: [Row],
                    _ buffers: [any MTLBuffer], _ textures: [any MTLTexture],
                    columns: Int, rows: Int) throws {
            guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.resources }
            encoder.setComputePipelineState(pipeline)
            parameters.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
            for (index, buffer) in buffers.enumerated() { encoder.setBuffer(buffer, offset: 0, index: index+1) }
            for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
            encoder.dispatchThreads(MTLSize(width: columns, height: rows, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            encoder.endEncoding()
        }
        let components = [direct, hits[slot], irradiance, weight, reflection]
        let previousTriangles = oldGeometry?.buffers[1] ?? geometry.buffers[1]
        for y in stride(from: 0, to: height, by: rows) {
            guard let band = queue.makeCommandBuffer() else { throw RenderError.resources }
            uniforms[4 + transport].w = Float(y)
            try encode(band, trace, uniforms, geometry.buffers + [previousTriangles], components + [mirrors[slot], motion],
                       columns: width, rows: min(height-y, rows))
            try submit(band)
        }
        guard let command = queue.makeCommandBuffer() else { throw RenderError.resources }
        try encode(command, filter, [lighting[3], quality], [], components + [raw], columns: width, rows: height)
        var previous = prior?.camera ?? (camera + [sample])
        previous[4].z = decision == .framesCompatible ? 1 : 0
        previous[4].w = 32
        previous += [Row(eye, samples == 4 ? 1 : 0),
                     Row(jitter.x, jitter.y, deforming ? 1 : 0, edgeAntialiasing ? 1 : 0)]
        try encode(command, resolve, previous, [],
                   [raw, hits[slot], colors[1-slot], hits[1-slot], colors[slot], mirrors[slot], mirrors[1-slot], motion],
                   columns: outputWidth, rows: outputHeight)
        try submit(command)
        var pixels = [SIMD4<Float16>](repeating: .zero, count: outputWidth * outputHeight)
        pixels.withUnsafeMutableBytes {
            colors[slot].getBytes($0.baseAddress!, bytesPerRow: outputWidth * 8,
                                  from: MTLRegionMake2D(0,0,outputWidth,outputHeight), mipmapLevel: 0)
        }
        history = History(key: key, frame: snapshot.frameIdentifier, camera: camera + [sample], lighting: lighting, slot: slot)
        return Result(pixels: pixels, history: decision, triangles: geometry.triangles)
    }
}
