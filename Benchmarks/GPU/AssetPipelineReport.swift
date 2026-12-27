import AegisAssets
import AegisCore
import AegisMetal
import CryptoKit
import Dispatch
import Foundation
import Metal
import simd

private enum AssetPipelineError: Error, CustomStringConvertible {
    case invalidExtension, changedAsset, invalidPreview, missingTiming, meshBudget(Int)

    var description: String {
        switch self {
        case .invalidExtension: "The asset report expects a .gltf or .glb source."
        case .changedAsset: "Equivalent compilation or static pack decoding produced a different asset."
        case .invalidPreview: "The asset could not be submitted or did not change the preview pixels."
        case .missingTiming: "The asset report did not receive valid timing samples."
        case let .meshBudget(bytes): "The registered mesh exceeds the requested logical budget of \(bytes) bytes."
        }
    }
}

private struct AssetTiming: Encodable {
    let medianMS: Double
    let p95MS: Double
    let samples: Int

    init(_ values: [Double]) throws {
        guard let statistics = FrameStatistics(milliseconds: values) else { throw AssetPipelineError.missingTiming }
        medianMS = statistics.medianMilliseconds
        p95MS = statistics.p95Milliseconds
        samples = values.count
    }
}

private struct AssetMemoryTrace: Encodable {
    let beforeRenderers: MetalMemorySample
    let emptyRendererLive: MetalMemorySample
    let bothRenderersLive: MetalMemorySample
    let afterPreview: MetalMemorySample
    var afterRelease: MetalMemorySample?
}

private struct AssetReport: Encodable {
    let schemaVersion = 1
    let sourceFormat: String
    var planarLOD: Bool?
    let inputBytes: Int
    let jsonBytes: Int
    let binaryBytes: Int
    let logicalMeshBytes: Int
    let logicalMeshBudgetBytes: Int
    let shareIdenticalTextures: Bool
    let shareMaterialPipelines: Bool
    let pipelineRequests: Int
    let pipelineCreations: Int
    let pipelineVariants: [String]
    let pipelineInventoryTruncated: Bool
    let firstSceneWallMS: Double
    let firstSceneGPUMS: Double
    let repeatSceneWallMS: [Double]
    let previewSHA256: String
    let orbitSHA256: String
    let orbitWallMS: [Double]
    let repeatedOrbitWallMS: [Double]
    let textureRequests: Int
    let textureUploads: Int
    let logicalTextureUploadedBytes: Int
    let vertices: Int
    let triangles: Int
    let materials: Int
    let compileV5: AssetTiming
    let decodeV5: AssetTiming
    let decodeBinary: AssetTiming
    let device: String
    let emptyRendererStartupMS: Double
    let loadedRendererStartupMS: Double
    let registeredMeshSetup: SceneMeshUploadTiming
    let emptyRendererAllocationDeltaBytes: Int
    let loadedRendererAllocationDeltaBytes: Int
    let previewWidth: Int
    let previewHeight: Int
    let visibleChangedPixels: Int
    let previewGPUCommand: AssetTiming
    let previewCPUEncode: AssetTiming
    var memory: AssetMemoryTrace
}

private func measured<T>(_ run: () throws -> T) rethrows -> (T, Double) {
    let start = DispatchTime.now().uptimeNanoseconds
    let result = try run()
    return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
}

