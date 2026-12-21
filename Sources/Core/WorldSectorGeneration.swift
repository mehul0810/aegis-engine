/// A game-selected, per-sector bound in metres relative to the sector origin.
/// These bounds describe one sector; they do not limit the size of the game's world.
public struct WorldSectorLocalBounds: Equatable, Sendable {
    public let minimum: SIMD3<Double>
    public let maximum: SIMD3<Double>

    public init?(minimum: SIMD3<Double>, maximum: SIMD3<Double>) {
        guard Self.isFinite(minimum), Self.isFinite(maximum),
              minimum.x < maximum.x, minimum.y < maximum.y, minimum.z < maximum.z else { return nil }
        self.minimum = minimum
        self.maximum = maximum
    }

    /// Bounds include both faces. Content that places entities on a shared face must assign
    /// ownership consistently, for example by using a half-open interval along a route.
    public func contains(_ offset: SIMD3<Double>) -> Bool {
        Self.isFinite(offset) &&
            offset.x >= minimum.x && offset.x <= maximum.x &&
            offset.y >= minimum.y && offset.y <= maximum.y &&
            offset.z >= minimum.z && offset.z <= maximum.z
    }

    private static func isFinite(_ value: SIMD3<Double>) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite
    }
}

/// A reciprocal connection between two game-selected sectors.
/// The same seam ID must be declared by both ends of a connection.
public struct WorldSectorSeam: Hashable, Sendable {
    public let id: UInt64
    public let neighborSectorID: UInt64

    public init(id: UInt64, neighborSectorID: UInt64) {
        self.id = id
        self.neighborSectorID = neighborSectorID
    }
}

/// Version 1 metadata for one immutable sector content generation.
///
/// IDs, bounds, topology, and the declared payload cost are selected by the consuming game.
/// The manifest uses absolute Double world coordinates and has no engine-wide extent limit.
public struct WorldSectorManifest: Equatable, Sendable {
    public static let currentVersion: UInt16 = 1
    public static let maximumSeamsPerSector = 64

    public enum Rejection: Error, Equatable {
        case unsupportedVersion
        case invalidResidentCost
        case invalidSeams
        case unrepresentableWorldBounds
    }

    public let version: UInt16
    public let sectorID: UInt64
    public let generationID: UInt64
    public let origin: WorldPosition
    public let localBounds: WorldSectorLocalBounds
    public let residentBytes: Int
    public let seams: [WorldSectorSeam]
    private let seamSet: Set<WorldSectorSeam>

    public init(version: UInt16 = Self.currentVersion,
                sectorID: UInt64,
                generationID: UInt64,
                origin: WorldPosition,
                localBounds: WorldSectorLocalBounds,
                residentBytes: Int,
                seams: [WorldSectorSeam] = [],
                maximumSeams: Int = Self.maximumSeamsPerSector) throws {
        guard version == Self.currentVersion else { throw Rejection.unsupportedVersion }
        guard residentBytes > 0 else { throw Rejection.invalidResidentCost }
        guard (0...Self.maximumSeamsPerSector).contains(maximumSeams), seams.count <= maximumSeams else {
            throw Rejection.invalidSeams
        }
        let seamSet = Set(seams)
        guard seamSet.count == seams.count,
              seams.allSatisfy({ $0.neighborSectorID != sectorID }) else {
            throw Rejection.invalidSeams
        }
        // Finite endpoints may still round to the same absolute coordinate.
        guard let lower = origin.offset(by: localBounds.minimum),
              let upper = origin.offset(by: localBounds.maximum),
              lower.meters.x < upper.meters.x,
              lower.meters.y < upper.meters.y,
              lower.meters.z < upper.meters.z else {
            throw Rejection.unrepresentableWorldBounds
        }

        self.version = version
        self.sectorID = sectorID
        self.generationID = generationID
        self.origin = origin
        self.localBounds = localBounds
        self.residentBytes = residentBytes
        self.seams = seams
        self.seamSet = seamSet
    }

    /// Checks an absolute position against the game-selected bounds without converting it to Float.
    public func contains(_ position: WorldPosition) -> Bool {
        localBounds.contains(position.meters - origin.meters)
    }

