import AegisCore
import AegisMetal
import Metal
import Foundation

struct MeterWorkBudget {
    private var recoveryFrames = 0

    mutating func reduce(thermal: ProcessInfo.ThermalState, lowPower: Bool,
                         allocated: UInt64, recommended: UInt64) -> Bool {
        let tight = recommended > 0 && allocated >= recommended - recommended / 8
        if tight || lowPower || thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            recoveryFrames = 60
        } else if recoveryFrames > 0 {
            recoveryFrames -= 1
        }
        return recoveryFrames > 0
    }
}

/// One owner, one outstanding reading. Rendering can continue while the meter is busy.
final class NativeAdaptiveExposure {
    private let adaptiveWork = ProcessInfo.processInfo.environment["AEGIS_ADAPTIVE_METER"] == "1"
    private var budget = MeterWorkBudget()
    private let meter: HDRLuminanceMeter
    private var adaptation: ExposureAdaptation
    private var dimensions: SIMD2<Int>?
    private var acceptsPending = false
    private var elapsedSinceReading: Float = 0

    init(queue: any MTLCommandQueue, adaptation: ExposureAdaptation) throws {
        meter = try HDRLuminanceMeter(queue: queue, sampling: .stratified)
        self.adaptation = adaptation
    }

    func reset() {
        adaptation.reset()
        acceptsPending = false
        elapsedSinceReading = 0
    }

    func exposure(width: Int, height: Int, elapsed: Float?) -> ToneMapPass.Exposure? {
        let size = SIMD2(width, height)
        if dimensions != size {
            reset()
            dimensions = size
        }
        if acceptsPending, let elapsed, elapsed.isFinite, elapsed > 0 {
            elapsedSinceReading = min(0.1, elapsedSinceReading + elapsed)
        }
        if let reading = meter.takeReading() {
            if acceptsPending {
                adaptation.update(luminance: reading.medianLuminance, elapsedSeconds: elapsedSinceReading)
            }
            acceptsPending = false
            elapsedSinceReading = 0
        }
        return ToneMapPass.Exposure(stops: adaptation.stops)
    }

    func sample(source: any MTLTexture, command: any MTLCommandBuffer) {
        let process = ProcessInfo.processInfo
        let device = command.device
        let reduced = adaptiveWork && budget.reduce(
            thermal: process.thermalState, lowPower: process.isLowPowerModeEnabled,
            allocated: UInt64(device.currentAllocatedSize), recommended: device.recommendedMaxWorkingSetSize)
        if meter.encode(source: source, command: command, reducedWork: reduced) {
            elapsedSinceReading = 0
            acceptsPending = true
        }
    }

    func abandon(_ command: any MTLCommandBuffer) {
        if meter.abandonUnsubmitted(command) { acceptsPending = false }
    }
}
