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
    public let outputWidth, outputHeight: Int
    private let trace, filter, resolve: any MTLComputePipelineState
    private let raw, direct, irradiance, weight, reflection: any MTLTexture
    private let colors, hits, mirrors: [any MTLTexture]
    private var geometry: Geometry?
    private var history: History?

    public init(device: any MTLDevice, meshes: [SceneRenderMesh], width: Int, height: Int,
                reconstructionScale: Int = 1) throws {
        guard (1...2).contains(reconstructionScale), (1...1024).contains(width), (1...1024).contains(height), width * height <= 524_288,
              (1...64).contains(meshes.count),
              meshes.reduce(0, { $0 + $1.mesh.logicalByteCount }) <= 48 * 1024 * 1024
        else { throw SceneSnapshotRendererError.invalidBudget }
        guard let queue = device.makeCommandQueue() else { throw RenderError.resources }
        self.device = device
        self.queue = queue
        self.width = width
        self.height = height
        outputWidth = width * reconstructionScale
        outputHeight = height * reconstructionScale
        self.meshes = meshes
        func pipeline(_ resource: String, _ name: String) throws -> any MTLComputePipelineState {
            guard let url = Bundle.module.url(forResource: resource, withExtension: "metal",
                                               subdirectory: "PostProcessing") else { throw RenderError.resources }
            let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
            guard let function = library.makeFunction(name: name) else { throw RenderError.resources }
            return try device.makeComputePipelineState(function: function)
        }
        trace = try pipeline("SceneTrace", "scene_trace")
        filter = try pipeline("SceneTrace", "scene_trace_filter")
        resolve = try pipeline("SceneTraceResolve", "scene_trace_resolve")
        func texture(_ format: MTLPixelFormat, scale: Int = 1) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width * scale, height: height * scale, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .shared
            guard let result = device.makeTexture(descriptor: d) else { throw RenderError.resources }
            return result
        }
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
    private func overrides(_ inputs: [SceneRenderMesh]) throws -> [SceneRenderIdentifier: SceneMesh] {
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
                       deformedMeshes: [SceneRenderMesh] = []) throws -> Result {
        let prior = history
        history = nil
        guard let view = snapshot.views.first(where: { $0.identifier == viewID }),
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
            guard let resolved = instance.pose(at: snapshot.interpolationAlpha) else {
                throw SceneSnapshotRendererError.invalidPose
            }
            return SceneRenderInstance(identifier: instance.identifier, entityIdentifier: instance.entityIdentifier,
                meshIdentifier: instance.meshIdentifier, previousPose: resolved, currentPose: resolved)
        }.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        let replacements = try overrides(deformedMeshes)
        let geometryKey = GeometryKey(instances: placements, overrides: replacements, origin: view.worldOrigin,
                                      limit: view.maximumAxisOffsetMeters, mask: view.visibilityMask)
        let changed = geometry?.key != geometryKey
        if changed {
            let resolvedMeshes = meshes.map { input in
                SceneRenderMesh(identifier: input.identifier, mesh: replacements[input.identifier] ?? input.mesh)
            }
            let data = try SceneTraceGeometry(meshes: resolvedMeshes, snapshot: snapshot, view: view)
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
        let paneRay = glazing && snapshot.glazing != nil && reflections ? 1 : 0
        let paths = (1 + bounces + samples + paneRay) * (2 + lights.count) + (samples == 4 ? 1 : 0)
        // Preserve the original command budget. Larger workloads use disjoint
        // scanline bands with a completion fence before any neighborhood reads.
        let visitsPerRow = width * (geometry.triangles * 2 - 1) * paths
        let rows = min(height, 150_000_000_000 / visitsPerRow)
        let extended = outputWidth != width || bounces > 1 || samples > 1 || paneRay > 0
        guard rows > 0, height <= rows * (extended ? 16 : 1) else { throw SceneSnapshotRendererError.invalidBudget }
        let sky = snapshot.atmospheres[viewID]
        var lighting = [Row(sun?.directionTowardLight ?? [0,1,0], sun?.intensity ?? 0),
                        Row(sun?.linearColor ?? .zero, Float(lights.count)),
                        Row(sky?.linearHazeColor ?? .zero, sky?.wetness ?? 0),
                        Row(Float(geometry.triangles * 2 - 1), spatialFilter ? 1 : 0, diffuse ? 1 : 0, reflections ? 1 : 0),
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
        var decision = TemporalHistoryContract.frameDecision(previous: prior?.key, current: key)
        if decision == .framesCompatible, let prior {
            if prior.frame == .max || snapshot.frameIdentifier != prior.frame + 1 {
                decision = .currentFrameOnly(.skippedFrame)
            } else if changed || prior.lighting != lighting || camera[1].w != prior.camera[1].w ||
                        camera[2].w != prior.camera[2].w || camera[0].w != prior.camera[0].w || camera[3].w != prior.camera[3].w {
                decision = .currentFrameOnly(.streamedSceneChanged)
            }
        }
        let slot = 1 - (prior?.slot ?? 1)
        let sample = Row(jitter.x,jitter.y,0,0)
        var uniforms = camera + lighting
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
        for y in stride(from: 0, to: height, by: rows) {
            guard let band = queue.makeCommandBuffer() else { throw RenderError.resources }
            uniforms[4 + transport].w = Float(y)
            try encode(band, trace, uniforms, geometry.buffers, components + [mirrors[slot]],
                       columns: width, rows: min(height-y, rows))
            try submit(band)
        }
        guard let command = queue.makeCommandBuffer() else { throw RenderError.resources }
        try encode(command, filter, [lighting[3]], [], components + [raw], columns: width, rows: height)
        var previous = prior?.camera ?? (camera + [sample])
        previous[4].z = decision == .framesCompatible ? 1 : 0
        previous[4].w = 32
        previous += [Row(eye, samples == 4 ? 1 : 0), sample]
        try encode(command, resolve, previous, [],
                   [raw, hits[slot], colors[1-slot], hits[1-slot], colors[slot], mirrors[slot], mirrors[1-slot]],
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
