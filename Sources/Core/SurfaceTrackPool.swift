/// A bounded active set of independent wet contact carriers and resident
/// receiver generations. One carrier represents one shoe, wheel or other
/// contact source, not an entire actor. World extent is not bounded here.
public struct SurfaceTrackPool: Sendable {
    public struct Source: Equatable, Sendable {
        public let id: UInt64
        fileprivate let namespace: UInt64
        fileprivate let lifetime: UInt64
    }

    public struct Receiver: Equatable, Sendable {
        public let sectorID: UInt64
        public let generationID: UInt64
        fileprivate let namespace: UInt64
        fileprivate let lifetime: UInt64
    }

    public struct Strike: Equatable, Sendable {
        public let source: Source
        public let receiver: Receiver
        /// Use these coordinates for both splash placement and playback metadata.
        public let localPosition: SIMD3<Float>
        public let cue: SurfaceStep.Cue
    }

    public struct Mark: Equatable, Sendable {
        public let source: Source
        public let receiver: Receiver
        public let contactID: UInt64
        public let localPosition: SIMD3<Float>
        public let heading: Float
        public let strength: Float
    }

    private struct Carrier: Sendable {
        let handle: Source
        var track: SurfaceTrack
    }

    private struct Resident: Sendable {
        let handle: Receiver
        let manifest: WorldSectorManifest
    }

    private let namespace: UInt64
    private let maximumSources, maximumReceivers, maximumSubmittedMarks: Int
    private var nextLifetime: UInt64 = 1
    private var carriers: [UInt64: Carrier] = [:]
    private var receivers: [UInt64: Resident] = [:]
    // The private lifetime token is the sector key passed into SurfaceTrack.
    // The public content sector ID alone cannot distinguish generations or reloads.
    private var sectorByLifetime: [UInt64: UInt64] = [:]

    /// Supply a unique namespace per independent pool lifetime. Handles are
    /// valid within that pool (or its deterministic value copies), not another
    /// pool initialized with different content. Limits govern active data only.
    public init?(namespace: UInt64, maximumSources: Int, maximumReceivers: Int,
                 maximumSubmittedMarks: Int) {
        guard (1...256).contains(maximumSources), (1...256).contains(maximumReceivers),
              (0...maximumSources * SurfaceTransfer.capacity).contains(maximumSubmittedMarks) else { return nil }
        self.namespace = namespace
        self.maximumSources = maximumSources
        self.maximumReceivers = maximumReceivers
        self.maximumSubmittedMarks = maximumSubmittedMarks
    }

    public var sourceCount: Int { carriers.count }
    public var receiverCount: Int { receivers.count }

    private mutating func allocateLifetime() -> UInt64? {
        guard nextLifetime != .max else { return nil }
        defer { nextLifetime += 1 }
        return nextLifetime
    }

    public mutating func admitSource(id: UInt64, seed: UInt32) -> Source? {
        guard carriers[id] == nil, carriers.count < maximumSources,
              let lifetime = allocateLifetime() else { return nil }
        let handle = Source(id: id, namespace: namespace, lifetime: lifetime)
        carriers[id] = Carrier(handle: handle, track: SurfaceTrack(seed: seed))
        return handle
    }

    /// Despawning or teleporting a source discards its residual film and marks.
    /// A new handle is required even when a game reuses the same source ID.
    @discardableResult
    public mutating func removeSource(_ source: Source) -> Bool {
        guard carriers[source.id]?.handle == source else { return false }
        carriers.removeValue(forKey: source.id)
        return true
    }

    public mutating func admitReceiver(_ manifest: WorldSectorManifest) -> Receiver? {
        guard receivers[manifest.sectorID] == nil, receivers.count < maximumReceivers,
              let lifetime = allocateLifetime() else { return nil }
        let handle = Receiver(sectorID: manifest.sectorID, generationID: manifest.generationID,
                              namespace: namespace, lifetime: lifetime)
        receivers[manifest.sectorID] = Resident(handle: handle, manifest: manifest)
        sectorByLifetime[lifetime] = manifest.sectorID
        return handle
    }

