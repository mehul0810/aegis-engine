import Foundation
import simd

/// One rectangular water patch. Y is up. All positions and depths are in metres.
/// The caller chooses the patch and its lifetime, and owns collision with the bed.
public struct WaterSurface: Sendable {
    public static let maximumWaves = 8

    /// An authored travelling wave. Period is measured at a fixed world location.
    public struct Wave: Sendable {
        fileprivate let gradient: SIMD2<Double>
        fileprivate let amplitude: Double
        fileprivate let period: UInt64
        fileprivate let phase: Double

        public init?(direction: SIMD2<Double>, wavelength: Double, amplitude: Double,
                     periodMilliseconds: UInt64, phaseRadians: Double = 0) {
            let length = simd_length(direction)
            guard length.isFinite, length >= 1e-6, (0.25...10_000).contains(wavelength),
                  (0...20).contains(amplitude), (250...120_000).contains(periodMilliseconds),
                  abs(phaseRadians) <= 2 * Double.pi else { return nil }
            gradient = (direction / length) * (2 * Double.pi / wavelength)
            self.amplitude = amplitude
            period = periodMilliseconds
            phase = phaseRadians
        }
    }

    public struct Sample: Equatable, Sendable {
        public let position: WorldPosition
        public let normal: SIMD3<Double>
        /// Material surface velocity in metres per second, including tide and advection.
        public let velocity: SIMD3<Double>
        public let depth: Double
        /// Signed displacement from the query point to the surface along +Y.
        public let heightAbovePoint: Double

        /// Archimedes lift plus linear drag for a small upright box centered on the
        /// query point. The physics owner applies gravity separately. Nil rejects
        /// invalid inputs or bed penetration. Dry boxes receive zero force.
        public func forceNewtons(boxSize: SIMD3<Double>, bodyVelocity: SIMD3<Double>,
                                 density: Double = 1_000, dragPerSecond: Double = 2) -> SIMD3<Double>? {
            guard (0.01...10).contains(boxSize.x), (0.01...10).contains(boxSize.y),
                  (0.01...10).contains(boxSize.z), simd_length(bodyVelocity) <= 200,
                  (1...2_000).contains(density), (0...20).contains(dragPerSecond) else { return nil }
            let draft = heightAbovePoint + boxSize.y * 0.5
            guard draft <= depth else { return nil }
            let displacedMass = density * boxSize.x * boxSize.z * min(boxSize.y, max(0, draft))
            let drag = (velocity - bodyVelocity) * dragPerSecond
            return (drag + SIMD3<Double>(0, 9.81, 0)) * displacedMass
        }
    }

    private let center: WorldPosition
    private let halfExtent: SIMD2<Double>
    private let depth: Double
    private let tideAmplitude: Double
    private let flow: SIMD2<Double>
    private let waves: [Wave]

    /// The center anchors both the mean water level and wave phases. Flow is XZ
    /// velocity in m/s. Require a wet bed even at the worst combined trough.
    public init?(center: WorldPosition, halfExtent: SIMD2<Double>, depth: Double,
                 tideAmplitude: Double, flow: SIMD2<Double>, waves: [Wave]) {
        guard waves.count <= Self.maximumWaves,
              (0.01...65_536).contains(halfExtent.x), (0.01...65_536).contains(halfExtent.y),
              (0.01...12_000).contains(depth), (0...100).contains(tideAmplitude),
              simd_length(flow) <= 50,
              tideAmplitude + waves.reduce(0, { $0 + $1.amplitude }) < depth,
              waves.reduce(0, { $0 + simd_length($1.gradient) * $1.amplitude }) <= 1 else { return nil }
        self.center = center
        self.halfExtent = halfExtent
        self.depth = depth
        self.tideAmplitude = tideAmplitude
        self.flow = flow
        self.waves = waves
    }

    /// Query with accepted simulation time. The same sample drives surface vertices,
    /// normals and forces independently of the render origin or visual detail level.
    public func sample(at point: WorldPosition, clock: EnvironmentTransition,
                       elapsedMilliseconds time: UInt64) -> Sample? {
        guard let geometry = geometry(at: point, clock: clock, elapsedMilliseconds: time, current: flow)
        else { return nil }
        return geometry.wetSample(meanDepth: depth)
    }

    /// Shared geometric evaluation for the constant-depth and authored shoreline
    /// paths. Dry/bed decisions stay separate from the wave phase and current.
    struct Geometry {
        let position: WorldPosition
        let normal: SIMD3<Double>
        let velocity: SIMD3<Double>
        let verticalOffset: Double
        let heightAbovePoint: Double

        func wetSample(meanDepth: Double) -> Sample? {
            let actualDepth = meanDepth + verticalOffset
            guard actualDepth.isFinite, actualDepth > 0 else { return nil }
            return Sample(position: position, normal: normal, velocity: velocity,
                          depth: actualDepth, heightAbovePoint: heightAbovePoint)
        }
    }

    func geometry(at point: WorldPosition, clock: EnvironmentTransition,
                  elapsedMilliseconds time: UInt64, current: SIMD2<Double>) -> Geometry? {
        guard simd_length(current) <= 50 else { return nil }
        let local = point.meters - center.meters
        guard abs(local.x) <= halfExtent.x, abs(local.z) <= halfExtent.y, local.y.isFinite,
              let tide = clock.sample(elapsedMilliseconds: time).tideOffsetMeters(amplitude: tideAmplitude)
        else { return nil }
        // Right derivative at triangular tide extrema. Reduce before adding one
        // millisecond so even the final representable input time remains valid.
        let next = time % UInt64(EnvironmentTransition.millisecondsPerDay) + 1
        guard let nextTide = clock.sample(elapsedMilliseconds: next).tideOffsetMeters(amplitude: tideAmplitude)
        else { return nil }
        var vertical = (nextTide - tide) * 1_000
        var offset = tide
        var slope = SIMD2<Double>.zero
        for wave in waves {
            let turn = 2 * Double.pi / Double(wave.period)
            let phase = simd_dot(wave.gradient, SIMD2(local.x, local.z)) + wave.phase
                - turn * Double(time % wave.period)
            let factor = wave.amplitude * cos(phase)
            offset += wave.amplitude * sin(phase)
            slope += wave.gradient * factor
            // Along the current, dh/dt = partial_t h + flow dot grad(h).
            vertical += factor * (simd_dot(current, wave.gradient) - 1_000 * turn)
        }
        let normal = simd_normalize(SIMD3<Double>(-slope.x, 1, -slope.y))
        guard let position = WorldPosition(meters: [point.meters.x, center.meters.y + offset, point.meters.z]),
              abs((position.meters.y - center.meters.y) - offset) <= 0.001 else { return nil }
        return Geometry(position: position, normal: normal, velocity: [current.x, vertical, current.y],
                        verticalOffset: offset, heightAbovePoint: offset - local.y)
    }
}