    /// Converts the absolute sector origin into a consumer-selected local frame.
    public func localOrigin(relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        self.origin.relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    func hasSeam(_ seam: WorldSectorSeam) -> Bool { seamSet.contains(seam) }

    public func connects(to other: Self) -> Bool {
        guard version == other.version, sectorID != other.sectorID else { return false }
        return seams.contains { seam in
            seam.neighborSectorID == other.sectorID &&
                other.seamSet.contains(WorldSectorSeam(id: seam.id, neighborSectorID: sectorID))
        }
    }

    /// Checks reciprocal topology and whether the declared world-space AABBs
    /// touch on a face with positive area. Coordinates are compared exactly in
    /// Double precision. This validates bounds, not the geometry or walkability
    /// authored inside them. Games using overlapping bounds or portals can use
    /// `connects(to:)` and apply their own seam validation instead.
    public func sharesBoundaryFace(with other: Self) -> Bool {
        guard connects(to: other) else { return false }
        let aMin = origin.meters + localBounds.minimum
        let aMax = origin.meters + localBounds.maximum
        let bMin = other.origin.meters + other.localBounds.minimum
        let bMax = other.origin.meters + other.localBounds.maximum
        for axis in 0..<3 where aMax[axis] == bMin[axis] || bMax[axis] == aMin[axis] {
            let first = (axis + 1) % 3
            let second = (axis + 2) % 3
            if min(aMax[first], bMax[first]) > max(aMin[first], bMin[first]),
               min(aMax[second], bMax[second]) > max(aMin[second], bMin[second]) {
                return true
            }
        }
        return false
    }

    public func matchesRequest(sectorID: UInt64, generationID: UInt64,
                               origin: WorldPosition, residentBytes: Int) -> Bool {
        self.sectorID == sectorID && self.generationID == generationID &&
            self.origin == origin && self.residentBytes == residentBytes
    }

    /// Selects visible behavior from explicit transition intent. Keep the current generation
    /// visible until an unavailable reset, teleport, or replacement destination is ready.
    public func transitionDecision(to destination: Self, intent: WorldSectorTransitionIntent,
                                   destinationReady: Bool) -> WorldSectorTransitionDecision {
        switch intent {
        case .seamCrossing:
            guard connects(to: destination) else { return .invalidSeam }
            return destinationReady ? .advanceAcrossSeam : .holdAtSeam
        case .reset:
            return destinationReady ? .applyReset : .retainVisibleGeneration
        case .teleport:
            return destinationReady ? .activateTeleport : .retainVisibleGeneration
        case .generationReplacement:
            guard sectorID == destination.sectorID, generationID != destination.generationID else {
                return .invalidReplacement
            }
            return destinationReady ? .replaceGeneration : .retainVisibleGeneration
        }
    }
}

public enum WorldSectorTransitionIntent: Equatable, Sendable {
    case seamCrossing
    case reset
    case teleport
    case generationReplacement
}

public enum WorldSectorTransitionDecision: Equatable, Sendable {
    case advanceAcrossSeam
    case holdAtSeam
    case invalidSeam
    case invalidReplacement
    case applyReset
    case activateTeleport
    case replaceGeneration
    case retainVisibleGeneration
}

/// The identity shared by renderer, collision, and walkability data for one manifest generation.
public struct WorldSectorComponentRevision: Equatable, Sendable {
    public let manifestVersion: UInt16
    public let sectorID: UInt64
    public let generationID: UInt64
    // Include the complete manifest in equality so reused IDs cannot pair components built
    // for different origins, bounds, costs, or seam topology.
    private let manifestIdentity: WorldSectorManifest

    public init(manifest: WorldSectorManifest) {
        manifestVersion = manifest.version
        sectorID = manifest.sectorID
        generationID = manifest.generationID
        manifestIdentity = manifest
    }
}

/// One consumer-owned payload tagged with the manifest generation that produced it.
public struct WorldSectorComponent<Payload: Sendable>: Sendable {
    public let revision: WorldSectorComponentRevision
    public let payload: Payload

    public init(manifest: WorldSectorManifest, payload: Payload) {
        revision = WorldSectorComponentRevision(manifest: manifest)
        self.payload = payload
    }
}

/// A complete immutable sector payload. Constructing one requires matching revisions for all
/// consumers, so a `WorldSectorStream` can admit render, collision, and walkability data together.
public struct WorldSectorGeneration<Render: Sendable, Collision: Sendable, Walkability: Sendable>: Sendable {
    public enum Rejection: Error, Equatable {
        case componentRevisionMismatch
    }

    public let manifest: WorldSectorManifest
    public let render: WorldSectorComponent<Render>
    public let collision: WorldSectorComponent<Collision>
    public let walkability: WorldSectorComponent<Walkability>

    public init(manifest: WorldSectorManifest,
                render: WorldSectorComponent<Render>,
                collision: WorldSectorComponent<Collision>,
                walkability: WorldSectorComponent<Walkability>) throws {
        let revision = WorldSectorComponentRevision(manifest: manifest)
        guard render.revision == revision,
              collision.revision == revision,
              walkability.revision == revision else {
            throw Rejection.componentRevisionMismatch
        }
        self.manifest = manifest
        self.render = render
        self.collision = collision
        self.walkability = walkability
    }

