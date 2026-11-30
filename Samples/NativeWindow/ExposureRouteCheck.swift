import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal

@MainActor
func runExposureRouteCheck() throws -> Data {
    let size = 128
    let elapsed: Float = 1 / 30
    guard let device = MTLCreateSystemDefaultDevice(),
          let settings = ExposureAdaptation(),
          let zero = ToneMapPass.Exposure(stops: 0),
          let plan = OffscreenFramePlan(width: size, height: size, maximumBufferBytes: device.maxBufferLength,
                                        budgetBytes: 1024 * 1024),
          let dark = BoxSceneSnapshot.Box(center: [-7, 2, 0], size: [14, 12, 0.35],
                                          linearColor: [0.028, 0.028, 0.028]),
          let bright = BoxSceneSnapshot.Box(center: [7, 2, 0], size: [14, 12, 0.35],
                                            linearColor: [0.8, 0.8, 0.8]) else {
        throw RenderError.resources
    }
    // The procedural background is behind both views. Only the two authored
    // walls and the fixed lighting change what the moving camera samples.
    let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                              playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout)
    let automatic = try NativeStreetPassEncoder(path: .meteredPBRNeutral(settings), device: device, queue: renderer.queue)
    let fixed = try NativeStreetPassEncoder(path: .pbrNeutral(exposure: zero), device: device)
    let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    let walls = [dark, bright]

    func snapshot(x: Float) throws -> BoxSceneSnapshot {
        guard let value = BoxSceneSnapshot(eye: [x, 2, 5], target: [x, 2, 0], boxes: walls, meshPlacements: [])
        else { throw RenderError.resources }
        return value
    }

    func draw(_ encoder: NativeStreetPassEncoder, scene: BoxSceneSnapshot, capture: Bool) throws -> Double {
        guard let frame = NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                       drawableTexture: targets.output, device: device),
              let command = renderer.queue.makeCommandBuffer(),
              encoder.encode(renderer: renderer, input: .explicit(scene), frame: frame, slot: 0,
                             command: command, elapsed: elapsed) == .scene else {
            throw RenderError.resources
        }
        if capture { try targets.encodeReadback(command) }
        command.commit()
        command.waitUntilCompleted()
        let duration = (command.gpuEndTime - command.gpuStartTime) * 1000
        guard command.status == .completed, duration.isFinite, duration > 0 else { throw RenderError.resources }
        return duration
    }

    func centerCode() -> Double {
        let pixels = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
        var total = 0
        for row in (size / 2 - 4)..<(size / 2 + 4) {
            for column in (size / 2 - 4)..<(size / 2 + 4) {
                let index = row * plan.readbackStride + column * 4
                total += Int(pixels[index]) + Int(pixels[index + 1]) + Int(pixels[index + 2])
            }
        }
        return Double(total) / (8 * 8 * 3)
    }

    let first = try snapshot(x: -7)
    _ = try draw(automatic, scene: first, capture: true)
    let original = Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
    var checkpoints: [[String: Any]] = []
    var automaticTimes: [Double] = []
    var fixedTimes: [Double] = []
    var maximumBrighten: Float = 0
    var maximumDarken: Float = 0
    var previousStops: Float = 0
    let stages: [(name: String, start: Float, end: Float, frames: Int)] = [
        ("dark", -7, -7, 120), ("outbound", -7, 7, 40), ("bright", 7, 7, 120),
        ("inbound", 7, -7, 40), ("return", -7, -7, 120),
    ]
    var matchedCodes: [(automatic: Double, fixed: Double)] = []
    for stage in stages {
        for frame in 0..<stage.frames {
            let phase = Float(frame + 1) / Float(stage.frames)
            let scene = try snapshot(x: stage.start + (stage.end - stage.start) * phase)
            // Alternate equivalent inputs. Only the final view in a phase needs readback.
            if frame.isMultiple(of: 2) {
                fixedTimes.append(try draw(fixed, scene: scene, capture: false))
                automaticTimes.append(try draw(automatic, scene: scene, capture: false))
            } else {
                automaticTimes.append(try draw(automatic, scene: scene, capture: false))
                fixedTimes.append(try draw(fixed, scene: scene, capture: false))
            }
            guard let stops = automatic.lastAppliedExposureStops else { throw RenderError.resources }
            maximumBrighten = max(maximumBrighten, stops - previousStops)
            maximumDarken = max(maximumDarken, previousStops - stops)
            previousStops = stops
        }

        let end = try snapshot(x: stage.end)
        _ = try draw(fixed, scene: end, capture: true)
        let fixedCode = centerCode()
        _ = try draw(automatic, scene: end, capture: true)
        let automaticCode = centerCode()
        guard let stops = automatic.lastAppliedExposureStops else { throw RenderError.resources }
        maximumBrighten = max(maximumBrighten, stops - previousStops)
        maximumDarken = max(maximumDarken, previousStops - stops)
        previousStops = stops
        matchedCodes.append((automaticCode, fixedCode))
        checkpoints.append(["phase": stage.name, "automaticCenterSRGB": automaticCode,
                            "fixedCenterSRGB": fixedCode, "exposureStops": stops])
    }

    let darkCode = matchedCodes[0]
    let brightCode = matchedCodes[2]
    let returned = matchedCodes[4]
    let fixedGap = brightCode.fixed - darkCode.fixed
    let automaticGap = abs(brightCode.automatic - darkCode.automatic)
    guard fixedGap > 50, automaticGap < fixedGap * 0.5,
          abs(returned.automatic - darkCode.automatic) <= 2,
          maximumBrighten <= 2 * elapsed + 0.001, maximumDarken <= 4 * elapsed + 0.001 else {
        throw RenderError.badCommand("Exposure route mismatch (fixed gap \(fixedGap), metered gap \(automaticGap), "
            + "return delta \(returned.automatic - darkCode.automatic), maximum EV steps \(maximumBrighten)/\(maximumDarken))")
    }
    automatic.resetExposure()
    _ = try draw(automatic, scene: first, capture: true)
    guard original == Data(bytes: targets.readback.contents(), count: plan.readbackBytes),
          let autoTiming = FrameStatistics(milliseconds: automaticTimes),
          let fixedTiming = FrameStatistics(milliseconds: fixedTimes) else {
        throw RenderError.badCommand("Exposure route reset did not match the initial view")
    }
    let result: [String: Any] = [
        "schemaVersion": 1, "device": device.name, "width": size, "height": size, "checkpoints": checkpoints,
        "maximumBrightenStopsPerStep": maximumBrighten, "maximumDarkenStopsPerStep": maximumDarken,
        "fixedGPUMedianMS": fixedTiming.medianMilliseconds, "automaticGPUMedianMS": autoTiming.medianMilliseconds,
        "fixedGPUP95MS": fixedTiming.p95Milliseconds, "automaticGPUP95MS": autoTiming.p95Milliseconds,
        "timedPairs": automaticTimes.count, "resetRestoresPixels": true,
    ]
    return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
}