    /// Invoke at the existing stream-owner retirement boundary, before
    /// admitting a replacement. Drain anchored marks but retain carrier film.
    /// An old handle cannot unload a replacement with a recycled sector ID.
    @discardableResult
    public mutating func unloadReceiver(_ receiver: Receiver) -> Bool {
        guard receivers[receiver.sectorID]?.handle == receiver else { return false }
        for id in carriers.keys.sorted() {
            carriers[id]?.track.unload(sector: receiver.lifetime)
        }
        sectorByLifetime.removeValue(forKey: receiver.lifetime)
        receivers.removeValue(forKey: receiver.sectorID)
        return true
    }

    /// Receiver wetness comes from the accepted simulation's existing weather
    /// and shelter sample. Reject stale handles, wrong-sector positions,
    /// invalid inputs and repeated contacts before touching live state.
    public mutating func contact(source: Source, receiver: Receiver, id: UInt64,
                                 grounded: Bool, at position: WorldPosition,
                                 origin: WorldPosition, maximumAxisOffsetMeters: Double,
                                 heading: Float, material: SurfaceStep.Material,
                                 localWetness: Float, force: Float, footwear: SurfaceStep.Footwear,
                                 action: SurfaceStep.Action, optionalVoice: Bool = true) -> Strike? {
        guard var carrier = carriers[source.id], carrier.handle == source,
              let resident = receivers[receiver.sectorID], resident.handle == receiver,
              resident.manifest.contains(position),
              let local = position.relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters),
              let cue = carrier.track.contact(id: id, grounded: grounded, at: position,
                  sector: receiver.lifetime, origin: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters,
                  heading: heading, material: material, localWetness: localWetness,
                  force: force, footwear: footwear, action: action, optionalVoice: optionalVoice) else { return nil }
        carriers[source.id] = carrier
        return Strike(source: source, receiver: receiver, localPosition: local, cue: cue)
    }

    @discardableResult
    public mutating func advance(seconds: Float) -> Bool {
        guard seconds.isFinite, seconds >= 0 else { return false }
        for id in carriers.keys.sorted() {
            // SurfaceTrack accepts all finite nonnegative durations.
            carriers[id]?.track.advance(seconds: seconds)
        }
        return true
    }

    /// Drop optional presentation work under pressure without changing
    /// moisture, contact identity or expiry. Select highest-strength marks
    /// first; ties break by stable source ID and then contact ID.
    /// Cap temporary candidates by the active source limit * eight.
    public func marks(relativeTo origin: WorldPosition, maximumAxisOffsetMeters: Double,
                      submissionLimit: Int) -> [Mark]? {
        guard (0...maximumSubmittedMarks).contains(submissionLimit),
              origin.relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters) != nil
        else { return nil }
        if submissionLimit == 0 { return [] }

        var candidates: [Mark] = []
        candidates.reserveCapacity(carriers.count * SurfaceTransfer.capacity)
        for carrier in carriers.values {
            guard let marks = carrier.track.marks(relativeTo: origin,
                maximumAxisOffsetMeters: maximumAxisOffsetMeters) else { return nil }
            for mark in marks {
                guard let id = sectorByLifetime[mark.sector], let receiver = receivers[id]?.handle,
                      receiver.lifetime == mark.sector else { continue }
                candidates.append(.init(source: carrier.handle, receiver: receiver, contactID: mark.contactID,
                    localPosition: mark.localPosition, heading: mark.heading, strength: mark.strength))
            }
        }
        candidates.sort {
            if $0.strength != $1.strength { return $0.strength > $1.strength }
            if $0.source.id != $1.source.id { return $0.source.id < $1.source.id }
            return $0.contactID < $1.contactID
        }
        return Array(candidates.prefix(submissionLimit))
    }
}
