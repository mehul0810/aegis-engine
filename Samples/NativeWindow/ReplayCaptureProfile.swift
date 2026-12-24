import AegisCore
import AegisMetal
import Darwin
import Metal
import QuartzCore

/// Recycle one staging allocation only after serial completion. Metal can retain
/// references to finished command buffers until the enclosing autorelease pool drains.
@MainActor
struct ReplayReadback {
    let buffer: any MTLBuffer
    let lease: ResourceResidencyLease
    let charge: ResourceResidencyEstimate

    init(route: ContinuityRoute) throws {
        let bytes = 640 * 360 * 4
        guard route.targets.width == 640, route.targets.height == 360,
              let charge = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: 1 << 20)
        else { throw RenderError.resources }
        self.charge = charge
        lease = try route.assets.ledger.admit(charge, to: .staging)
        guard let buffer = route.renderer.device.makeBuffer(length: bytes, options: .storageModeShared),
              buffer.allocatedSize <= charge.estimatedByteCount else { throw RenderError.resources }
        self.buffer = buffer
        buffer.contents().storeBytes(of: UInt8(0), as: UInt8.self)
    }
}

/// Paired serial readback costs, excluding route simulation and file I/O.
@MainActor
final class ReplayCaptureProfile {
    struct Report: Encodable {
        let off, on: Arm
        let sharedReadbackBytes: Int
    }

    struct Arm: Encodable {
        let frames, images, droppedImages: Int
        let processCPUPerFrameMS, wallPerFrameMS, submitP95MS, gpuP95MS: Double
        let sampledFootprintBytes: UInt64
        let sampledMetalBytes, metalGrowthBytes: Int
    }

    // Warm both paths, then reverse the order of each successive pair.
    static let sequence = [false, true, true, false, false, true, true, false, false, true]
    let capture: Bool
    private var submit = [Double]()
    private var gpu = [Double]()
    private var footprint: UInt64 = 0
    private var firstMetal: Int?
    private var metal = 0
    private var cpuSeconds = 0.0
    private var wallSeconds = 0.0
    private var images = 0

    init(capture: Bool) { self.capture = capture }

    private static func processTime() throws -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw RenderError.resources }
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
             + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    func completed(submission: Double, gpuSeconds: Double, device: any MTLDevice) throws {
        let memory = MetalMemorySample(device: device)
        guard gpu.count < 4 * 59, submission.isFinite, submission > 0, gpuSeconds.isFinite, gpuSeconds > 0,
              let bytes = memory.processPhysicalFootprintBytes, bytes > 0, memory.metalAllocatedBytes > 0
        else { throw RenderError.resources }
        submit.append(submission * 1000)
        gpu.append(gpuSeconds * 1000)
        footprint = max(footprint, bytes)
        if firstMetal == nil { firstMetal = memory.metalAllocatedBytes }
        metal = max(metal, memory.metalAllocatedBytes)
    }

    func measure(frames: Int, render: () async throws -> [ReplayStateCheckpoint]) async throws -> [ReplayStateCheckpoint] {
        let before = gpu.count
        let start = CACurrentMediaTime()
        let cpu = try Self.processTime()
        let words = try await render()
        cpuSeconds += try Self.processTime() - cpu
        wallSeconds += CACurrentMediaTime() - start
        guard gpu.count - before == frames, words.count == (capture ? frames * 4 : 0)
        else { throw RenderError.resources }
        images += words.count / 4
        return words
    }

    func report(frames: Int) throws -> Arm {
        let expected = capture ? frames : 0
        guard let firstMetal, let host = FrameStatistics(milliseconds: submit), let device = FrameStatistics(milliseconds: gpu),
              host.count == frames, device.count == frames, images == expected, cpuSeconds > 0, wallSeconds > 0,
              metal - firstMetal <= 1 << 20
        else { throw RenderError.resources }
        return Arm(frames: frames, images: images, droppedImages: expected - images,
                   processCPUPerFrameMS: cpuSeconds * 1000 / Double(frames),
                   wallPerFrameMS: wallSeconds * 1000 / Double(frames),
                   submitP95MS: host.p95Milliseconds, gpuP95MS: device.p95Milliseconds,
                   sampledFootprintBytes: footprint, sampledMetalBytes: metal, metalGrowthBytes: metal - firstMetal)
    }
}
