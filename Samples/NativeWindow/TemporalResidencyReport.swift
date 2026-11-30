import AegisMetal
import AegisPlatform
import Foundation
import Metal

private struct TemporalResidencyPhase: Encodable {
    let cycle: Int
    let width: Int
    let height: Int
    let logicalTemporalBytes: Int
    let firstFrameUsedHistory: Bool
    let secondFrameUsedHistory: Bool
    let memory: MetalMemorySample
}

private struct TemporalResidencySnapshot: Encodable {
    let requestedDelayMS: Int
    let elapsedMS: Double
    let memory: MetalMemorySample
}

private struct TemporalResidencyReport: Encodable {
    let schemaVersion = 1
    let device: String
    let beforeSetup: MetalMemorySample
    let afterSetup: MetalMemorySample
    let sharedOutputLogicalBytes: Int
    let phases: [TemporalResidencyPhase]
    let afterTeardown: [TemporalResidencySnapshot]
}

@MainActor
func runTemporalResidencyReport() async throws -> Data {
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    let before = MetalMemorySample(device: device)
    let (afterSetup, targetBytes, phases) = try autoreleasepool { try temporalResizeCycles(device: device) }
    let teardown = ProcessInfo.processInfo.systemUptime
    var settled: [TemporalResidencySnapshot] = []
    var previousDelay = 0
    for delay in [0, 100, 500, 1500] {
        if delay > previousDelay { try await Task.sleep(for: .milliseconds(delay - previousDelay)) }
        settled.append(TemporalResidencySnapshot(requestedDelayMS: delay,
                                                  elapsedMS: (ProcessInfo.processInfo.systemUptime - teardown) * 1000,
                                                  memory: MetalMemorySample(device: device)))
        previousDelay = delay
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(TemporalResidencyReport(device: device.name, beforeSetup: before, afterSetup: afterSetup,
                                                       sharedOutputLogicalBytes: targetBytes, phases: phases,
                                                       afterTeardown: settled))
}

@MainActor
private func temporalResizeCycles(device: any MTLDevice) throws -> (MetalMemorySample, Int, [TemporalResidencyPhase]) {
    let scene = try TemporalLab.scene()
    guard let moved = TemporalLab.snapshot(position: -0.34) else { throw RenderError.resources }
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: TemporalLab.layout,
                                       frontageMaterial: TemporalLab.material(), meshTable: scene.meshTable)
    let encoder = try NativeStreetPassEncoder(path: .linearHDRToSDR, device: device, queue: renderer.queue,
                                               enableTemporalReference: true)
    let plans = try [(1280, 720), (3840, 2160)].map { width, height in
        guard let plan = OffscreenFramePlan(width: width, height: height, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 128 * 1024 * 1024) else { throw RenderError.resources }
        return plan
    }
    // Keep the two output/depth sets live throughout. The only size-dependent
    // allocation being replaced in the loop is the temporal target set.
    let outputs = try plans.map { try StreetOffscreenBindings.allocate(plan: $0, device: device) }
    let afterSetup = MetalMemorySample(device: device)
    let sharedBytes = plans.reduce(0) { $0 + $1.estimatedTotalBytes }

    func draw(_ snapshot: BoxSceneSnapshot, targets: StreetOffscreenBindings) throws -> Bool {
        guard let frame = NativeStreetFrameAttachments(pass: targets.makeScenePass(), drawableTexture: targets.output,
                                                       device: device),
              let command = renderer.queue.makeCommandBuffer(),
              encoder.encode(renderer: renderer, input: .explicit(snapshot), frame: frame, slot: 0,
                             command: command, elapsed: 1 / 60) == .scene else { throw RenderError.resources }
        let paired = encoder.usedTemporalPreviousFrame
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw RenderError.badCommand("Native temporal resize command failed") }
        return paired
    }

    var phases: [TemporalResidencyPhase] = []
    for cycle in 0..<4 {
        for targets in outputs {
            let phase = try autoreleasepool {
                let first = try draw(scene.snapshot, targets: targets)
                let paired = try draw(moved, targets: targets)
                guard !first, paired, let logicalBytes = encoder.temporalLogicalBytes else {
                    throw RenderError.badCommand("Temporal resize did not reset and re-pair history")
                }
                return TemporalResidencyPhase(cycle: cycle, width: targets.output.width, height: targets.output.height,
                                              logicalTemporalBytes: logicalBytes, firstFrameUsedHistory: first,
                                              secondFrameUsedHistory: paired, memory: MetalMemorySample(device: device))
            }
            phases.append(phase)
        }
    }
    return (afterSetup, sharedBytes, phases)
}
