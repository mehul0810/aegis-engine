import simd

/// A neutral head in bind space, measured in metres. +Y is up, +Z is
/// forward. The two eye centres are ordered by increasing X. The mouth
/// landmark is the centre of the closed lip seam, just behind the vermilion.
/// The caller supplies the fit. These bounds describe this solver only.
public struct PortraitAnatomy: Equatable, Sendable {
    public let negativeEye, positiveEye, mouth: SIMD3<Float>
    public let globeRadius, irisRadius, mouthHalfWidth: Float
    public let lidHalfWidth, upperOpening, lowerOpening: Float
    private var lidProfiles: [[SIMD3<Float>]] = []
    private(set) var medialFoldHeight: Float = 0
    private(set) var tearLine: TearLine?

    static func containsBindPosition(_ p: SIMD3<Float>) -> Bool {
        p.indices.allSatisfy { (-10...10).contains(p[$0]) }
    }

    public init?(negativeEye: SIMD3<Float>, positiveEye: SIMD3<Float>,
                 globeRadius: Float, irisRadius: Float,
                 lidHalfWidth: Float, upperOpening: Float, lowerOpening: Float,
                 mouth: SIMD3<Float>, mouthHalfWidth: Float) {
        let offset = positiveEye - negativeEye
        let lowerFace = mouth - (negativeEye + positiveEye) * 0.5
        guard [negativeEye, positiveEye, mouth].allSatisfy(Self.containsBindPosition),
              (0.042...0.090).contains(offset.x), abs(offset.y) <= 0.008, abs(offset.z) <= 0.012,
              (0.010...0.016).contains(globeRadius), (0.3...0.55).contains(irisRadius / globeRadius),
              (0.70...1.12).contains(lidHalfWidth / globeRadius),
              (0.001...0.008).contains(upperOpening), (0.001...0.008).contains(lowerOpening),
              abs(lowerFace.x) <= 0.016, (-0.11 ... -0.034).contains(lowerFace.y),
              (-0.016...0.065).contains(lowerFace.z), (0.012...0.038).contains(mouthHalfWidth)
        else { return nil }
        self.negativeEye = negativeEye
        self.positiveEye = positiveEye
        self.globeRadius = globeRadius
        self.irisRadius = irisRadius
        self.lidHalfWidth = lidHalfWidth
        self.upperOpening = upperOpening
        self.lowerOpening = lowerOpening
        self.mouth = mouth
        self.mouthHalfWidth = mouthHalfWidth
    }

    /// Optional relief in +Z for the generated margins and their lash roots.
    /// For each eye, sample nine evenly spaced stations from nasal (-1) to
    /// temporal (+1). Each triple holds the open upper, open lower and shared
    /// closed offset, in metres. Measure against the posed skin, in head space.
    /// An optional lower medial fold fills part of the inner corner. It
    /// recedes into the lid margin at closure and never crosses the upper rim.
    public func fittingLids(negative: [SIMD3<Float>], positive: [SIMD3<Float>],
                            medialFoldHeight: Float = 0) -> Self? {
        guard (0...0.0025).contains(medialFoldHeight) else { return nil }
        for row in [negative,positive] {
            guard row.count == 9, row[0].x == row[0].y, row[8].x == row[8].y else { return nil }
            for (index,value) in row.enumerated() {
                guard value.indices.allSatisfy({ (0...0.003).contains(value[$0]) }),
                      index == 0 || simd_reduce_max(abs(value-row[index-1])) <= 0.0016
                else { return nil }
            }
        }
        var fit = self
        fit.lidProfiles = [negative,positive]
        fit.medialFoldHeight = medialFoldHeight
        return fit
    }

    /// Shape the lower tear line in the open eye. Supply the vertical
    /// height (0.24–0.36 mm) and radius of curvature (0.30–0.65 mm)
    /// in metres. Pass zero for both to restore the original rounded rim.
    /// Generate the mesh and evaluate the pose with the same anatomy.
    public func fittingTearLine(heightMetres: Float, radiusMetres: Float) -> Self? {
        var fit = self
        if heightMetres == 0 && radiusMetres == 0 {
            fit.tearLine = nil
            return fit
        }
        guard (0.00024...0.00036).contains(heightMetres),
              (0.00030...0.00065).contains(radiusMetres) else { return nil }
        fit.tearLine = TearLine(height: heightMetres, radius: radiusMetres)
        return fit
    }

    func lidOffset(positive: Bool, upper: Bool, across u: Float, closure: Float) -> Float {
        guard !lidProfiles.isEmpty else { return 0 }
        let row = lidProfiles[positive ? 1 : 0]
        let x = max(0,min(8,4*(1+u)))
        let i = min(7, Int(x))
        let channels = row[i] + (row[i+1]-row[i])*(x-Float(i))
        let open = upper ? channels.x : channels.y
        return open + (channels.z-open)*closure
    }

    public enum Region: Sendable {
        case face, globe, iris, browAndLashes, upperTeeth, lowerTeeth, tongue, lidMargin, eyelashes
    }

