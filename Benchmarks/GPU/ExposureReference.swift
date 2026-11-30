import AegisCore
import AegisMetal
import Foundation
import Metal

func runExposureReference() throws {
    let width = 1280, height = 720
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let plan = OffscreenFramePlan(width: width, height: height, maximumBufferBytes: device.maxBufferLength,
                                         budgetBytes: 24 * 1024 * 1024, hdr: true),
          var adaptation = ExposureAdaptation(),
          let initial = ToneMapPass.Exposure(stops: adaptation.stops) else { throw RenderError.resources }
    let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    guard let radiance = targets.radiance else { throw RenderError.resources }
    let meter = try HDRLuminanceMeter(queue: queue)
    let resolve = try ToneMapPass(device: device, style: .pbrNeutral(exposure: initial))
    var gpuTimes: [Double] = []
    var checkpoints: [[String: Any]] = []

    let sequence: [(name: String, luminance: Double, frames: Int, expectedStops: Float, expectedGray: Int)] = [
        ("dim", 0.045, 32, 2, 105), ("black", 0, 2, 2, 0), ("bright", 0.72, 32, -2, 105),
    ]
    for phase in sequence {
        let clear = MTLRenderPassDescriptor()
        clear.colorAttachments[0].texture = radiance
        clear.colorAttachments[0].loadAction = .clear
        clear.colorAttachments[0].storeAction = .store
        clear.colorAttachments[0].clearColor = MTLClearColor(red: phase.luminance, green: phase.luminance,
                                                              blue: phase.luminance, alpha: 1)
        guard let setup = queue.makeCommandBuffer(), let encoder = setup.makeRenderCommandEncoder(descriptor: clear)
        else { throw RenderError.resources }
        encoder.endEncoding()
        setup.commit()
        setup.waitUntilCompleted()
        guard setup.status == .completed else { throw RenderError.resources }

        for frame in 0..<phase.frames {
            let capture = frame == phase.frames - 1
            guard let exposure = ToneMapPass.Exposure(stops: adaptation.stops),
                  let command = queue.makeCommandBuffer(), meter.encode(source: radiance, command: command),
                  resolve.encode(source: radiance, output: targets.output, command: command, exposureOverride: exposure)
            else { throw RenderError.resources }
            if capture { try targets.encodeReadback(command) }
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed, let reading = meter.takeReading(),
                  reading.sampledPixels == 256, reading.validPixels == 256 else { throw RenderError.resources }
            adaptation.update(luminance: reading.medianLuminance, elapsedSeconds: 1.0 / 30.0)
            let gpuMS = (command.gpuEndTime - command.gpuStartTime) * 1000
            guard gpuMS.isFinite, gpuMS > 0 else { throw RenderError.resources }
            if !capture && frame >= 4 { gpuTimes.append(gpuMS) }
        }

        let pixel = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
        guard abs(adaptation.stops - phase.expectedStops) < 0.01,
              abs(Int(pixel[0]) - phase.expectedGray) <= 2, pixel[0] == pixel[1], pixel[1] == pixel[2], pixel[3] == 255
        else { throw RenderError.badCommand("Exposure did not settle at the expected gray point for \(phase.name)") }
        checkpoints.append(["phase": phase.name, "stops": adaptation.stops, "outputGray": Int(pixel[0])])
    }
    guard let stats = FrameStatistics(milliseconds: gpuTimes) else { throw RenderError.resources }
    let report: [String: Any] = [
        "device": device.name, "width": width, "height": height, "meterSamples": 256, "checkpoints": checkpoints,
        "meterAndResolveMedianMS": stats.medianMilliseconds, "meterAndResolveP95MS": stats.p95Milliseconds,
        "timedCommands": gpuTimes.count,
    ]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}
