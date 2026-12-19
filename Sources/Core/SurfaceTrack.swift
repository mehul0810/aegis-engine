/// One moving contact source. SurfaceStep owns event ordering, variation and
/// moisture transfer. Retain world anchors only for still-resident visual marks.
public struct SurfaceTrack: Sendable {
    public struct Mark: Equatable, Sendable {
        public let contactID: UInt64
        public let sector: UInt64
        public let localPosition: SIMD3<Float>
        public let heading: Float
        public let strength: Float
    }

    private struct Anchor: Sendable {
        let id: UInt64
        let sector: UInt64
        let position: WorldPosition
    }

    private var steps: SurfaceStep
    private var anchors: [Anchor] = []

    public init(seed: UInt32) {
        steps = SurfaceStep(seed: seed)
    }

    /// Exposure is the fraction of ambient surface moisture reaching this
    /// receiver. Shallow water remains wet under cover. Use the returned cue's
    /// ID and local XZ center for any splash and sound from this same strike.
    @discardableResult
    public mutating func contact(id: UInt64, grounded: Bool, at position: WorldPosition,
                                 sector: UInt64, origin: WorldPosition, maximumAxisOffsetMeters: Double,
                                 heading: Float, material: SurfaceStep.Material, weather: EnvironmentWeather,
                                 exposure: Float, force: Float, footwear: SurfaceStep.Footwear,
                                 action: SurfaceStep.Action, optionalVoice: Bool = true) -> SurfaceStep.Cue? {
        guard (0...1).contains(exposure) else { return nil }
        return contact(id: id, grounded: grounded, at: position, sector: sector, origin: origin,
                       maximumAxisOffsetMeters: maximumAxisOffsetMeters, heading: heading, material: material,
                       localWetness: Float(weather.wetnessPermille) / 1000 * exposure, force: force,
                       footwear: footwear, action: action, optionalVoice: optionalVoice)
    }

    /// Use for an already sheltered receiver, including residual water after rain stops.
    @discardableResult
    public mutating func contact(id: UInt64, grounded: Bool, at position: WorldPosition,
                                 sector: UInt64, origin: WorldPosition, maximumAxisOffsetMeters: Double,
                                 heading: Float, material: SurfaceStep.Material, localWetness: Float,
                                 force: Float, footwear: SurfaceStep.Footwear,
                                 action: SurfaceStep.Action, optionalVoice: Bool = true) -> SurfaceStep.Cue? {
        guard (0...1).contains(localWetness),
              let local = position.relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
        else { return nil }
        guard let cue = steps.contact(id: id, grounded: grounded, at: [local.x, local.z], heading: heading,
                                      material: material, wetness: localWetness, force: force, footwear: footwear,
                                      action: action, optionalVoice: optionalVoice) else { return nil }
        if steps.trail.marks.last?.contactID == id {
            pruneAnchors()
            anchors.append(Anchor(id: id, sector: sector, position: position))
        }
        return cue
    }

    @discardableResult
    public mutating func advance(seconds: Float) -> Bool {
        guard steps.advance(seconds: seconds) else { return false }
        pruneAnchors()
        return true
    }

    /// Discard receiver history without drying the moving contact or replaying old IDs.
    public mutating func unload(sector: UInt64) {
        let discarded = Set(anchors.filter { $0.sector == sector }.map(\.id))
        steps.discardMarks(for: discarded)
        anchors.removeAll { $0.sector == sector }
    }

    /// Reproject on demand after a cut or rebase. Out-of-window marks remain
    /// anchored until eviction, expiry or unload. An invalid window returns nil.
    public func marks(relativeTo origin: WorldPosition, maximumAxisOffsetMeters limit: Double) -> [Mark]? {
        guard origin.relative(to: origin, maximumAxisOffsetMeters: limit) != nil else { return nil }
        return anchors.compactMap { anchor in
            guard let local = anchor.position.relative(to: origin, maximumAxisOffsetMeters: limit),
                  let mark = steps.trail.marks.first(where: { $0.contactID == anchor.id }) else { return nil }
            return Mark(contactID: anchor.id, sector: anchor.sector, localPosition: local,
                        heading: mark.heading, strength: mark.strength)
        }
    }

    private mutating func pruneAnchors() {
        let live = steps.trail.marks
        anchors.removeAll { anchor in !live.contains(where: { $0.contactID == anchor.id }) }
    }
}
