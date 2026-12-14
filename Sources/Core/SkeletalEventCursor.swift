/// Delivers markers on an accepted integer timeline, independent of render samples.
/// Keep one cursor per playback lifetime, outside rollback snapshots. Retain its
/// high-water mark across corrections. Reset only for a genuinely new playback.
public struct SkeletalEventCursor: Sendable {
    public struct Marker: Equatable, Sendable {
        public let tick: UInt64
        public let id: UInt32
        public init(tick: UInt64, id: UInt32) {
            self.tick = tick
            self.id = id
        }
    }

    private let markers: [Marker]
    private let duration: UInt64
    private let looping: Bool
    private let limit: Int
    public private(set) var consumedThrough: UInt64 = 0

    /// Supply one cycle ordered by (tick, id). Ticks range from 1 through
    /// duration inclusive. A boundary marker belongs to the ending cycle.
    public init?(markers: [Marker], duration: UInt64, looping: Bool, maximumDeliveries: Int) {
        guard (1...4096).contains(markers.count), (1...4096).contains(maximumDeliveries),
              duration > 0 else { return nil }
        var previous = Marker(tick: 0, id: 0)
        var simultaneous = 0
        for marker in markers {
            simultaneous = marker.tick == previous.tick ? simultaneous + 1 : 1
            guard simultaneous <= maximumDeliveries, marker.tick > 0, marker.tick <= duration,
                  (marker.tick, marker.id) > (previous.tick, previous.id) else { return nil }
            previous = marker
        }
        self.markers = markers
        self.duration = duration
        self.looping = looping
        limit = maximumDeliveries
    }

    /// Returns absolute ticks. An over-budget interval returns nil without
    /// consuming anything. Retry in shorter intervals, or explicitly seek.
    public mutating func advance(through tick: UInt64) -> [Marker]? {
        guard tick > consumedThrough else { return [] }
        var base = looping ? consumedThrough - consumedThrough % duration : 0
        var result = [Marker]()
        // Every full cycle contributes at least one marker. Even UInt64.max
        // jumps stop after the delivery limit plus two partial cycles.
        cycles: while base < tick {
            for marker in markers {
                guard marker.tick <= tick - base else { break cycles }
                let absolute = base + marker.tick
                if absolute > consumedThrough {
                    guard result.count < limit else { return nil }
                    result.append(Marker(tick: absolute, id: marker.id))
                }
            }
            guard looping, duration < tick - base else { break }
            base += duration
        }
        consumedThrough = tick
        return result
    }

    /// Skip effects on forward seeks. Backward seeks never re-arm them.
    public mutating func seek(to tick: UInt64) { consumedThrough = max(consumedThrough, tick) }

    public mutating func reset() { consumedThrough = 0 }
}
