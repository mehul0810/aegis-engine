import Foundation

/// Bounded source-control plan for a single vehicle. The consumer owns engine
/// RPM/load, wheel surface classification, recording IDs and playback nodes.
public struct VehicleAudio: Sendable {
    public enum Role: Int, Equatable, Sendable {
        case loadedEngine, coastingEngine, dryRolling, wetRolling, drySlip, wetSlip
    }

    public struct Surface: Equatable, Sendable {
        public let id: UInt64
        public let dryRolling: UInt64?
        public let wetRolling: UInt64?
        public let drySlip: UInt64?
        public let wetSlip: UInt64?

        public init(id: UInt64, dryRolling: UInt64?, wetRolling: UInt64?,
                    drySlip: UInt64?, wetSlip: UInt64?) {
            self.id = id
            self.dryRolling = dryRolling
            self.wetRolling = wetRolling
            self.drySlip = drySlip
            self.wetSlip = wetSlip
        }
    }

    public struct Catalog: Sendable {
        public static let maximumSurfaces = 4
        /// Two engine layers and up to four loops for each material.
        public static let maximumLayers = 2 + 4 * maximumSurfaces

        fileprivate struct Binding: Sendable {
            let sourceID: UInt64
            let role: Role
            let surfaceIndex: Int?
        }

        fileprivate let surfaces: [Surface]
        fileprivate let fallbackIndex: Int
        fileprivate let bindings: [Binding]

        /// A source ID identifies exactly one loop on this vehicle. A nil ID
        /// denotes an unavailable recording; it stays silent. An unknown
        /// surface uses the explicitly authored fallback material.
        public init?(loadedEngine: UInt64?, coastingEngine: UInt64?,
                     surfaces: [Surface], fallbackSurface: UInt64) {
            guard (1...Self.maximumSurfaces).contains(surfaces.count),
                  surfaces.allSatisfy({ $0.id != 0 }),
                  Set(surfaces.map(\.id)).count == surfaces.count else { return nil }
            let ordered = surfaces.sorted { $0.id < $1.id }
            guard let fallback = ordered.firstIndex(where: { $0.id == fallbackSurface }) else { return nil }
            var bindings = [Binding]()
            var used = Set<UInt64>()
            func add(_ sourceID: UInt64?, _ role: Role, _ surface: Int?) -> Bool {
                guard let sourceID else { return true }
                guard sourceID != 0, used.insert(sourceID).inserted else { return false }
                bindings.append(Binding(sourceID: sourceID, role: role, surfaceIndex: surface))
                return true
            }
            guard add(loadedEngine, .loadedEngine, nil),
                  add(coastingEngine, .coastingEngine, nil) else { return nil }
            for (index, surface) in ordered.enumerated() {
                guard add(surface.dryRolling, .dryRolling, index),
                      add(surface.wetRolling, .wetRolling, index),
                      add(surface.drySlip, .drySlip, index),
                      add(surface.wetSlip, .wetSlip, index) else { return nil }
            }
            self.surfaces = ordered
            fallbackIndex = fallback
            self.bindings = bindings
        }

        fileprivate func index(for id: UInt64?) -> Int {
            guard let id else { return fallbackIndex }
            return surfaces.firstIndex(where: { $0.id == id }) ?? fallbackIndex
        }
    }

    public struct Configuration: Equatable, Sendable {
        public let referenceEngineRPM: Double
        public let referenceRoadSpeed: Double
        public let referenceSlipSpeed: Double
        public let referenceTotalLoad: Double
        public let engineGain: Double
        public let rollingGain: Double
        public let slipGain: Double
        public let closedCabinTransmission: Double
        public let closedCabinCutoffHz: Double
        public let transitionTimeConstantSeconds: Double

        /// Reference road/slip speed in m/s, total load in newtons, and all
        /// authored gains as linear amplitude fractions.
        public init?(referenceEngineRPM: Double, referenceRoadSpeed: Double,
                     referenceSlipSpeed: Double, referenceTotalLoad: Double, engineGain: Double,
                     rollingGain: Double, slipGain: Double, closedCabinTransmission: Double,
                     closedCabinCutoffHz: Double, transitionTimeConstantSeconds: Double) {
            guard (1...100_000).contains(referenceEngineRPM),
                  (0.01...1_000).contains(referenceRoadSpeed),
                  (0.01...5_000).contains(referenceSlipSpeed),
                  (1...40_000_000).contains(referenceTotalLoad),
                  [engineGain, rollingGain, slipGain, closedCabinTransmission].allSatisfy({ (0...1).contains($0) }),
                  (100...20_000).contains(closedCabinCutoffHz),
                  (0.01...60).contains(transitionTimeConstantSeconds) else { return nil }
            self.referenceEngineRPM = referenceEngineRPM
            self.referenceRoadSpeed = referenceRoadSpeed
            self.referenceSlipSpeed = referenceSlipSpeed
            self.referenceTotalLoad = referenceTotalLoad
            self.engineGain = engineGain
            self.rollingGain = rollingGain
            self.slipGain = slipGain
            self.closedCabinTransmission = closedCabinTransmission
            self.closedCabinCutoffHz = closedCabinCutoffHz
            self.transitionTimeConstantSeconds = transitionTimeConstantSeconds
        }
    }

