import Foundation
import simd

/// A relative direct sound path for a mono source and stereo listener.
/// The caller owns geometry, playback, sample rate and source synthesis.
public struct DirectSoundPath: Sendable {
    public let gains: SIMD2<Float>
    public let cutoffHz: Float

    public init?(offsetMeters: SIMD3<Float>, listenerRight: SIMD3<Float>, obstruction: Float) {
        let distance = simd_length(offsetMeters)
        let axis = simd_length(listenerRight)
        guard distance.isFinite, axis.isFinite, axis > 0.0001, (0...1).contains(obstruction) else { return nil }
        // Reduce lateral separation inside the one-metre near field.
        let pan = min(1, max(-1, simd_dot(offsetMeters / max(1, distance), listenerRight / axis)))
        let gain = (1 - 0.8 * obstruction) / max(1, distance)
        gains = SIMD2(sqrt((1-pan)*0.5), sqrt((1+pan)*0.5)) * gain
        cutoffHz = 16000 * exp2(-4 * obstruction)
    }

    /// One persistent filter per source. Smooth pan and attenuation changes
    /// across a block, retaining the last valid output on rejected input.
    public struct Filter: Sendable {
        private var low: Float = 0
        private var gain: SIMD2<Float> = .zero
        public init() {}
        public mutating func render(_ mono: [Float], path: DirectSoundPath,
                                    sampleRate: Int) -> [SIMD2<Float>]? {
            guard (8000...192000).contains(sampleRate), (1...4096).contains(mono.count),
                  mono.allSatisfy({ (-1...1).contains($0) }) else { return nil }
            let alpha = 1 - exp(-2 * Float.pi * path.cutoffHz / Float(sampleRate))
            var stereo: [SIMD2<Float>] = []
            stereo.reserveCapacity(mono.count)
            for (i, sample) in mono.enumerated() {
                low += alpha * (sample - low)
                stereo.append((gain + (path.gains - gain) * (Float(i+1)/Float(mono.count))) * low)
            }
            gain = path.gains
            return stereo
        }
    }
}