    /// Checks a generation payload against the request identity, origin, and byte declaration.
    public static func matches(request: WorldSectorWindow<UInt64, Self>.Request,
                               payload: Self) -> Bool {
        payload.manifest.matchesRequest(sectorID: request.id,
                                        generationID: request.generationID,
                                        origin: request.origin,
                                        residentBytes: request.residentBytes)
    }

    /// Creates a stream that always validates loaded manifests before admitting a generation.
    /// The generic `WorldSectorStream` initializer remains available for non-manifest payloads.
    public static func makeValidatedStream(maximumSectors: Int,
                                           maximumSectorBytes: Int,
                                           maximumResidentBytes: Int,
                                           maximumConcurrentLoads: Int,
                                           jobSystem: EngineJobSystem? = nil,
                                           load: @escaping WorldSectorStream<UInt64, Self>.Load)
    -> WorldSectorStream<UInt64, Self>? {
        makeValidatedStream(maximumSectors: maximumSectors, maximumSectorBytes: maximumSectorBytes,
                            maximumResidentBytes: maximumResidentBytes, maximumConcurrentLoads: maximumConcurrentLoads,
                            jobSystem: jobSystem, residencyBudget: nil, load: load)
    }

    public static func makeValidatedStream(maximumSectors: Int,
                                           maximumSectorBytes: Int,
                                           maximumResidentBytes: Int,
                                           maximumConcurrentLoads: Int,
                                           jobSystem: EngineJobSystem? = nil,
                                           residencyBudget: ResourceResidencyBudget?,
                                           load: @escaping WorldSectorStream<UInt64, Self>.Load)
    -> WorldSectorStream<UInt64, Self>? {
        WorldSectorStream<UInt64, Self>(maximumSectors: maximumSectors,
                                        maximumSectorBytes: maximumSectorBytes,
                                        maximumResidentBytes: maximumResidentBytes,
                                        maximumConcurrentLoads: maximumConcurrentLoads,
                                        jobSystem: jobSystem,
                                        residencyBudget: residencyBudget,
                                        validate: { request, payload in
                                            Self.matches(request: request, payload: payload)
                                        },
                                        load: load)
    }
}

/// One activation owner per visible sector. Keep both requests in the stream until the
/// replacement is visible. Submitted frames can retain the old snapshot beyond window eviction.
package actor WorldSectorActivation<Render: Sendable, Collision: Sendable, Walkability: Sendable> {
    package typealias Generation = WorldSectorGeneration<Render, Collision, Walkability>
    package typealias Stream = WorldSectorStream<UInt64, Generation>

    package final class Snapshot: Sendable {
        package let generation: Generation
        package let frameOrigin: WorldPosition
        package let localOrigin: SIMD3<Float>

        /// Prepare an already loaded generation without publishing it. A synchronous native
        /// reducer still has to validate the render resources before accepting this value.
        package init?(_ generation: Generation, for request: Stream.Request,
                      relativeTo frameOrigin: WorldPosition, maximumAxisOffsetMeters: Double) {
            guard Generation.matches(request: request, payload: generation),
                  let localOrigin = generation.manifest.localOrigin(
                    relativeTo: frameOrigin, maximumAxisOffsetMeters: maximumAxisOffsetMeters
                  ) else { return nil }
            self.generation = generation
            self.frameOrigin = frameOrigin
            self.localOrigin = localOrigin
        }
    }

    private let stream: Stream
    private let sectorID: UInt64
    private var lastTick: UInt64?
    private var visible: Snapshot?
    private var stopped = false

    package init(stream: Stream, sectorID: UInt64) {
        self.stream = stream
        self.sectorID = sectorID
    }

    /// Pass the returned value to all three consumers. A failed activation freezes the
    /// previous local frame as well as the content. Retry on a later tick.
    package func beginTick(_ tick: UInt64, requesting request: Stream.Request,
                           relativeTo origin: WorldPosition, maximumAxisOffsetMeters: Double) async -> Snapshot? {
        guard !stopped, request.id == sectorID else { return nil }
        let candidate = await stream.payload(for: request)
        // The stream lookup can suspend. Never publish over a newer tick or after shutdown.
        guard !stopped else { return nil }
        if let lastTick, tick <= lastTick { return tick == lastTick ? visible : nil }
        lastTick = tick

        guard let candidate else { return visible }
        if let visible {
            let active = visible.generation.manifest
            if active == candidate.manifest {
                if visible.frameOrigin == origin { return visible }
            } else if active.transitionDecision(to: candidate.manifest, intent: .generationReplacement,
                                                destinationReady: true) != .replaceGeneration {
                return visible
            }
        }
        guard let prepared = Snapshot(candidate, for: request, relativeTo: origin,
                                      maximumAxisOffsetMeters: maximumAxisOffsetMeters) else { return visible }
        visible = prepared
        return visible
    }

    package func stop() {
        stopped = true
        visible = nil
    }
}
