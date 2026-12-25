import Foundation

/// Listener-local, renderer-independent ambience control metadata. The game
/// owns its recordings, zone geometry, voice residency and playback backend.
public struct EnvironmentAmbience: Sendable {
    public enum Layer: Int, CaseIterable, Hashable, Sendable {
        case daytimeExterior = 0, nighttimeExterior = 1, roomTone = 2
        case openRain = 3, canopyRain = 4, interiorRain = 5, distantCrowd = 6
    }

    /// Stable game-owned identities for looping sources, not audio data.
    /// A missing or empty role is silent. Do not use one loop ID for two roles.
    public struct Catalog: Sendable {
        public static let maximumVariantsPerLayer = 8
        private let variants: [Layer: [UInt64]]

        public init?(variants: [Layer: [UInt64]]) {
            var identities = Set<UInt64>()
            var bounded: [Layer: [UInt64]] = [:]
            for (layer, ids) in variants {
                guard ids.count <= Self.maximumVariantsPerLayer,
                      ids.allSatisfy({ $0 != 0 && identities.insert($0).inserted })
                else { return nil }
                // Copy the bounded slice rather than retain the caller's backing array.
                bounded[layer] = ids.withUnsafeBufferPointer { Array($0) }
            }
            self.variants = bounded
        }

        fileprivate func identity(for layer: Layer, seed: UInt64) -> UInt64? {
            guard let ids = variants[layer], !ids.isEmpty else { return nil }
            // Fixed integer mixing avoids process-randomized hashing. Separate
            // salts prevent multiple layers choosing in lockstep on a shared seed.
            var bits = seed &+ (UInt64(layer.rawValue + 1) &* 0x9E3779B97F4A7C15)
            bits = (bits ^ (bits >> 30)) &* 0xBF58476D1CE4E5B9
            bits = (bits ^ (bits >> 27)) &* 0x94D049BB133111EB
            bits ^= bits >> 31
            return ids[Int(bits % UInt64(ids.count))]
        }
    }

    /// Gains are game-authored linear amplitude controls, not measured room
    /// acoustics. The native playback path still owns filtering and headroom.
    public struct Configuration: Equatable, Sendable {
        public let transitionTimeConstantSeconds: Double
        public let canopyExteriorTransmission: Double
        public let roomExteriorTransmission: Double
        public let interiorRainTransmission: Double
        public let exteriorGain: Double
        public let roomGain: Double
        public let rainGain: Double
        public let crowdGain: Double

        public init?(transitionTimeConstantSeconds: Double,
                     canopyExteriorTransmission: Double, roomExteriorTransmission: Double,
                     interiorRainTransmission: Double, exteriorGain: Double, roomGain: Double,
                     rainGain: Double, crowdGain: Double) {
            guard (0.01...60).contains(transitionTimeConstantSeconds),
                  [canopyExteriorTransmission, roomExteriorTransmission, interiorRainTransmission,
                   exteriorGain, roomGain, rainGain, crowdGain].allSatisfy({ (0...1).contains($0) })
            else { return nil }
            self.transitionTimeConstantSeconds = transitionTimeConstantSeconds
            self.canopyExteriorTransmission = canopyExteriorTransmission
            self.roomExteriorTransmission = roomExteriorTransmission
            self.interiorRainTransmission = interiorRainTransmission
            self.exteriorGain = exteriorGain
            self.roomGain = roomGain
            self.rainGain = rainGain
            self.crowdGain = crowdGain
        }
    }

    public struct LayerGain: Equatable, Sendable {
        public let layer: Layer
        public let sourceID: UInt64
        public let gain: Double
    }

    public struct Plan: Equatable, Sendable {
        /// Stable IDs in role order, including zero-gain available roles.
        /// Update existing playback controls instead of restarting loops.
        public let layers: [LayerGain]
        /// Remaining crowd amplitude share for already admitted nearby emitters.
        /// Divide this budget among them; it is not an additional ambient voice.
        public let nearbyCrowdGain: Double
    }

    public static let maximumElapsedSeconds: Double = 60
    private let configuration: Configuration
    private let sources: [(layer: Layer, id: UInt64)]
    private var gains: [Double]?

    public init(configuration: Configuration, catalog: Catalog, seed: UInt64) {
        self.configuration = configuration
        // Choose exactly once per listener zone/session, independent of frames.
        sources = Layer.allCases.compactMap { layer in
            catalog.identity(for: layer, seed: seed).map { (layer: layer, id: $0) }
        }
    }

    /// Advances on accepted simulation time. Geometry supplies fractions for
    /// an open exterior and canopy; the remainder is indoors. Weather and day
    /// state are the same immutable EnvironmentState shared by other systems.
    /// Nearby share is the *currently faded-in* contribution of admitted local
    /// crowd voices, not a count of all potential candidates.
    ///
    /// Invalid inputs leave history intact. A first sample or a cut snaps to
    /// the targets; otherwise constant inputs integrate equivalently across
    /// subdivisions, within floating-point error. Passing zero seconds holds
    /// the smoothed gains (the crowd ownership split can still be updated).
    public mutating func advance(state: EnvironmentState,
                                 openExposure: Double, canopyExposure: Double,
                                 crowdDensity: Double, nearbyCrowdShare: Double,
                                 elapsedSeconds: Double, cut: Bool = false) -> Plan? {
        guard (0...1).contains(openExposure), (0...1).contains(canopyExposure),
              openExposure + canopyExposure <= 1,
              (0...1).contains(crowdDensity), (0...1).contains(nearbyCrowdShare),
              (0...Self.maximumElapsedSeconds).contains(elapsedSeconds) else { return nil }

        let room = 1 - (openExposure + canopyExposure)
        let transmission = openExposure + canopyExposure * configuration.canopyExteriorTransmission
            + room * configuration.roomExteriorTransmission
        let day = Double(state.daylightFraction)
        let rain = Double(state.weather.rainPermille) / 1000 * configuration.rainGain
        // Fixed order matches Layer.rawValue. The crowd slot is the complete
        // attenuated budget before any detail/distant ownership split.
        let targets = [
            configuration.exteriorGain * transmission * day,
            configuration.exteriorGain * transmission * (1 - day),
            configuration.roomGain * room,
            rain * openExposure,
            rain * canopyExposure,
            rain * room * configuration.interiorRainTransmission,
            configuration.crowdGain * crowdDensity * transmission
        ]
        let mixed: [Double]
        if !cut, let previous = gains {
            let blend = -expm1(-elapsedSeconds / configuration.transitionTimeConstantSeconds)
            mixed = zip(previous, targets).map { old, target in
                min(1, max(0, old + (target - old) * blend))
            }
        } else {
            mixed = targets.map { min(1, max(0, $0)) }
        }
        gains = mixed

        let totalCrowd = mixed[Layer.distantCrowd.rawValue]
        let near = totalCrowd * nearbyCrowdShare
        // Split *after* integrating the crowd envelope. A locally admitted
        // contribution cannot simultaneously remain in the distant bed.
        let layers = sources.map { source in
            LayerGain(layer: source.layer, sourceID: source.id,
                      gain: source.layer == .distantCrowd ? totalCrowd - near : mixed[source.layer.rawValue])
        }
        return Plan(layers: layers, nearbyCrowdGain: near)
    }
}
