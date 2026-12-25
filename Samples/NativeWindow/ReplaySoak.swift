import AegisMetal
import Metal
import QuartzCore

/// One process, fresh simulations and renderers. One queue survives the drained sessions.
@MainActor
enum ReplaySoak {
    struct CaptureLimit: Error {}
    enum Failure: Error { case memory, deadline, expectedRefusal }

    struct Report: Encodable {
        let matchedCycles, matchedFrames, drainedSessions, refusalAfterCycle: Int
        let elapsedSeconds: Double
        let residentBaselineBytes, residentPeakBytes: UInt64
        let metalBaselineBytes, metalPeakBytes: Int
    }

    /// A nil result lets the caller report the first mismatched lap normally.
    static func run(short: Bool, frames: Int,
                    cycle: (any MTLCommandQueue, Bool) async throws -> Bool) async throws -> Report? {
        let count = short ? 6 : 180
        let midpoint = count / 2
        guard let device = MTLCreateSystemDefaultDevice() else { throw Failure.memory }
        // Measure the device that actually owns the serial replay work.
        guard let queue = device.makeCommandQueue() else { throw Failure.memory }
        guard try await cycle(queue, false) else { return nil }
        await Task.yield()
        guard let baseline = MetalMemorySample.currentResidentBytes(), baseline > 0 else { throw Failure.memory }
        let initialMetal = device.currentAllocatedSize
        var peakRSS = baseline, peakMetal = initialMetal
        let start = CACurrentMediaTime()
        let deadline = start + (short ? 30 : 240)
        func sample() throws {
            guard CACurrentMediaTime() < deadline else { throw Failure.deadline }
            guard let rss = MetalMemorySample.currentResidentBytes(), rss > 0 else { throw Failure.memory }
            peakRSS = max(peakRSS, rss)
            peakMetal = max(peakMetal, device.currentAllocatedSize)
            guard peakRSS - baseline <= 32 << 20, peakMetal - initialMetal <= 4 << 20 else { throw Failure.memory }
        }

        for lap in 1...count {
            try Task.checkCancellation()
            if lap == midpoint + 1 {
                do {
                    _ = try await cycle(queue, true)
                    throw Failure.expectedRefusal
                } catch is CaptureLimit {
                    // Only the intentional post-frame refusal, after successful drain, is expected.
                    await Task.yield()
                    try sample()
                }
            }
            guard try await cycle(queue, false) else { return nil }
            if !short {
                let remaining = Double(lap) - (CACurrentMediaTime() - start)
                if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
            }
            await Task.yield()
            try sample()
        }
        return Report(matchedCycles: count, matchedFrames: count * frames,
            drainedSessions: count + 2, refusalAfterCycle: midpoint, elapsedSeconds: CACurrentMediaTime() - start,
            residentBaselineBytes: baseline, residentPeakBytes: peakRSS,
            metalBaselineBytes: initialMetal, metalPeakBytes: peakMetal)
    }
}
