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
        let schedule = try StreetOffscreenPass.plan(hdr: hdr, readback: true)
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
    }
}
