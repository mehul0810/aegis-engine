import simd

extension FacialPerformance.Viseme {
    /// Broad visual groups for authored phoneme cues. A consumer supplies
    /// timing and can still author continuous targets for a particular rig.
    public enum Articulation: Sendable {
        case rest, bilabial, openVowel, spreadVowel, roundedVowel, labiodental
    }

    public init(tick: UInt32, articulation: Articulation) {
        let target: (Float, Float, FacialPerformance.LipShape)
        switch articulation {
        case .rest: target = (0, 0, .init())
        case .bilabial: target = (0, 0, .init(press: 1))
        case .openVowel: target = (0.88, 0.08, .init(tongue: 0.38))
        case .spreadVowel: target = (0.38, 0, .init(spread: 1, tongue: 0.76))
        case .roundedVowel: target = (0.48, 0.98, .init(tongue: 0.24))
        case .labiodental: target = (0.12, 0.24, .init(tuck: 1, tongue: 0.14))
        }
        self.init(tick: tick, jaw: target.0, round: target.1, lips: target.2)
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

/// Pose-space response for two links in one coordinate frame. The rest
/// vectors point from proximal to distal. Axial twist alone does not flex
/// the joint. The consumer owns the tissue mask and displacement units.
public struct LimbFlexion: Sendable {
    private let upper, lower: SIMD3<Float>
    private let restCosine: Float

    public init?(proximal: SIMD3<Float>, distal: SIMD3<Float>) {
        guard simd_length_squared(proximal).isNormal, simd_length_squared(distal).isNormal else { return nil }
        upper = simd_normalize(proximal)
        lower = simd_normalize(distal)
        restCosine = simd_dot(upper, lower)
        guard restCosine > 0 else { return nil }
    }

    /// Zero at extension, saturated at a right angle. The rotation is
    /// relative to the neutral pose, expressed in the upper link frame.
    public func activation(relativeRotation: SIMD4<Float>) -> Float? {
        guard abs(simd_length_squared(relativeRotation) - 1) < 1e-5 else { return nil }
        let direction = simd_quatf(vector: relativeRotation).act(lower)
        let t = min(1, max(0, (restCosine - simd_dot(upper, direction)) / restCosine))
        return t * t * (3 - 2 * t)
    }
}

/// Bake normalized, bilateral tissue response for a repeating animation.
/// One warmup cycle makes seeking independent of the last displayed pose.
/// The caller supplies activation rather than skeleton or material identities.
public enum SoftTissueResponse {
    public static func loop(activation: [SIMD2<Float>], ticksPerSecond: Int,
                            angularFrequency: Float) -> [SIMD2<Float>]? {
        guard (2...4096).contains(activation.count), (1...240).contains(ticksPerSecond),
              (1...120).contains(angularFrequency),
              Float(activation.count) * angularFrequency >= 20 * Float(ticksPerSecond),
              activation.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) })
        else { return nil }
        // At least 20 time constants suppress the initial transient.
        var response = DampedResponse3()
        var result = [SIMD2<Float>]()
        result.reserveCapacity(activation.count)
        for cycle in 0...1 {
            for value in activation {
                guard response.advance(toward: [value.x, value.y, 0], angularFrequency: angularFrequency,
                                       seconds: 1 / Float(ticksPerSecond)) else { return nil }
                if cycle == 1 {
                    result.append(simd_clamp(SIMD2(response.value.x, response.value.y), .zero, .one))
                }
            }
        }
        return result
    }
}