    /// One committed supporting-contact sample; pass no entry for an airborne
    /// wheel. Contact indices match the four-wheel controller's stable order.
    public struct Contact: Equatable, Sendable {
        public let wheelIndex: Int
        public let surfaceID: UInt64?
        public let normalLoad: Double
        public let longitudinalSlip: Double
        public let lateralSlip: Double
        public let wetness: Double

        public init?(wheelIndex: Int, surfaceID: UInt64?, normalLoad: Double,
                     longitudinalSlip: Double, lateralSlip: Double, wetness: Double) {
            guard (0..<4).contains(wheelIndex), (0...10_000_000).contains(normalLoad),
                  (-5_000...5_000).contains(longitudinalSlip),
                  (-5_000...5_000).contains(lateralSlip), (0...1).contains(wetness)
            else { return nil }
            self.wheelIndex = wheelIndex
            self.surfaceID = surfaceID
            self.normalLoad = normalLoad
            self.longitudinalSlip = longitudinalSlip
            self.lateralSlip = lateralSlip
            self.wetness = wetness
        }
    }

    public struct Telemetry: Equatable, Sendable {
        public let running: Bool
        public let engineRPM: Double
        /// Positive drive effort, from the game's drivetrain model. Coasting
        /// or engine braking is zero, even if ground speed is unchanged.
        public let driveLoad: Double
        public let groundSpeed: Double
        public let contacts: [Contact]

        public init?(running: Bool, engineRPM: Double, driveLoad: Double,
                     groundSpeed: Double, contacts: [Contact]) {
            guard (0...100_000).contains(engineRPM), (0...1).contains(driveLoad),
                  (0...1_000).contains(groundSpeed), contacts.count <= 4,
                  Set(contacts.map(\.wheelIndex)).count == contacts.count else { return nil }
            self.running = running
            self.engineRPM = engineRPM
            self.driveLoad = driveLoad
            self.groundSpeed = groundSpeed
            self.contacts = contacts.sorted { $0.wheelIndex < $1.wheelIndex }
        }
    }

    public struct LayerControl: Equatable, Sendable {
        public let sourceID: UInt64
        public let role: Role
        public let surfaceID: UInt64?
        public let gain: Double
        /// Intrinsic rate only. Relative motion (Doppler) is applied once
        /// by the spatial playback path, not in the telemetry model.
        public let pitch: Double
        public let cabinCutoffHz: Double

        /// Reuse the existing spatial cue contract for external emitters.
        /// Supply the original intrinsic pitch only; do not reapply it after
        /// reading the returned playbackRate. Cabin filtering is separate.
        public func spatial(offset: SIMD3<Float>, listenerRight: SIMD3<Float>,
                            listenerVelocity: SIMD3<Float> = .zero, sourceVelocity: SIMD3<Float> = .zero,
                            obstruction: Float = 0) -> SpatialAudioCue? {
            SpatialAudioCue(offset: offset, listenerRight: listenerRight, listenerVelocity: listenerVelocity,
                            sourceVelocity: sourceVelocity, obstruction: obstruction,
                            level: Float(gain), pitch: Float(pitch))
        }
    }

    public struct Plan: Equatable, Sendable {
        /// Fixed catalog order with persistent loop identities (including
        /// zero-gain roles). Only positive gains request active playback.
        public let layers: [LayerControl]
    }

    private let configuration: Configuration
    private let catalog: Catalog
    private var history: [SIMD2<Double>]?
    private var lastCutoff: Double?

    public init(configuration: Configuration, catalog: Catalog) {
        self.configuration = configuration
        self.catalog = catalog
    }

