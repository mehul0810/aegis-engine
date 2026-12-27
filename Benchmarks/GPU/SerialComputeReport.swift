import AegisCore
import AegisMetal
import CryptoKit
import Darwin
import Foundation
import Metal

private typealias Work = LookupVolumeReference

private struct ComputeSlot {
    let rays: any MTLBuffer
    let output: any MTLBuffer

    init(_ device: any MTLDevice) throws {
        guard let rays = device.makeBuffer(length: Work.count * 48, options: .storageModePrivate),
              let output = device.makeBuffer(length: Work.count * 16, options: .storageModeShared) else {
            throw RenderError.resources
        }
        self.rays = rays
        self.output = output
    }
}

private struct Encoding {
    let command: any MTLCommandBuffer
    let workload: Work
    let slot: ComputeSlot
    let start: UInt64
    let submitMS: Double
    let lookupBytes: Int
}

private struct Observation: Encodable {
    let frame: Int
    let fog: Bool
    let sha256: String
    let maximumError: Double
    let submitMS: Double
    let gpuMS: Double
    let observedMS: Double
}

private struct Loadout {
    let queue: any MTLCommandQueue
    let map: HDRLightingLookupPass
    let trace: any MTLComputePipelineState
    let volume: BoxVolumePass
    let atmosphere: SceneAtmosphere
    let slots: [ComputeSlot]

    init(_ queue: any MTLCommandQueue, depth: Int) throws {
        self.queue = queue
        let device = queue.device
        let library = try device.makeLibrary(source: Work.shader, options: nil)
        guard let write = library.makeFunction(name: "illuminate"), let read = library.makeFunction(name: "tracePane"),
              let atmosphere = SceneAtmosphere(linearHazeColor: Work.haze, extinctionPerMeter: 0.125, wetness: 0) else {
            throw RenderError.resources
        }
        map = try HDRLightingLookupPass(queue: queue, kernel: write, width: Work.width, height: Work.height,
                                      maximumTextureBytes: Work.count * 8)
        trace = try device.makeComputePipelineState(function: read)
        volume = try BoxVolumePass(queue: queue, width: Work.width, height: Work.height)
        self.atmosphere = atmosphere
        slots = try (0..<depth).map { _ in try ComputeSlot(device) }
    }

    private func encode(_ item: Work, _ slot: ComputeSlot, wait: (any MTLSharedEvent)? = nil,
                        abandon: Bool = false) throws -> Encoding? {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let command = queue.makeCommandBuffer() else { throw RenderError.resources }
        if let wait { command.encodeWaitForEvent(wait, value: 1) }
        let bytes = withUnsafeBytes(of: UInt32(item.frame)) { Array($0) }
        guard let update = map.encodeUpdate(parameters: item.base, command: command),
              let receipt = map.encodeRead(after: update, command: command, pipeline: trace,
                group: MTLSize(width: 8, height: 8, depth: 1),
                buffers: [.init(slot.rays, index: 0, minimumBytes: Work.count * 48, access: .write)],
                constants: [.init(index: 1, bytes: bytes)]),
              receipt.threads == Work.count, receipt.resourceCount == 2,
              volume.encode(camera: item.camera, minimum: [-1.5, -1, 1], maximum: [1.5, 1, 4],
                atmosphere: atmosphere, enabled: item.fog, rays: slot.rays, output: slot.output, command: command)
        else { throw RenderError.badCommand("Volume dependency rejected") }
        if abandon { return nil }
        command.commit()
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        let lookup = receipt.bindingBytes - max(slot.rays.length, slot.rays.allocatedSize) - bytes.count
        return Encoding(command: command, workload: item, slot: slot, start: start,
                        submitMS: Double(elapsed) / 1e6, lookupBytes: lookup)
    }