    /// Fit the original ball and its pigment shell to concentric surfaces.
    /// Run once in bind space. Keep the UV chart and skin weights unchanged.
    /// A slightly raised cap gives the cornea its own silhouette and normal.
    public func fitEye(_ vertex: SceneMesh.Vertex, iris: Bool) -> SceneMesh.Vertex? {
        let center = eye(for: vertex.position.x)
        let p = vertex.position - center
        let r = simd_length(p)
        guard vertex.tangent == nil, (0.45...1.6).contains(r / globeRadius) else { return nil }
        let n = p / r
        let t = min(1, max(0, (n.z - 0.855) / 0.145))
        let relief = 0.00066 * t * t
        let radial = globeRadius + relief + (iris ? 0.00012 : 0)
        let slope = 0.00132 * t / (0.145 * radial)
        let normal = simd_normalize(n - slope * (SIMD3<Float>(0, 0, 1) - n * n.z))
        return .init(position: center + radial * n, normal: normal, uv: vertex.uv)
    }

    public func eye(for x: Float) -> SIMD3<Float> {
        x < (negativeEye.x + positiveEye.x) * 0.5 ? negativeEye : positiveEye
    }

    /// Both visual axes converge on the same target. Positive pitch is up.
    public func eyeRotation(positive: Bool, pose: PortraitExpression) -> simd_quatf {
        let center = positive ? positiveEye : negativeEye
        let fixation = (negativeEye + positiveEye) * 0.5 + pose.fixation
        let direction = simd_normalize(fixation - center)
        return simd_quatf(from: [0, 0, 1], to: direction)
    }

    /// Travel is evaluated in the same plane for the two rims. A blink
    /// takes precedence over squint, gaze and one-sided expression.
    public func lidMargins(positive: Bool, across: Float, pose: PortraitExpression) -> SIMD2<Float>? {
        guard (-1...1).contains(across) else { return nil }
        let closure = pose.closure(positive: positive)
        let shape = max(0, 1 - across * across)
        let pitch = pose.sample.gaze.y
        let smile = pose.sample.smile
        let upper = upperOpening * (1 - max(0, -pitch) * 0.32 - 0.12 * smile)
        let lower = lowerOpening * (1 - max(0, pitch) * 0.12 - 0.39 * smile)
        let seam = -0.52 * lowerOpening
        let canthus = -0.0012 + across * 0.0006
        return SIMD2<Float>(upper, -lower) * ((1 - closure) * shape)
            + SIMD2<Float>(repeating: seam * shape * closure + canthus * (1 - shape))
    }
}

/// An immutable performance sample. Speech remains on the caller's PCM
/// cursor. Optional unilateral controls augment the original two-track take.
public struct PortraitExpression: Equatable, Sendable {
    public let sample: FacialPerformance.Sample
    public let focusMetres, pupil, asymmetry, squint, tongue, lipPress: Float
    public let unilateralClosure: SIMD2<Float>

    /// A timed lip shape supplies the tongue excursion and a minimum
    /// seal. The tongue argument is the fallback for jaw-only takes.
    public init?(sample: FacialPerformance.Sample, focusMetres: Float = 3,
                 pupil: Float = 0.4, asymmetry: Float = 0, squint: Float = 0,
                 tongue: Float = 0, lipPress: Float = 0,
                 unilateralClosure: SIMD2<Float> = .zero) {
        guard (0.24...100).contains(focusMetres), (0...1).contains(pupil),
              (-1...1).contains(asymmetry), (0...1).contains(squint),
              (0...1).contains(tongue), (0...1).contains(lipPress),
              (0...1).contains(unilateralClosure.x), (0...1).contains(unilateralClosure.y)
        else { return nil }
        self.sample = sample
        self.focusMetres = focusMetres
        self.pupil = pupil
        self.asymmetry = asymmetry
        self.squint = squint
        self.tongue = sample.tongueLift(fallback: tongue)
        self.lipPress = max(sample.lips?.press ?? 0,lipPress)
        self.unilateralClosure = unilateralClosure
    }

    public static let neutral = PortraitExpression(sample: .init(
        gaze: .zero, blink: 0, smile: 0, brow: 0, jaw: 0, round: 0))!

    /// A bilabial seal takes precedence over a simultaneous vowel cue.
    public var jawOpening: Float { sample.jaw * (1 - max(lipPress, sample.blend?.closure ?? 0)) }

    public var fixation: SIMD3<Float> {
        let angles = sample.gaze * SIMD2<Float>(0.44, 0.30)
        let yaw = simd_quatf(angle: angles.x, axis: [0, 1, 0])
        let pitch = simd_quatf(angle: -angles.y, axis: [1, 0, 0])
        return (yaw * pitch).act([0, 0, focusMetres])
    }

    public func closure(positive: Bool) -> Float {
        let side = positive ? unilateralClosure.y : unilateralClosure.x
        return 1 - (1 - max(sample.blink, side)) * (1 - 0.43 * squint)
    }
}