func runAssetPipelineReport(path: String, shareIdenticalTextures: Bool, shareMaterialPipelines: Bool,
                            logicalByteBudget: Int, planarLOD: Bool = false) throws {
    let fileExtension = URL(fileURLWithPath: path).pathExtension.lowercased()
    guard fileExtension == "gltf" || fileExtension == "glb" else { throw AssetPipelineError.invalidExtension }
    let input = try StaticGLTFCompileCommand.readBounded(path: path)
    let glb = fileExtension == "glb"
    func compile(_ data: Data) throws -> Data {
        if planarLOD {
            return try GLTFStaticMeshCompiler.compilePlanarLOD(data, isGLB: glb, binaryOutput: false)
        }
        return try glb ? GLTFStaticMeshCompiler.compileGLB(data) : GLTFStaticMeshCompiler.compile(data)
    }
    let json = try compile(input)
    let mesh = try StaticMeshPack.decode(json)
    let handle = SceneMeshResourceTable.Handle(rawValue: 1)
    guard let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)],
                                             shareIdenticalTextures: shareIdenticalTextures,
                                             measureUploadTiming: true, logicalByteBudget: logicalByteBudget,
                                             shareMaterialPipelines: shareMaterialPipelines) else {
        throw AssetPipelineError.meshBudget(logicalByteBudget)
    }
    let binary = try StaticMeshPack.encodeBinary(mesh)
    guard try StaticMeshPack.decode(binary) == mesh else { throw AssetPipelineError.changedAsset }

    var compileTimes: [Double] = []
    var jsonTimes: [Double] = []
    var binaryTimes: [Double] = []
    for sample in 0..<16 {
        let (recompiled, compileTime) = try measured { try compile(input) }
        let (jsonMesh, jsonTime) = try measured { try StaticMeshPack.decode(json) }
        let (binaryMesh, binaryTime) = try measured { try StaticMeshPack.decode(binary) }
        guard recompiled == json, jsonMesh == mesh, binaryMesh == mesh else { throw AssetPipelineError.changedAsset }
        if sample >= 4 {
            compileTimes.append(compileTime)
            jsonTimes.append(jsonTime)
            binaryTimes.append(binaryTime)
        }
    }

    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    var report = try autoreleasepool {
        try measureAssetRendering(device: device, sourceFormat: fileExtension, inputBytes: input.count,
                                  jsonBytes: json.count, binaryBytes: binary.count, mesh: mesh,
                                  compileTimes: compileTimes, jsonTimes: jsonTimes, binaryTimes: binaryTimes,
                                  table: table, handle: handle)
    }
    if planarLOD { report.planarLOD = true }
    report.memory.afterRelease = MetalMemorySample(device: device)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(report), as: UTF8.self))
}

