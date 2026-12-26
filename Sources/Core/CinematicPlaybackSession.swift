import Foundation

/// Single-owner transactional controller for the existing PCM-frame timeline.
/// It does not own renderer, animation or sound handles. The game commits its
/// resource bindings and marker consequences together before the cursor moves.
public struct CinematicPlaybackSession: Sendable {
    public enum Resource: Hashable, Sendable {
        case camera(UInt32), animation(UInt32), audio(UInt32), dialogue(UInt32)

        fileprivate var id: UInt32 {
            switch self {
            case let .camera(id), let .animation(id), let .audio(id), let .dialogue(id): id
            }
        }
    }

    public enum Command: Sendable {
        case advance(to: UInt64), seek(to: UInt64), pause(Bool), interrupt(Bool), skip, restart
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidCatalog, missingResource(Resource), rejectedCommand, invalidCheckpoint
    }

    public struct State: Equatable, Sendable {
        public let frame: UInt64
        public let paused: Bool
        public let interrupted: Bool
        public let sample: CinematicTimeline.Sample?
    }

    public struct Transition: Equatable, Sendable {
        public let before: State
        public let after: State
        /// Acquire new bindings before releasing old bindings. Unchanged IDs
        /// remain leased, even if their shot or local frame changes.
        public let acquire: [Resource]
        public let release: [Resource]
        public let markers: [CinematicTimeline.Marker]
    }

    public static let maximumCatalogResources = 1024
    private var timeline: CinematicTimeline
    private var hasApplied = false
    public var state: State { Self.state(of: timeline) }
    public var duration: UInt64 { timeline.duration }
    public var sampleRate: Int { timeline.sampleRate }

    /// Validates every authored shot against a bounded caller-owned catalog.
    /// Starts a fresh interrupted lifetime at frame zero, with no active
    /// bindings. Resume using interrupt(false) to admit the initial shot.
    /// Catalog membership does not imply a resident or ready-to-use resource.
    public init(timeline: CinematicTimeline, catalog: Set<Resource>) throws {
        guard (1...Self.maximumCatalogResources).contains(catalog.count),
              catalog.allSatisfy({ $0.id != 0 }) else { throw Failure.invalidCatalog }
        for shot in timeline.authoredShots {
            for resource in Self.resources(for: shot) {
                guard catalog.contains(resource) else { throw Failure.missingResource(resource) }
            }
        }
        var start = timeline
        start.restart()
        start.interrupted = true
        start.paused = false
        self.timeline = start
    }

    /// Stage the next timeline and resource delta without side effects.
    /// The supplied synchronous callback must apply its own binding and marker
    /// transaction atomically, or throw without committing. An invalid command
    /// never invokes the callback. If the callback throws, neither the engine
    /// cursor nor its event high-water mark advances, allowing an exact retry.
    ///
    /// This is deliberately not a thread-safe or durable effect store: call
    /// from the owning thread, with ready resources and bounded commit work.
    @discardableResult
    public mutating func apply(_ command: Command,
                               commit: (Transition) throws -> Void) throws -> Transition {
        let before = state
        var candidate = timeline
        var markers: [CinematicTimeline.Marker] = []
        switch command {
        case let .advance(target):
            guard let crossed = candidate.advance(to: target) else { throw Failure.rejectedCommand }
            markers = Array(crossed)
        case let .seek(target):
            guard candidate.seek(to: target) else { throw Failure.rejectedCommand }
        case let .pause(value):
            candidate.paused = value
        case let .interrupt(value):
            candidate.interrupted = value
        case .skip:
            candidate.skip()
        case .restart:
            candidate.restart()
        }

        let after = Self.state(of: candidate)
        let old = before.sample.map { Self.resources(for: $0.shot) } ?? []
        let next = after.sample.map { Self.resources(for: $0.shot) } ?? []
        // At most four typed bindings on either side. Preserve a stable order
        // without relying on dictionary/set iteration order.
        let change = Transition(before: before, after: after,
                                acquire: next.filter { !old.contains($0) },
                                release: old.filter { !next.contains($0) },
                                markers: markers)
        try commit(change)
        timeline = candidate
        hasApplied = true
        return change
    }

    /// Versioned cursor and consumed marker count for a consumer-owned
    /// authenticated save. Bind the definition revision to the complete
    /// authored edit, marker catalog and resource versions, not its duration.
    public func checkpoint(definitionRevision: UInt64) throws -> Data {
        guard definitionRevision != 0 else { throw Failure.invalidCheckpoint }
        var bytes = Data("AEGCIN01".utf8)
        for number in [definitionRevision, timeline.frame] {
            withUnsafeBytes(of: number.bigEndian) { bytes.append(contentsOf: $0) }
        }
        withUnsafeBytes(of: UInt16(timeline.consumedMarkerCount).bigEndian) {
            bytes.append(contentsOf: $0)
        }
        bytes.append(timeline.paused ? 1 : 0)
        return bytes
    }

    /// Restore exactly once into a fresh interrupted owner. No resources or
    /// markers are dispatched while loading; explicitly resume afterward
    /// using the normal transaction callback to acquire current bindings.
    public mutating func restoreCheckpoint(_ data: Data, definitionRevision: UInt64) throws {
        guard !hasApplied, definitionRevision != 0, data.count == 27 else {
            throw Failure.invalidCheckpoint
        }
        let bytes = Array(data)
        func number(_ offset: Int, _ width: Int) -> UInt64 {
            bytes[offset..<offset + width].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        guard bytes.prefix(8).elementsEqual("AEGCIN01".utf8),
              number(8, 8) == definitionRevision, bytes[26] <= 1 else {
            throw Failure.invalidCheckpoint
        }
        var candidate = timeline
        guard candidate.restore(frame: number(16, 8), consumedMarkers: Int(number(24, 2)),
                                paused: bytes[26] == 1) else {
            throw Failure.invalidCheckpoint
        }
        timeline = candidate
        hasApplied = true
    }

    private static func state(of timeline: CinematicTimeline) -> State {
        State(frame: timeline.frame, paused: timeline.paused,
              interrupted: timeline.interrupted, sample: timeline.sample)
    }

    private static func resources(for shot: CinematicTimeline.Shot) -> [Resource] {
        var result: [Resource] = [.camera(shot.camera)]
        if let id = shot.animation { result.append(.animation(id)) }
        if let id = shot.audio { result.append(.audio(id)) }
        if let id = shot.dialogue { result.append(.dialogue(id)) }
        return result
    }
}
