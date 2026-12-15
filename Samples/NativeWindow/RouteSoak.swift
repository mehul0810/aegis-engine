import AegisCore
import AegisMetal
import Darwin
import Foundation
import Metal

/// One bounded timing buffer per pair of native sessions.
@MainActor
final class RouteSoak {
    private var cpu: [Double] = []
    private var gpu: [Double] = []

    func record(cpu: Double, gpu: Double) throws {
        guard cpu.isFinite, cpu > 0, gpu.isFinite, gpu > 0, self.cpu.count < 4096
        else { throw RenderError.badCommand("Invalid soak timing") }
        self.cpu.append(cpu * 1000)
        self.gpu.append(gpu * 1000)
    }

    static func run() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.resources }
        let start = ProcessInfo.processInfo.systemUptime
        for pair in 1...600 {
            let sample = RouteSoak()
            try await ContinuityRoute.sessions(visible: false, soak: sample)
            let usage = MetalMemorySample(device: device)
            guard let footprint = usage.processPhysicalFootprintBytes,
                  let cpu = FrameStatistics(milliseconds: sample.cpu),
                  let gpu = FrameStatistics(milliseconds: sample.gpu)
            else { throw RenderError.resources }
            let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            print("SOAK", pair, elapsed, cpu.count, cpu.p95Milliseconds, cpu.p99Milliseconds,
                  gpu.p95Milliseconds, gpu.p99Milliseconds, footprint, usage.metalAllocatedBytes, descriptors)
            fflush(nil)
            if elapsed >= 300 { return }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw RenderError.badCommand("Soak pair limit")
    }
}
