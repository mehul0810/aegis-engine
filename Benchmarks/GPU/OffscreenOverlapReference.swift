import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import Metal

func runOffscreenOverlapReference() throws {
    let layout = try StreetPack.bundledLab()
    let size = 256
    let budget = 4 * 1024 * 1024
    for hdr in [false, true] {
        let renderer = try StreetRenderer(color: hdr ? ToneMapPass.sceneFormat : ToneMapPass.outputFormat,
                                          layout: layout)
        let resolve = hdr ? try ToneMapPass(device: renderer.device) : nil
        let schedule = try StreetFramePass.plan(hdr: hdr, readback: true)
        guard let allocation = OffscreenFramePlan(width: size, height: size,
                                                  maximumBufferBytes: renderer.device.maxBufferLength,
                                                  budgetBytes: budget, hdr: hdr),
              let gate = renderer.device.makeSharedEvent(),
              let firstCommand = renderer.queue.makeCommandBuffer(),
              let secondCommand = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
        let pool = try StreetOffscreenFramePool(queue: renderer.queue, plan: allocation, capacity: 2, budgetBytes: budget)
        guard let first = pool.acquire(), let second = pool.acquire(), pool.acquire() == nil else {
            throw RenderError.badCommand("Offscreen overlap: expected exactly two slots")
        }
        defer { gate.signaledValue = 1 }

        var simulation = StreetSimulation(layout: layout)
        let start = simulation.snapshot
        for _ in 0..<20 { simulation.advance(elapsed: 1 / 30, controls: Controls(throttle: 1)) }

        func submit(_ ticket: StreetOffscreenFramePool.Ticket, scene: SceneSnapshot,
                    command: any MTLCommandBuffer) throws {
            guard let targets = pool.bindings(for: ticket) else { throw RenderError.resources }
            for pass in schedule.orderedPasses {
                switch pass {
                case .scene:
                    guard renderer.encode(scene: scene, aspect: 1, pass: targets.makeScenePass(), command: command) else {
                        throw RenderError.resources
                    }
                case .toneMap:
                    guard let radiance = targets.radiance, let resolve,
                          resolve.encode(source: radiance, output: targets.output, command: command) else {
                        throw RenderError.resources
                    }
                case .readback: try targets.encodeReadback(command)
                }
            }
            try pool.submit(ticket, command: command)
        }

        firstCommand.encodeWaitForEvent(gate, value: 1)
        try submit(first, scene: start, command: firstCommand)
        try submit(second, scene: simulation.snapshot, command: secondCommand)
        guard pool.readback(for: first) == nil, pool.acquire() == nil else {
            throw RenderError.badCommand("Offscreen overlap: CPU readback exposed while GPU work was gated")
        }

        gate.signaledValue = 1
        firstCommand.waitUntilCompleted()
        secondCommand.waitUntilCompleted()
        guard let firstBuffer = pool.readback(for: first), let secondBuffer = pool.readback(for: second),
              firstBuffer !== secondBuffer, pool.acquire() == nil else {
            throw RenderError.badCommand("Offscreen overlap: both completed captures must retain separate slots")
        }
        let firstPixels = Data(bytes: firstBuffer.contents(), count: firstBuffer.length)
        let secondPixels = Data(bytes: secondBuffer.contents(), count: secondBuffer.length)
        guard Set(firstPixels).count > 24, Set(secondPixels).count > 24, firstPixels != secondPixels else {
            throw RenderError.badCommand("Offscreen overlap: expected two distinct street captures")
        }
        pool.release(first)
        guard let reused = pool.acquire(), pool.readback(for: first) == nil,
              let thirdCommand = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
        renderer.resetCamera()
        try submit(reused, scene: start, command: thirdCommand)
        thirdCommand.waitUntilCompleted()
        guard let repeated = pool.readback(for: reused),
              Data(bytes: repeated.contents(), count: repeated.length) == firstPixels,
              Data(bytes: secondBuffer.contents(), count: secondBuffer.length) == secondPixels else {
            throw RenderError.badCommand("Offscreen overlap: reusing a slot changed captured pixels")
        }
        pool.release(reused)
        pool.release(second)
        print("Offscreen overlap \(hdr ? "HDR + resolve" : "SDR"): two distinct captures, exact reuse parity, "
              + "\(pool.estimatedBytes) logical bytes at \(size)×\(size) for two slots.")
        if !hdr { try checkMeshReplacement(layout: layout, plan: allocation, device: renderer.device) }
    }
}

private func checkMeshReplacement(layout: StreetLayout, plan: OffscreenFramePlan,
                                  device: any MTLDevice) throws {
    let vertices = [
        SceneMesh.Vertex(position: [-1, 0.5, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [1, 0.5, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [0, 2.5, 0], normal: [0, 0, 1]),
    ]
    let handle = SceneMeshResourceTable.Handle(rawValue: 1)
    func table(color: SIMD3<Float>) throws -> SceneMeshResourceTable {
        guard let mesh = SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: color),
              let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]) else {
            throw RenderError.resources
        }
        return table
    }

    let first = try table(color: [1, 0, 0])
    let next = try table(color: [0, 0, 1])
    let budget = first.estimatedLogicalBytes + next.estimatedLogicalBytes
    let session = try StreetMeshReplacementSession(device: device, layout: layout, table: first, budgetBytes: budget)
    let firstTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    let nextTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    guard let placement = BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: handle),
          let snapshot = BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [],
                                         meshPlacements: [placement]),
          let gate = device.makeSharedEvent(), let initial = session.makeCommandBuffer() else {
        throw RenderError.resources
    }
    defer { gate.signaledValue = 1 }
    initial.encodeWaitForEvent(gate, value: 1)
    try session.submit(snapshot, to: firstTargets, command: initial)
    try session.replace(with: next)
    guard let replacement = session.makeCommandBuffer(), session.logicalBytesInUse() == budget else {
        throw RenderError.badCommand("Mesh replacement: old and new tables must both be charged while the first draw waits")
    }
    try session.submit(snapshot, to: nextTargets, command: replacement)
    gate.signaledValue = 1
    initial.waitUntilCompleted()
    replacement.waitUntilCompleted()
    let oldPixels = Data(bytes: firstTargets.readback.contents(), count: plan.readbackBytes)
    let newPixels = Data(bytes: nextTargets.readback.contents(), count: plan.readbackBytes)
    guard initial.status == .completed, replacement.status == .completed,
          oldPixels != newPixels, session.logicalBytesInUse() == next.estimatedLogicalBytes else {
        throw RenderError.badCommand("Mesh replacement: expected distinct captures and only the new charge after completion")
    }
    print("Mesh replacement: \(budget) logical bytes while both tables were live, "
          + "\(next.estimatedLogicalBytes) after completion at \(plan.width)×\(plan.height).")
}
