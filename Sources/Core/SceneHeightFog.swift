import Foundation

/// Analytic exponential density above an authored reference altitude; below
/// the reference the density is constant. Supplies a cheap, representative
/// path to the existing homogeneous SceneAtmosphere renderer.
public struct SceneHeightFog: Equatable, Sendable {
    public let referenceHeightMeters: Double
    public let scaleHeightMeters: Double

    public init?(referenceHeightMeters: Double, scaleHeightMeters: Double) {
        guard referenceHeightMeters.isFinite, (0.1...100_000).contains(scaleHeightMeters) else { return nil }
        self.referenceHeightMeters = referenceHeightMeters
        self.scaleHeightMeters = scaleHeightMeters
    }

    public struct Path: Equatable, Sendable {
        public let startHeight: Double
        public let endHeight: Double
        public let lengthMeters: Double

        public init?(startHeight: Double, endHeight: Double, lengthMeters: Double) {
            guard startHeight.isFinite, endHeight.isFinite, (0...1_000_000).contains(lengthMeters),
                  abs(endHeight - startHeight) <= lengthMeters else { return nil }
            self.startHeight = startHeight
            self.endHeight = endHeight
            self.lengthMeters = lengthMeters
        }
    }

    /// Mean relative density along a straight path, evaluated analytically
    /// in metres. Direction reversal gives the same integral. Separate the
    /// constant-density below-reference segment without sampling particles.
    public func meanDensity(along path: Path) -> Double? {
        let low = min(path.startHeight, path.endHeight) - referenceHeightMeters
        let high = max(path.startHeight, path.endHeight) - referenceHeightMeters
        let span = high - low
        guard low.isFinite, high.isFinite, span.isFinite else { return nil }
        if high <= 0 { return 1 }
        if span == 0 { return exp(-max(0, low) / scaleHeightMeters) }
        let aboveLow = max(0, low)
        let aboveSpan = high - aboveLow
        let scaledSpan = aboveSpan / scaleHeightMeters
        guard scaledSpan.isFinite else { return nil }
        let density = exp(-aboveLow / scaleHeightMeters)
        let average = scaledSpan == 0 ? density : density * (-expm1(-scaledSpan) / scaledSpan)
        let aboveFraction = min(1, max(0, aboveSpan / span))
        return min(1, max(0, (1 - aboveFraction) + aboveFraction * average))
    }

    /// Integrated Beer-Lambert transmission for the authored base extinction.
    public func transmittance(baseExtinction: Double, along path: Path) -> Double? {
        guard (0...1).contains(baseExtinction), let average = meanDensity(along: path) else { return nil }
        return exp(-baseExtinction * average * path.lengthMeters)
    }

    /// Equivalent constant coefficient for the existing view-wide shader, at
    /// this chosen path only. Preserve wet-film, masks, sky and skylight.
    public func fallback(atmosphere: SceneAtmosphere, along path: Path) -> SceneAtmosphere? {
        guard let average = meanDensity(along: path) else { return nil }
        return SceneAtmosphere(linearHazeColor: atmosphere.linearHazeColor,
            extinctionPerMeter: Float(Double(atmosphere.extinctionPerMeter) * average),
            wetness: atmosphere.wetness, reflectsWetSurfaces: atmosphere.reflectsWetSurfaces,
            usesHazeBackground: atmosphere.usesHazeBackground, usesWetnessMask: atmosphere.usesWetnessMask,
            skylight: atmosphere.skylight)
    }
}