    // The only execution policy is caller-ordered submission and drain.
    // Always signal and drain the accepted prefix if this group fails.
    func group(_ items: [Work], gate: (any MTLSharedEvent)? = nil,
               held: (() throws -> Void)? = nil) throws -> [Observation] {
        guard (1...slots.count).contains(items.count) else { throw RenderError.resources }
        var batch: [Encoding] = []
        func finish() {
            if let gate, gate.signaledValue < 1 { gate.signaledValue = 1 }
            for job in batch { job.command.waitUntilCompleted() }
        }
        var drained = false
        defer { if !drained { finish() } }
        for (slot, item) in zip(slots, items) {
            guard let job = try encode(item, slot, wait: gate) else { throw RenderError.resources }
            batch.append(job)
        }
        if let gate {
            guard gate.signaledValue == 0,
                  batch.allSatisfy({ $0.command.status != .completed && $0.command.status != .error })
            else { throw RenderError.badCommand("Missing queued contention") }
            try held?()
        }
        if let gate { gate.signaledValue = 1 }
        // Sample both completions before checking pixels, avoiding CPU reference
        // time in the second command's observed latency.
        let ends = batch.map { job in
            job.command.waitUntilCompleted()
            return DispatchTime.now().uptimeNanoseconds
        }
        drained = true
        return try zip(batch, ends).map { job, end in
            let command = job.command
            guard command.status == .completed, command.gpuStartTime.isFinite,
                  command.gpuStartTime > 0, command.gpuEndTime.isFinite, command.gpuEndTime > command.gpuStartTime,
                  job.lookupBytes > 0, job.lookupBytes <= 256 * 1024,
                  job.slot.rays.allocatedSize + job.slot.output.allocatedSize <= 768 * 1024
            else { throw RenderError.badCommand("Volume completion, time or allocation") }
            let output = job.slot.output
            let error = try job.workload.compare(output)
            let data = Data(bytes: output.contents(), count: Work.count * 16)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return Observation(frame: job.workload.frame, fog: job.workload.fog, sha256: hash,
                               maximumError: error, submitMS: job.submitMS,
                               gpuMS: (command.gpuEndTime - command.gpuStartTime) * 1000,
                               observedMS: Double(end - job.start) / 1e6)
        }
    }

    func controls(_ budget: ResourceResidencyBudget, _ estimate: ResourceResidencyEstimate) throws -> [String] {
        let slot = slots[0]
        let test = Work(frame: 37, fog: true)
        let fallback = Work(frame: 37, fog: false)
        let length = Work.count * 16
        memset(slot.output.contents(), 0x5a, length)
        guard try encode(test, slot, abandon: true) == nil,
              Data(bytes: slot.output.contents(), count: length) == Data(repeating: 0x5a, count: length)
        else { throw RenderError.badCommand("Unsubmitted write") }

        let before = try group([test])[0]
        let clear = try group([fallback])[0]
        let after = try group([test])[0]
        guard before.sha256 == after.sha256, clear.sha256 != before.sha256 else {
            throw RenderError.badCommand("Volume fallback")
        }
        var cases = ["abandon", "clear", "recover"]
        if slots.count == 2 {
            guard let event = queue.device.makeSharedEvent() else { throw RenderError.resources }
            let other = Work(frame: 52, fog: false)
            let alternate = try group([other])[0]
            // Force both slots to prove each write and vary the lighting, so
            // stale pixels and a read of the next update fail independently.
            for idle in slots { memset(idle.output.contents(), 0x5a, length) }
            let pair = try group([test, other], gate: event) {
                let live = budget.snapshot
                guard live.liveLeaseCount == 3 else { throw RenderError.badCommand("Missing charges") }
                do {
                    let unexpected = try budget.admit(estimate, to: .resident)
                    _ = budget.release(unexpected)
                    throw RenderError.badCommand("Unbounded slot admission")
                } catch ResourceResidencyBudgetError.phaseBudgetExceeded(phase: .resident, requiredEstimatedByteCount: _, limit: _) {
                    guard budget.snapshot == live else { throw RenderError.badCommand("Denial changed charges") }
                }
            }
            memset(slot.output.contents(), 0x5a, length)
            guard alternate.sha256 != clear.sha256,
                  pair.map(\.sha256) == [before.sha256, alternate.sha256],
                  try group([test])[0].sha256 == before.sha256 else {
                throw RenderError.badCommand("Recovery after backpressure")
            }
            cases.append("two-held-deny-third-drain-retry")
        }
        return cases
    }
}

private struct Timing: Encodable {
    let p95: Double
    let p99: Double

    init(_ series: [Double]) {
        let sorted = series.sorted()
        p95 = sorted[(series.count * 95 - 1) / 100]
        p99 = sorted[(series.count * 99 - 1) / 100]
    }
}

