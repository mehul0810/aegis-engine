import simd

extension FacialPerformance.Viseme {
    /// Broad visual groups for authored phoneme cues. A consumer supplies
    /// timing and can still author continuous targets for a particular rig.
    public enum Articulation: Sendable {
        case rest, bilabial, openVowel, spreadVowel, roundedVowel, labiodental
    }

    public init(tick: UInt32, articulation: Articulation) {
        let target: (Float, Float)
        switch articulation {
        case .rest, .bilabial: target = (0, 0)
        case .openVowel: target = (0.88, 0.08)
        case .spreadVowel: target = (0.38, 0)
        case .roundedVowel: target = (0.48, 0.98)
        case .labiodental: target = (0.12, 0.24)
        }
        self.init(tick: tick, jaw: target.0, round: target.1)
    }
}

/// A single pinned guide in a local frame with down along -Y and outward
/// along +Z. The caller supplies wind and inertial deflection targets in
/// metres. Only the guide tip is constrained, not the whole bound mesh.
public struct PinnedSurfaceGuide: Sendable {
    public let length: Float
    public let maximumDeflection: Float
    private let frequency: Float
    private var response = DampedResponse3()
    public private(set) var offset = SIMD3<Float>.zero

    public init?(length: Float, maximumDeflection: Float, angularFrequency: Float) {
        guard (0.001...2).contains(length), maximumDeflection > 0,
              maximumDeflection <= length * 0.75, (1...100).contains(angularFrequency)
        else { return nil }
        self.length = length
        self.maximumDeflection = maximumDeflection
        frequency = angularFrequency
    }

    /// Reset secondary history on a discontinuous move or a new attachment.
    public mutating func reset() {
        response = DampedResponse3()
        offset = .zero
    }

    /// Hold the target over one accepted step. Project out inward motion at
    /// the supporting plane and bound the bend before the spring integrates.
    @discardableResult
    public mutating func advance(lateral: Float, outward: Float, seconds: Float) -> Bool {
        guard (-10...10).contains(lateral), (-10...10).contains(outward),
              seconds > 0, seconds <= 0.1 else { return false }
        var target = SIMD3<Float>(lateral, 0, max(0, outward))
        let distance = simd_length(target)
        if distance > maximumDeflection { target *= maximumDeflection / distance }
        guard response.advance(toward: target, angularFrequency: frequency, seconds: seconds)
        else { return false }
        let tip = response.value
        let vertical = sqrt(max(0, length * length - simd_length_squared(tip)))
        offset = [tip.x, length - vertical, tip.z]
        return true
    }
}
