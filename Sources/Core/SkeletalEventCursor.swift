import CryptoKit
import Foundation

/// Delivers markers on an accepted integer timeline, independent of render samples.
/// Keep one cursor per playback lifetime, outside rollback snapshots. Retain its
/// high-water mark across corrections. Reset only for a genuinely new playback.
public struct SkeletalEventCursor: Sendable {
    public enum CheckpointError: Error, Equatable, Sendable { case bounds, malformed, incompatible, regression }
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

    private func checkpointIdentity(maximumMarkers: Int) throws -> [UInt8] {
        guard maximumMarkers > 0, markers.count <= maximumMarkers else { throw CheckpointError.bounds }
        var writer = SkeletalIdentityWriter()
        writer.word(0x4145475345494431) // AEGSEID1
        writer.word(duration); writer.word(looping ? 1 : 0); writer.word(UInt64(limit))
        writer.word(UInt64(markers.count))
        for marker in markers { writer.word(marker.tick); writer.word(UInt64(marker.id)) }
        return writer.finish()
    }

    /// Persist only a committed high-water mark. The game must atomically save
    /// its effect state with this record and use a unique ID for each playback
    /// lifetime. Forward seeks can skip markers and are not acknowledgements.
    public func checkpoint(contentID: UInt64, lifetimeID: UInt64, maximumMarkers: Int) throws -> Data {
        guard contentID != 0, lifetimeID != 0 else { throw CheckpointError.incompatible }
        let identity = try checkpointIdentity(maximumMarkers: maximumMarkers)
        var data = Data("AEGSEC01".utf8)
        for value in [contentID, lifetimeID, consumedThrough] {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: identity)
        data.append(contentsOf: SHA256.hash(data: data))
        return data
    }

    /// The caller supplies the mark committed with its effects. A stale record
    /// cannot rewind an already-used cursor. The checksum is not authentication.
    public mutating func restoreCheckpoint(_ data: Data, contentID: UInt64, lifetimeID: UInt64,
                                           committedThrough: UInt64, maximumMarkers: Int) throws {
        guard data.count == 96 else { throw CheckpointError.bounds }
        let bytes = [UInt8](data)
        guard Array(bytes.prefix(8)) == Array("AEGSEC01".utf8),
              SHA256.hash(data: Data(bytes.dropLast(32))).elementsEqual(bytes.suffix(32)) else {
            throw CheckpointError.malformed
        }
        func word(_ start: Int) -> UInt64 {
            bytes[start..<(start + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard contentID != 0, lifetimeID != 0, word(8) == contentID, word(16) == lifetimeID,
              word(24) == committedThrough else { throw CheckpointError.incompatible }
        guard Array(bytes[32..<64]) == (try checkpointIdentity(maximumMarkers: maximumMarkers)) else {
            throw CheckpointError.incompatible
        }
        guard committedThrough >= consumedThrough else { throw CheckpointError.regression }
        consumedThrough = committedThrough
    }
}