private struct ComputeRun: Encodable {
    let depth: Int
    let controls: [String]
    let samples: [Observation]
    let submitMS, gpuMS, observedMS: Timing
    let peakLogicalBytes, peakEstimatedBytes, peakLeases, remainingLeases: Int
    let peakSampledMetalBytes: UInt64

    static func measure(_ queue: any MTLCommandQueue, depth: Int) throws -> ComputeRun {
        let total = 256 * 1024 + depth * 768 * 1024
        guard let table = ResourceResidencyEstimate(logicalByteCount: Work.count * 8,
                                                    estimatedByteCount: 256 * 1024),
              let buffers = ResourceResidencyEstimate(logicalByteCount: Work.count * 64,
                                                      estimatedByteCount: 768 * 1024),
              let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
                maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: total,
                maximumInFlightRetirementEstimatedBytes: total, maximumTotalEstimatedBytes: total,
                maximumTotalLogicalBytes: Work.count * (8 + depth * 64), maximumLiveLeaseCount: 4)
        else { throw RenderError.resources }
        let budget = ResourceResidencyBudget(limits: limits)
        let requests = [table] + Array(repeating: buffers, count: depth)
        let leases = try budget.admitBatch(requests.map { .init($0, to: .resident) })
        var controls: [String] = []
        var samples: [Observation] = []
        // Keep charges until all groups (including any submitted prefix) have
        // drained and the autorelease pool owning the resources has gone away.
        do {
            try autoreleasepool {
                let scene = try Loadout(queue, depth: depth)
                controls = try scene.controls(budget, buffers)
                for start in stride(from: 0, to: 128, by: depth) {
                    let group = (start..<(start + depth)).map { Work(frame: $0, fog: $0 % 16 != 8) }
                    let result = try autoreleasepool { try scene.group(group) }
                    budget.record(.init(source: .metalDeviceAllocation,
                                        byteCount: UInt64(queue.device.currentAllocatedSize)))
                    if start >= 8 { samples.append(contentsOf: result) }
                }
            }
        } catch {
            for lease in leases { _ = budget.release(lease) }
            throw error
        }
        for lease in leases { _ = budget.release(lease) }
        let peak = budget.snapshot
        guard samples.count == 120, Set(samples.map(\.sha256)).count == 120,
              peak.peakLiveLeaseCount == depth + 1, peak.liveLeaseCount == 0,
              peak.currentEstimatedByteCount == 0, peak.currentLogicalByteCount == 0,
              peak.peakEstimatedByteCount == total, peak.peakLogicalByteCount == limits.maximumTotalLogicalBytes,
              let metal = peak.peakMetalDeviceAllocationBytes, metal > 0
        else { throw RenderError.badCommand("Compute scene, allocation or drain") }
        return ComputeRun(depth: depth, controls: controls, samples: samples, submitMS: Timing(samples.map(\.submitMS)),
                          gpuMS: Timing(samples.map(\.gpuMS)), observedMS: Timing(samples.map(\.observedMS)),
                          peakLogicalBytes: peak.peakLogicalByteCount, peakEstimatedBytes: peak.peakEstimatedByteCount,
                          peakLeases: peak.peakLiveLeaseCount, remainingLeases: peak.liveLeaseCount,
                          peakSampledMetalBytes: metal)
    }
}

func runSerialComputeReport() throws {
    struct Report: Encodable {
        let device: String
        let width = Work.width, height = Work.height, warmup = 8
        let processPeakRSSBytes: Int64
        let runs: [ComputeRun]
    }

    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
        throw RenderError.unavailable
    }
    let baseline = try ComputeRun.measure(queue, depth: 1)
    let pair = try ComputeRun.measure(queue, depth: 2)
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0, usage.ru_maxrss > 0 else { throw RenderError.resources }
    let report = Report(device: device.name, processPeakRSSBytes: Int64(usage.ru_maxrss), runs: [baseline, pair])
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    print(String(decoding: try encoder.encode(report), as: UTF8.self))
    guard baseline.samples.map(\.sha256) == pair.samples.map(\.sha256),
          report.processPeakRSSBytes < 512 * 1024 * 1024, report.runs.allSatisfy({
              $0.submitMS.p95 < 5 && $0.gpuMS.p95 < 33.34 && $0.observedMS.p99 < 100
          }) else { throw RenderError.badCommand("Compute equivalence or budget") }
}
