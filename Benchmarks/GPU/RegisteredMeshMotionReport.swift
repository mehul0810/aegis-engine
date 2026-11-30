import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

enum RegisteredMotionComparison {
    case encodings, staticProjection, staticHistory, staticSubpixel

    var label: String {
        switch self {
        case .encodings: "Unpacked → packed"
        case .staticProjection: "Registered only → static and registered"
        case .staticHistory: "Mixed projection → mixed sampled history"
        case .staticSubpixel: "Strict → conservative subpixel static history"
        }
    }
}

/// Matched serial comparison of registered motion modes on the same scene.
func runRegisteredMeshMotionReport(comparison: RegisteredMotionComparison = .encodings) throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    let meshVertices: [SIMD3<Float>] = [[-0.65, -0.65, 0], [0.65, -0.65, 0], [0.65, 0.65, 0], [-0.65, 0.65, 0]]
    let handle = SceneMeshResourceTable.Handle(rawValue: 1)
    guard let mesh = SceneMesh(vertices: meshVertices.map { .init(position: $0, normal: [0, 0, 1]) },
                               indices: [0, 1, 2, 0, 2, 3], linearColor: [0.8, 0.3, 0.1]),
          let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]) else { throw RenderError.resources }
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, meshTable: table)
    let warmup = 12, frames = 120
    print("\(device.name), \(warmup) warmup pairs + \(frames) measured alternating pairs. Twelve registered rigid meshes.")
    for (width, height) in [(1280, 720), (3840, 2160)] {
        try runRegisteredMotionResolution(renderer: renderer, handle: handle, width: width, height: height,
                                          warmup: warmup, frames: frames, comparison: comparison)
    }
}

private func runRegisteredMotionResolution(renderer: StreetRenderer, handle: SceneMeshResourceTable.Handle,
                                            width: Int, height: Int, warmup: Int, frames: Int,
                                            comparison: RegisteredMotionComparison) throws {
    typealias Diagnostic = RegisteredMeshMotionDiagnostic
    let encodings: [Diagnostic.SurfaceEncoding]
    switch comparison {
    case .encodings: encodings = [.unpackedReference, .packed]
    case .staticProjection: encodings = [.packed, .packed]
    case .staticHistory, .staticSubpixel: encodings = [.unpackedReference, .unpackedReference]
    }
    let device = renderer.device
    guard let plan = OffscreenFramePlan(width: width, height: height, maximumBufferBytes: device.maxBufferLength,
                                         budgetBytes: 112 * 1024 * 1024) else { throw RenderError.resources }
    let logicalBytes = encodings.map { $0.logicalBytesPerPixel * width * height }
    let total = plan.estimatedTotalBytes + logicalBytes.reduce(0, +)
    let recommended = device.recommendedMaxWorkingSetSize
    let comparesStaticHistory = comparison == .staticHistory || comparison == .staticSubpixel
    let totalBudget = (comparesStaticHistory ? 640 : 576) * 1024 * 1024
    guard total <= totalBudget, recommended == 0 || UInt64(total) <= recommended / 4 else {
        throw RenderError.badCommand("Matched history targets exceed the offscreen comparison budget")
    }
    let diagnostics = try encodings.enumerated().map { index, encoding in
        try Diagnostic(device: device, width: width, height: height, encoding: encoding,
                       includeStaticProjections: comparesStaticHistory || (comparison == .staticProjection && index == 1),
                       validateStaticHistory: comparison == .staticSubpixel || (comparison == .staticHistory && index == 1),
                       staticHistorySampling: comparison == .staticSubpixel && index == 1 ? .conservativeSubpixel : .strictNearest)
    }
    let bindings = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    let pass = bindings.makeScenePass()
    pass.depthAttachment.storeAction = .store
    let z: Float = comparison == .encodings ? 90 : -1
    var previous = [Diagnostic.Frame?](repeating: nil, count: diagnostics.count)
    var gpu = [[Double]](repeating: [], count: diagnostics.count)
    var cpu = [[Double]](repeating: [], count: diagnostics.count)
    for index in 0..<(warmup + frames) {
        let step = Float(index % 16)
        let cameraShift = sin(step * .pi / 8) * 0.75
        let placements = try (0..<12).map { actor -> BoxSceneSnapshot.MeshPlacement in
            let x = Float(actor % 4) * 1.6 - 2.4
            let y = Float(actor / 4) * 1.6 + 0.6
            let heading = sin(step * .pi / 8 + Float(actor) * 0.2) * 0.17
            guard let placement = BoxSceneSnapshot.MeshPlacement(translation: [x + cameraShift * 0.3, y, z],
                                                                  headingRadians: heading, resource: handle,
                                                                  actorID: .init(rawValue: UInt64(actor + 1)))
            else { throw RenderError.resources }
            return placement
        }
        guard let snapshot = BoxSceneSnapshot(eye: [cameraShift, 2.3, z + 8], target: [0, 2.3, z],
                                               boxes: [], meshPlacements: placements) else { throw RenderError.resources }
        for variant in index.isMultiple(of: 2) ? [0, 1] : [1, 0] {
            let start = ProcessInfo.processInfo.systemUptime
            guard let command = renderer.queue.makeCommandBuffer(),
                  let frame = renderer.encodeRegisteredMeshMotion(snapshot: snapshot, pass: pass, command: command,
                                                                   diagnostic: diagnostics[variant],
                                                                   previous: previous[variant])
            else { throw RenderError.badCommand("Could not encode matched mesh history workload") }
            let end = ProcessInfo.processInfo.systemUptime
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed, command.gpuEndTime > command.gpuStartTime else {
                throw RenderError.badCommand("Matched mesh history workload did not complete with GPU timing")
            }
            previous[variant] = frame
            if index >= warmup {
                gpu[variant].append((command.gpuEndTime - command.gpuStartTime) * 1000)
                cpu[variant].append((end - start) * 1000)
            }
        }
    }
    print("\(width) × \(height) offscreen SDR; both variants share the scene targets. \(comparison.label).")
    print("Logical diagnostic bytes \(logicalBytes[0]) → \(logicalBytes[1]); \(total) logical bytes across both variants and shared bindings.")
    for (name, samples) in [("Full command GPU", gpu), ("CPU command creation and encode", cpu)] {
        guard let before = FrameStatistics(milliseconds: samples[0]),
              let after = FrameStatistics(milliseconds: samples[1]) else { throw RenderError.resources }
        print(String(format: "%@ p50/p95 ms %.4f/%.4f → %.4f/%.4f", name,
                     before.medianMilliseconds, before.p95Milliseconds, after.medianMilliseconds, after.p95Milliseconds))
    }
}
