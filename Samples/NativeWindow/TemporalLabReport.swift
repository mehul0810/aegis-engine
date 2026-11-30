import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal

private struct NativeTemporalTiming: Encodable {
    let samples: Int
    let p50MS: Double
    let p95MS: Double
    let p99MS: Double

    init(_ values: [Double]) throws {
        guard let summary = FrameStatistics(milliseconds: values) else { throw RenderError.resources }
        samples = values.count
        p50MS = summary.medianMilliseconds
        p95MS = summary.p95Milliseconds
        p99MS = summary.p99Milliseconds
    }
}

private struct NativeTemporalMeasurements {
    var cpu: [Double] = []
    var gpu: [Double] = []
    var wall: [Double] = []

    mutating func add(_ sample: (cpu: Double, gpu: Double, wall: Double)) {
        cpu.append(sample.cpu)
        gpu.append(sample.gpu)
        wall.append(sample.wall)
    }

    func report() throws -> NativeTemporalMode {
        try .init(cpuCommandAndEncode: NativeTemporalTiming(cpu), gpuCommand: NativeTemporalTiming(gpu),
                  serialWall: NativeTemporalTiming(wall))
    }
}

private struct NativeTemporalMode: Encodable {
    let cpuCommandAndEncode: NativeTemporalTiming
    let gpuCommand: NativeTemporalTiming
    let serialWall: NativeTemporalTiming
}

private struct NativeTemporalResolution: Encodable {
    let width: Int
    let height: Int
    let hdrOnly: NativeTemporalMode
    let temporal: NativeTemporalMode
    let hdrOnlyLogicalBytes: Int
    let temporalLogicalBytes: Int
    let sharedTargetLogicalBytes: Int
    let memoryBefore: MetalMemorySample
    let memoryAfterHDRSetup: MetalMemorySample
    let memoryAfterWarmup: MetalMemorySample
    let memoryAfterTiming: MetalMemorySample
    var memoryAfterTeardown: MetalMemorySample?
    let contributedPixels: Int
    let outputPixels: Int
    let resetContributedPixels: Int
}

private struct NativeTemporalReport: Encodable {
    let schemaVersion = 1
    let device: String
    let warmupPairs = 12
    let measuredPairs = 120
    let resolutions: [NativeTemporalResolution]
}