    /// cabinFraction describes listener placement: 0 outside, 1 inside.
    /// openingFraction is the open fraction of the cabin (windows/doors).
    /// maxActiveLayers is the hard per-vehicle pressure grant; the strongest
    /// smoothed layers win in stable ID order. Zero explicitly suppresses
    /// the vehicle. This bounds metadata/voices, not the backend's memory.
    /// Invalid inputs leave the last good envelope untouched.
    public mutating func advance(telemetry: Telemetry, cabinFraction: Double,
                                 openingFraction: Double, elapsedSeconds: Double,
                                 maxActiveLayers: Int = Catalog.maximumLayers,
                                 cut: Bool = false) -> Plan? {
        guard (0...1).contains(cabinFraction), (0...1).contains(openingFraction),
              (0...60).contains(elapsedSeconds),
              (0...Catalog.maximumLayers).contains(maxActiveLayers) else { return nil }
        let c = configuration
        let speed = min(1, telemetry.groundSpeed / c.referenceRoadSpeed)
        let load = telemetry.contacts.reduce(0.0) { $0 + $1.normalLoad }
        let divisor = max(c.referenceTotalLoad, load)
        // Four components are dry/wet roll and dry/wet slip for each material.
        var weights = [SIMD4<Double>](repeating: .zero, count: catalog.surfaces.count)
        var slipStrength = 0.0
        for contact in telemetry.contacts {
            let index = catalog.index(for: contact.surfaceID)
            let share = contact.normalLoad / divisor
            let slip = min(1, hypot(contact.longitudinalSlip, contact.lateralSlip) / c.referenceSlipSpeed)
            let rolling = c.rollingGain * speed * share
            let scraping = c.slipGain * slip * share
            let wet = contact.wetness
            weights[index] += SIMD4(rolling * (1 - wet), rolling * wet,
                                    scraping * (1 - wet), scraping * wet)
            slipStrength += slip * share
        }
        let closed = cabinFraction * (1 - openingFraction)
        let transmission = 1 - closed * (1 - c.closedCabinTransmission)
        let cutoffTarget = 20_000 + closed * (c.closedCabinCutoffHz - 20_000)
        let enginePitch = min(2, max(0.5, telemetry.engineRPM / c.referenceEngineRPM))
        let rollingPitch = 0.5 + 1.5 * speed
        let slipPitch = 0.5 + 1.5 * min(1, slipStrength)
        let running = telemetry.running ? c.engineGain : 0
        let targets = catalog.bindings.map { binding -> SIMD2<Double> in
            let surface = binding.surfaceIndex.map { weights[$0] } ?? .zero
            let gain, pitch: Double
            switch binding.role {
            case .loadedEngine: gain = running * telemetry.driveLoad; pitch = enginePitch
            case .coastingEngine: gain = running * (1 - telemetry.driveLoad); pitch = enginePitch
            case .dryRolling: gain = surface.x; pitch = rollingPitch
            case .wetRolling: gain = surface.y; pitch = rollingPitch
            case .drySlip: gain = surface.z; pitch = slipPitch
            case .wetSlip: gain = surface.w; pitch = slipPitch
            }
            return SIMD2(min(1, max(0, gain * transmission)), min(2, max(0.5, pitch)))
        }

        let smoothed: [SIMD2<Double>]
        let cutoff: Double
        if !cut, let previous = history, let oldCutoff = lastCutoff {
            let blend = -expm1(-elapsedSeconds / c.transitionTimeConstantSeconds)
            smoothed = zip(previous, targets).map { old, next in
                let value = old + (next - old) * blend
                return SIMD2(min(1, max(0, value.x)), min(2, max(0.5, value.y)))
            }
            cutoff = min(20_000, max(100, oldCutoff + (cutoffTarget - oldCutoff) * blend))
        } else {
            smoothed = targets
            cutoff = cutoffTarget
        }
        history = smoothed
        lastCutoff = cutoff

        // Keep history unquantized, but don't reserve a voice forever for
        // an asymptotically fading envelope (-100 dB linear floor).
        let active = Set(smoothed.indices.filter { smoothed[$0].x >= 0.00001 }.sorted { lhs, rhs in
            if smoothed[lhs].x != smoothed[rhs].x { return smoothed[lhs].x > smoothed[rhs].x }
            return catalog.bindings[lhs].sourceID < catalog.bindings[rhs].sourceID
        }.prefix(maxActiveLayers))
        let layers = catalog.bindings.enumerated().map { index, binding in
            LayerControl(sourceID: binding.sourceID, role: binding.role,
                surfaceID: binding.surfaceIndex.map { catalog.surfaces[$0].id },
                gain: active.contains(index) ? smoothed[index].x : 0,
                pitch: smoothed[index].y, cabinCutoffHz: cutoff)
        }
        return Plan(layers: layers)
    }
}
