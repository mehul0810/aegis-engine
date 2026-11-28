import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import Metal

enum BenchmarkError: Error, CustomStringConvertible {
    case invalidArguments, noGeometry, incomplete, budgetExceeded
    var description: String {
        switch self {
        case .invalidArguments: "Usage: aegis-benchmark [width 320…4096] [height 200…2160] [frames 20…1200]"
        case .noGeometry: "Metal readback did not contain the expected rendered geometry."
        case .budgetExceeded: "The requested frame exceeds the lab memory budget or the device buffer limit."
        case .incomplete: "The scripted walk-to-drive route did not reach its destination."
        }
    }
}

func run() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    func integer(_ index: Int, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard index < args.count else { return fallback }
        guard let n = Int(args[index]), range.contains(n) else { throw BenchmarkError.invalidArguments }
        return n
    }
    guard args.count <= 3 else { throw BenchmarkError.invalidArguments }
    let w = try integer(0, default: 1280, range: 320...4096)
    let h = try integer(1, default: 720, range: 200...2160)
    let frames = try integer(2, default: 240, range: 20...1200)
    let fmt = MTLPixelFormat.bgra8Unorm_srgb
    let layout = try StreetPack.bundledLab()
    let renderer = try StreetRenderer(color: fmt, layout: layout)
    let factory = renderer.device
    let profile = RenderDeviceProfile(device: factory)
    // Bound the lab separately from the device-wide recommendation.
    let labBudget = 128 * 1024 * 1024
    guard let plan = OffscreenFramePlan(width: w, height: h, maximumBufferBytes: profile.maximumBufferBytes,
                                       budgetBytes: labBudget)
    else { throw BenchmarkError.budgetExceeded }
    let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
    colorDesc.usage = .renderTarget
    colorDesc.storageMode = .private
    let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                            width: w, height: h, mipmapped: false)
    depthDesc.usage = .renderTarget
    depthDesc.storageMode = .private
    let stride = plan.readbackStride
    guard let color = factory.makeTexture(descriptor: colorDesc),
          let depth = factory.makeTexture(descriptor: depthDesc),
          let readback = factory.makeBuffer(length: plan.readbackBytes, options: .storageModeShared)
    else { throw RenderError.resources }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = color
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = StreetRenderer.sky
    pass.depthAttachment.texture = depth
    pass.depthAttachment.loadAction = .clear
    pass.depthAttachment.storeAction = .dontCare
    pass.depthAttachment.clearDepth = 1

    func render(_ snapshot: SceneSnapshot, copyPixels: Bool) throws -> Double {
        guard let command = renderer.queue.makeCommandBuffer(),
              renderer.encode(scene: snapshot, aspect: Float(w) / Float(h), pass: pass, command: command)
        else { throw RenderError.resources }
        if copyPixels {
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0,y: 0,z: 0),
                      sourceSize: .init(width: w,height: h,depth: 1), to: readback, destinationOffset: 0,
                      destinationBytesPerRow: stride, destinationBytesPerImage: plan.readbackBytes)
            blit.endEncoding()
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else {
            throw RenderError.badCommand(command.error?.localizedDescription ?? "unknown")
        }
        return (command.gpuEndTime - command.gpuStartTime) * 1000
    }

    func samplePixels() -> [UInt32] {
        let p = readback.contents().assumingMemoryBound(to: UInt32.self)
        return (0..<20).flatMap { y in
            (0..<30).map { x in p[((2*y+1)*h/40)*(stride/4) + (2*x+1)*w/60] }
        }
    }

    let repeatableRoute: [SceneSnapshot] = {
        var s = StreetSimulation(layout: layout)
        return (0..<240).map { tick in
            let control = Controls(throttle: tick < 205 ? 1 : 0, interact: tick == 24)
            s.advance(elapsed: 1.0 / 30.0, controls: control)
            return s.snapshot
        }
    }()
    guard repeatableRoute.last?.goalReached == true else { throw BenchmarkError.incomplete }
    _ = try render(repeatableRoute[0], copyPixels: true)
    let first = samplePixels()
    _ = try render(repeatableRoute[130], copyPixels: true)
    let later = samplePixels()
    guard Set(first).count > 24, Set(later).count > 24,
          zip(first, later).filter({ $0.0 != $0.1 }).count > 100 else { throw BenchmarkError.noGeometry }

    for i in 0..<10 { _ = try render(repeatableRoute[i], copyPixels: false) }
    var gpu: [Double] = []
    var wall: [Double] = []
    gpu.reserveCapacity(frames)
    wall.reserveCapacity(frames)
    for i in 0..<frames {
        let start = ProcessInfo.processInfo.systemUptime
        gpu.append(try render(repeatableRoute[i % repeatableRoute.count], copyPixels: false))
        wall.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
    guard let gpuStats = FrameStatistics(milliseconds: gpu), let wallStats = FrameStatistics(milliseconds: wall),
          gpuStats.maxMilliseconds > 0 else { throw RenderError.badCommand("No valid GPU timing") }
    func stats(_ label: String, _ s: FrameStatistics) {
        print(String(format: "%@: median %.2f ms | p95 %.2f | p99 %.2f | max %.2f | over 33.33 ms: %d/%d",
                     label, s.medianMilliseconds, s.p95Milliseconds, s.p99Milliseconds, s.maxMilliseconds,
                     s.overBudget, s.count))
    }
    print("AEGIS native offscreen smoke benchmark | \(factory.name) | \(w)×\(h)")
    print("Offscreen allocation estimate: \(plan.estimatedTotalBytes) bytes (lab cap \(labBudget); device working-set recommendation \(profile.recommendedWorkingSetBytes)).")
    print("Walk → enter → drive → goal: passed. Metal readback: nonempty and changed with view.")
    stats("GPU", gpuStats)
    stats("CPU submission + GPU wait", wallStats)
    print("This is a serial offscreen engineering test, not display cadence, thermal, or production-art proof.")
}

do {
    try run()
} catch {
    print("AEGIS benchmark failed: \(error)")
    exit(1)
}