@MainActor
func runNativeTemporalReport() throws -> Data {
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    var resolutions: [NativeTemporalResolution] = []
    for (width, height) in [(1280, 720), (3840, 2160)] {
        var report = try autoreleasepool { try measureNativeTemporal(device: device, width: width, height: height) }
        report.memoryAfterTeardown = MetalMemorySample(device: device)
        resolutions.append(report)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(NativeTemporalReport(device: device.name, resolutions: resolutions))
}

@MainActor
private func measureNativeTemporal(device: any MTLDevice, width: Int, height: Int) throws -> NativeTemporalResolution {
    let before = MetalMemorySample(device: device)
    let scene = try TemporalLab.scene()
    let material = try TemporalLab.material()
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: TemporalLab.layout,
                                       frontageMaterial: material, meshTable: scene.meshTable)
    guard let plan = OffscreenFramePlan(width: width, height: height, maximumBufferBytes: device.maxBufferLength,
                                        budgetBytes: 128 * 1024 * 1024) else { throw RenderError.resources }
    let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    let control = try NativeStreetPassEncoder(path: .linearHDRToSDR, device: device, queue: renderer.queue)
    let temporal = try NativeStreetPassEncoder(path: .linearHDRToSDR, device: device, queue: renderer.queue,
                                               enableTemporalReference: true)
    let route = try (0..<12).map { index -> BoxSceneSnapshot in
        let step = min(index, 12 - index)
        guard let frame = TemporalLab.snapshot(position: -0.68 + Float(step) * 0.34) else { throw RenderError.resources }
        return frame
    }

    func draw(_ encoder: NativeStreetPassEncoder, snapshot: BoxSceneSnapshot,
              maskReadback: (any MTLBuffer)? = nil) throws -> (cpu: Double, gpu: Double, wall: Double) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let command = renderer.queue.makeCommandBuffer(),
              let frame = NativeStreetFrameAttachments(pass: targets.makeScenePass(), drawableTexture: targets.output,
                                                       device: device),
              encoder.encode(renderer: renderer, input: .explicit(snapshot), frame: frame, slot: 0,
                             command: command, elapsed: 1 / 60) == .scene else { throw RenderError.resources }
        if let maskReadback {
            guard let mask = encoder.temporalContribution, let copy = command.makeBlitCommandEncoder() else {
                throw RenderError.resources
            }
            copy.copy(from: mask, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: width, height: height, depth: 1), to: maskReadback, destinationOffset: 0,
                      destinationBytesPerRow: width * 2, destinationBytesPerImage: width * height * 2)
            copy.endEncoding()
        }
        let encoded = ProcessInfo.processInfo.systemUptime
        command.commit()
        command.waitUntilCompleted()
        let end = ProcessInfo.processInfo.systemUptime
        let gpu = (command.gpuEndTime - command.gpuStartTime) * 1000
        guard command.status == .completed, gpu.isFinite, gpu > 0 else { throw RenderError.badCommand("Native temporal timing unavailable") }
        return ((encoded - start) * 1000, gpu, (end - start) * 1000)
    }

    _ = try draw(control, snapshot: route[0])
    let afterHDRSetup = MetalMemorySample(device: device)
    var controlSamples = NativeTemporalMeasurements(), temporalSamples = NativeTemporalMeasurements()
    var afterWarmup = afterHDRSetup
    for index in 0..<132 {
        let snapshot = route[index % route.count]
        let first = index.isMultiple(of: 2) ? control : temporal
        let last = index.isMultiple(of: 2) ? temporal : control
        let firstSample = try draw(first, snapshot: snapshot)
        let lastSample = try draw(last, snapshot: snapshot)
        if index == 11 { afterWarmup = MetalMemorySample(device: device) }
        if index >= 12 {
            controlSamples.add(first === control ? firstSample : lastSample)
            temporalSamples.add(first === temporal ? firstSample : lastSample)
        }
    }
    guard let logicalBytes = temporal.temporalLogicalBytes else {
        throw RenderError.badCommand("Native temporal report ran through a fallback path")
    }
    let afterTiming = MetalMemorySample(device: device)
    let pixels = width * height
    guard let readback = device.makeBuffer(length: pixels * 2, options: .storageModeShared) else {
        throw RenderError.resources
    }
    func countContributions() -> Int {
        let values = readback.contents().bindMemory(to: UInt16.self, capacity: pixels)
        return UnsafeBufferPointer(start: values, count: pixels).reduce(0) { $0 + ($1 == 1 ? 1 : 0) }
    }
    temporal.resetTemporalHistory()
    _ = try draw(temporal, snapshot: route[0], maskReadback: readback)
    let resetCount = countContributions()
    _ = try draw(temporal, snapshot: route[1], maskReadback: readback)
    let contributed = countContributions()
    guard resetCount == 0, contributed > 0 else {
        throw RenderError.badCommand("Native temporal report has no usable history or retained samples across reset")
    }
    return try NativeTemporalResolution(width: width, height: height, hdrOnly: controlSamples.report(),
                                         temporal: temporalSamples.report(), hdrOnlyLogicalBytes: pixels * 8,
                                         temporalLogicalBytes: logicalBytes, sharedTargetLogicalBytes: plan.estimatedTotalBytes,
                                         memoryBefore: before, memoryAfterHDRSetup: afterHDRSetup, memoryAfterWarmup: afterWarmup,
                                         memoryAfterTiming: afterTiming, contributedPixels: contributed, outputPixels: pixels,
                                         resetContributedPixels: resetCount)
}
