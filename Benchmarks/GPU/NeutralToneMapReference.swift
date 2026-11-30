import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import Metal

func runNeutralToneMapReference() throws {
    let layout = try StreetPack.bundledLab()
    let renderer = try StreetRenderer(color: ToneMapPass.sceneFormat, layout: layout)
    let device = renderer.device
    guard let exposure = ToneMapPass.Exposure(stops: 0) else { throw RenderError.resources }
    let reference = try ToneMapPass(device: device)
    let neutral = try ToneMapPass(device: device, style: .pbrNeutral(exposure: exposure))
    let snapshot = StreetSimulation(layout: layout).snapshot

    for (width, height) in [(1280, 720), (3840, 2160)] {
        guard let plan = OffscreenFramePlan(width: width, height: height, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 192 * 1024 * 1024, hdr: true) else {
            throw RenderError.resources
        }
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        guard let radiance = targets.radiance, let sceneCommand = renderer.queue.makeCommandBuffer(),
              renderer.encode(scene: snapshot, aspect: Float(width) / Float(height),
                              pass: targets.makeScenePass(), command: sceneCommand) else { throw RenderError.resources }
        sceneCommand.commit()
        sceneCommand.waitUntilCompleted()
        guard sceneCommand.status == .completed else { throw RenderError.resources }

        func resolve(_ pass: ToneMapPass, capture: Bool = false) throws -> Double {
            guard let command = renderer.queue.makeCommandBuffer(),
                  pass.encode(source: radiance, output: targets.output, command: command) else {
                throw RenderError.resources
            }
            if capture { try targets.encodeReadback(command) }
            command.commit()
            command.waitUntilCompleted()
            let ms = (command.gpuEndTime - command.gpuStartTime) * 1000
            guard command.status == .completed, ms.isFinite, ms > 0 else { throw RenderError.resources }
            return ms
        }

        if width == 1280 {
            _ = try resolve(reference, capture: true)
            let original = Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
            _ = try resolve(neutral, capture: true)
            let changed = Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
            guard original != changed else { throw RenderError.badCommand("The neutral resolve did not change the image") }
        }

        var baseline: [Double] = [], candidate: [Double] = []
        for index in 0..<42 {
            let original: Double
            let adjusted: Double
            if index.isMultiple(of: 2) {
                original = try resolve(reference)
                adjusted = try resolve(neutral)
            } else {
                adjusted = try resolve(neutral)
                original = try resolve(reference)
            }
            if index >= 12 {
                baseline.append(original)
                candidate.append(adjusted)
            }
        }
        guard let old = FrameStatistics(milliseconds: baseline), let new = FrameStatistics(milliseconds: candidate)
        else { throw RenderError.resources }
        let report = [
            "referenceMedianMS": old.medianMilliseconds, "referenceP95MS": old.p95Milliseconds,
            "neutralMedianMS": new.medianMilliseconds, "neutralP95MS": new.p95Milliseconds,
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "device": device.name, "width": width, "height": height, "pairs": baseline.count,
            "logicalTargetBytes": plan.estimatedTotalBytes, "resolveGPU": report,
        ], options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }
}
