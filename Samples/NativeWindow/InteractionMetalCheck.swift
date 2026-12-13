import AegisCore
import AegisMetal
import Metal

/// Same-frame readbacks of the lab at rest and across a cell boundary. Keep the
/// sphere and camera fixed so only the simulated box can change the pixels.
@MainActor
func verifyInteractionMetal() throws {
    let width = 640, height = 360, rowBytes = width * 4
    let id = SnapshotLabScene.viewID
    let simulation = try InteractionSimulation()
    let renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb, meshes: SnapshotLabScene.makeMeshes())
    let targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
                                                   width: width, height: height)
    guard let readback = renderer.device.makeBuffer(length: rowBytes * height, options: .storageModeShared)
    else { throw SceneSnapshotRendererError.resourceAllocation }

    func snapshot() throws -> RenderSceneSnapshot {
        guard let value = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
            frameIdentifier: simulation.tickCount, elapsedSeconds: 0, interactivePose: simulation.pose)
        else { throw SnapshotLabSceneError.invalidFixture }
        return value
    }

    func draw(_ scene: RenderSceneSnapshot, index: SceneSnapshotCameraIndex?, expectIndex: Bool,
              expectedInstances: Int = 3) throws -> [UInt32] {
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let stats = try renderer.encodeScheduled(snapshot: scene, viewIdentifier: id, renderTargets: targets,
            pass: targets.makeRenderPassDescriptor(), frame: frame, cameraIndex: index)
        guard stats.usedCameraIndex == expectIndex, stats.submittedInstances == expectedInstances else {
            throw InteractionSimulation.Failure.verificationFailed
        }
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                destinationBytesPerImage: rowBytes * height)
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw InteractionSimulation.Failure.verificationFailed }
        return Array(UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt32.self),
                                         count: width * height))
    }

    let initial = try snapshot()
    guard let index = renderer.makeCameraIndex(snapshot: initial, viewIdentifier: id)
    else { throw SnapshotLabSceneError.invalidFixture }
    let first = try draw(initial, index: nil, expectIndex: false)
    guard try draw(initial, index: index, expectIndex: true) == first else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    for tick in 0..<30 { try simulation.step(launch: tick == 0) }
    let moved = try snapshot()
    let second = try draw(moved, index: nil, expectIndex: false)
    guard simulation.cell == 2, try draw(moved, index: index, expectIndex: false) == second,
          let replacement = renderer.makeCameraIndex(snapshot: moved, viewIdentifier: id),
          try draw(moved, index: replacement, expectIndex: true) == second else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    let changed = first.indices.filter { first[$0] != second[$0] }
    guard changed.count > 100, changed.allSatisfy({ $0 % width > width / 2 }) else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    guard let pedestrian = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
        frameIdentifier: simulation.tickCount, elapsedSeconds: Double(simulation.tickCount) / 60,
        interactivePose: simulation.pose, pedestrianPosition: simulation.pedestrianPosition,
        pedestrianWalking: simulation.pedestrianWalking,
                    pedestrianYaw: simulation.pedestrianYaw) else { throw SnapshotLabSceneError.invalidFixture }
    // Retain the same sphere rotation as the base snapshot for a matched readback.
    guard let matched = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
        frameIdentifier: simulation.tickCount, elapsedSeconds: Double(simulation.tickCount) / 60,
        interactivePose: simulation.pose) else { throw SnapshotLabSceneError.invalidFixture }
    let without = try draw(matched, index: nil, expectIndex: false)
    let with = try draw(pedestrian, index: nil, expectIndex: false, expectedInstances: 9)
    let pedestrianPixels = with.indices.filter { with[$0] != without[$0] }
    guard pedestrianPixels.count > 100, pedestrianPixels.contains(where: { $0 % width < width / 2 }) else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    print("Snapshot interaction Metal check passed. Changed pixels: \(changed.count)")
}