private func measureAssetRendering(
    device: MTLDevice, sourceFormat: String, inputBytes: Int, jsonBytes: Int, binaryBytes: Int, mesh: SceneMesh,
    compileTimes: [Double], jsonTimes: [Double], binaryTimes: [Double],
    table: SceneMeshResourceTable, handle: SceneMeshResourceTable.Handle
) throws -> AssetReport {
    let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                              playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
    let beforeRenderers = MetalMemorySample(device: device)
    let (baseline, emptyStartup) = try measured {
        try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout)
    }
    let emptyRendererLive = MetalMemorySample(device: device)
    let (renderer, loadedStartup) = try measured {
        try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout, meshTable: table)
    }
    let bothRenderersLive = MetalMemorySample(device: device)
    guard let registeredMeshSetup = renderer.meshUploadTiming else { throw AssetPipelineError.missingTiming }
    // Keep the first renderer live through the second allocation observation.
    withExtendedLifetime(baseline) {}

    var lower = mesh.vertices[0].position
    var upper = lower
    for vertex in mesh.vertices {
        lower = simd_min(lower, vertex.position)
        upper = simd_max(upper, vertex.position)
    }
    let center = (lower + upper) * 0.5
    let extent = simd_reduce_max(upper - lower)
    let centerLimit = 2040 / max(1, simd_reduce_max(simd_abs(center)))
    let scale = min(64, 4 / extent, centerLimit)
    let offset = -center * scale
    let size = 256
    guard let placement = BoxSceneSnapshot.MeshPlacement(translation: offset, uniformScale: scale, resource: handle),
          let scene = BoxSceneSnapshot(eye: [3, 2, 6], target: .zero, boxes: [], meshPlacements: [placement]),
          let empty = BoxSceneSnapshot(eye: scene.eye, target: scene.target, boxes: [], meshPlacements: []),
          let plan = OffscreenFramePlan(width: size, height: size, maximumBufferBytes: device.maxBufferLength,
                                        budgetBytes: 2 * 1024 * 1024) else { throw AssetPipelineError.invalidPreview }
    let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)

    func draw(_ snapshot: BoxSceneSnapshot, readback: Bool) throws -> (Double, Double) {
        guard let command = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
        let pass = targets.makeScenePass()
        let (encoded, cpuTime) = measured { renderer.encode(snapshot: snapshot, aspect: 1, pass: pass, command: command) }
        guard encoded else { throw AssetPipelineError.invalidPreview }
        if readback { try targets.encodeReadback(command) }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw AssetPipelineError.invalidPreview }
        let gpuTime = (command.gpuEndTime - command.gpuStartTime) * 1000
        guard gpuTime.isFinite, gpuTime > 0 else { throw AssetPipelineError.missingTiming }
        return (cpuTime, gpuTime)
    }

    // First draw of this renderer. No attempt to flush OS/driver caches.
    let (first, firstWall) = try measured { try draw(scene, readback: true) }
    let meshPixels = Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
    var repeated = [Double]()
    for _ in 0..<12 {
        let (_, wall) = try measured { try draw(scene, readback: true) }
        guard meshPixels == Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
        else { throw AssetPipelineError.invalidPreview }
        repeated.append(wall)
    }
    // An identical camera excursion twice, including readback on each draw.
    // Keep hashes instead of buffering the sequence. This is independent of
    // the original steady-state no-readback measurements below.
    func orbit() throws -> (String, [Double]) {
        var digest = SHA256()
        var wallTimes = [Double]()
        for step in 0..<12 {
            guard let view = BoxSceneSnapshot(eye: [3 - Float(step) * 0.25, 2, 6], target: .zero,
                                              boxes: [], meshPlacements: [placement]) else {
                throw AssetPipelineError.invalidPreview
            }
            let (_, wall) = try measured { try draw(view, readback: true) }
            digest.update(data: Data(bytes: targets.readback.contents(), count: plan.readbackBytes))
            wallTimes.append(wall)
        }
        return (digest.finalize().map { String(format: "%02x", $0) }.joined(), wallTimes)
    }
    let firstOrbit = try orbit()
    let secondOrbit = try orbit()
    guard firstOrbit.0 == secondOrbit.0 else { throw AssetPipelineError.invalidPreview }
    _ = try draw(empty, readback: true)
    let emptyPixels = Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
    let visible = stride(from: 0, to: meshPixels.count, by: 4).reduce(into: 0) { count, index in
        if !meshPixels[index..<(index + 4)].elementsEqual(emptyPixels[index..<(index + 4)]) { count += 1 }
    }
    guard visible > 0 else { throw AssetPipelineError.invalidPreview }

    var cpuTimes: [Double] = []
    var gpuTimes: [Double] = []
    for sample in 0..<16 {
        let (cpu, gpu) = try draw(scene, readback: false)
        if sample >= 4 { cpuTimes.append(cpu); gpuTimes.append(gpu) }
    }
    let afterPreview = MetalMemorySample(device: device)
    withExtendedLifetime((renderer, targets, emptyPixels, meshPixels)) {}

    return try AssetReport(
        sourceFormat: sourceFormat, inputBytes: inputBytes, jsonBytes: jsonBytes, binaryBytes: binaryBytes,
        logicalMeshBytes: table.estimatedLogicalBytes, logicalMeshBudgetBytes: table.logicalByteBudget,
        shareIdenticalTextures: table.shareIdenticalTextures, shareMaterialPipelines: table.shareMaterialPipelines,
        pipelineRequests: renderer.meshPipelines.requests, pipelineCreations: renderer.meshPipelines.creations,
        pipelineVariants: renderer.meshPipelines.variants, pipelineInventoryTruncated: renderer.meshPipelines.inventoryTruncated,
        firstSceneWallMS: firstWall, firstSceneGPUMS: first.1,
        repeatSceneWallMS: repeated, previewSHA256: SHA256.hash(data: meshPixels).map { String(format: "%02x", $0) }.joined(),
        orbitSHA256: firstOrbit.0, orbitWallMS: firstOrbit.1, repeatedOrbitWallMS: secondOrbit.1,
        textureRequests: renderer.meshTextureUploads.requests, textureUploads: renderer.meshTextureUploads.uploads,
        logicalTextureUploadedBytes: renderer.meshTextureUploads.logicalUploadedBytes, vertices: mesh.vertices.count, triangles: mesh.indices.count / 3,
        materials: mesh.materials.count, compileV5: AssetTiming(compileTimes), decodeV5: AssetTiming(jsonTimes),
        decodeBinary: AssetTiming(binaryTimes), device: device.name, emptyRendererStartupMS: emptyStartup,
        loadedRendererStartupMS: loadedStartup, registeredMeshSetup: registeredMeshSetup,
        emptyRendererAllocationDeltaBytes: emptyRendererLive.metalAllocatedBytes - beforeRenderers.metalAllocatedBytes,
        loadedRendererAllocationDeltaBytes: bothRenderersLive.metalAllocatedBytes - emptyRendererLive.metalAllocatedBytes,
        previewWidth: size, previewHeight: size, visibleChangedPixels: visible,
        previewGPUCommand: AssetTiming(gpuTimes), previewCPUEncode: AssetTiming(cpuTimes),
        memory: AssetMemoryTrace(beforeRenderers: beforeRenderers, emptyRendererLive: emptyRendererLive,
                                 bothRenderersLive: bothRenderersLive, afterPreview: afterPreview)
    )
}
