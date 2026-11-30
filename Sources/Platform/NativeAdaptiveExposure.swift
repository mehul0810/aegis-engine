import AegisCore
import AegisMetal
import Metal

/// One owner, one outstanding reading. Rendering can continue while the meter is busy.
final class NativeAdaptiveExposure {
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
        if meter.encode(source: source, command: command) {
            elapsedSinceReading = 0
            acceptsPending = true
        }
    }

    func abandon(_ command: any MTLCommandBuffer) {
        if meter.abandonUnsubmitted(command) { acceptsPending = false }
    }
}
