import AegisCore
import AegisMetal
import AegisPhysics
import Foundation
import simd

/// A padded slider meets the stationary shoulder proxy after the reach.
/// Pre-roll one bounded Jolt take so preview samples never step physics.
struct RigReaction {
    private static let start = 430
    private let positions: [SIMD3<Float>]
    let onset: Int
    let speed: Float
    private var events: SkeletalEventCursor
    private(set) var delivered = [SkeletalEventCursor.Marker]()
    private(set) var activated: Int?

    init(shoulder: SIMD3<Float>, window: SkeletalBody.SwingWindow) throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        try world.enableContactEvents(capacity: 8)
        let proxy = try world.createBox(position: shoulder, halfExtent: [0.13,0.12,0.30], motion: .stationary)
        let start = shoulder + SIMD3<Float>(0,0,0.84)
        let slider = try world.createBox(position: start, halfExtent: SIMD3(repeating: 0.09), motion: .dynamic)
        try world.applyImpulse([0,0,-0.9], to: slider)
        var samples = [start]
        var contact: (Int, Float)?
        for step in 1...60 {
            try world.step(seconds: 1 / 60)
            let batch = try world.drainContactEvents()
            guard batch.discardedCount == 0 else { throw RenderError.resources }
            for event in batch.events where event.phase == .began {
                let normal = event.first == proxy ? event.normal : -event.normal
                guard contact == nil, Set([event.first, event.second]) == Set([proxy, slider]),
                      normal.z > 0.99, event.closingSpeed > 0, event.closingSpeed.isFinite else {
                    throw RenderError.badCommand("Unexpected shoulder contact")
                }
                contact = (Self.start + step, event.closingSpeed)
            }
            samples.append(try world.transform(of: slider).position)
        }
        guard let (tick, closing) = contact, (456...470).contains(tick) else {
            throw RenderError.badCommand("Expected one shoulder contact after release")
        }
        positions = samples
        onset = tick
        speed = closing
        // Route markers survive clip changes and interrupted crossfades.
        guard window.duration == 32, let landing = Int(exactly: window.touchdown) else {
            throw RenderError.badCommand("Expected whole-tick touchdown")
        }
        let times = [30,62,94,126,158,190,246,278].map { $0 + landing }
            + [370,416,tick,480 + landing,512 + landing]
        let ids: [UInt32] = [1,2,1,2,1,2,1,2,3,4,5,1,2]
        let track = zip(times, ids).map { SkeletalEventCursor.Marker(tick: UInt64($0), id: $1) }
        guard let cursor = SkeletalEventCursor(markers: track, duration: 576, looping: false, maximumDeliveries: 16)
        else { throw RenderError.resources }
        events = cursor
    }

    mutating func accept(_ tick: Int) throws {
        guard tick >= 0, let batch = events.advance(through: UInt64(tick)) else { throw RenderError.resources }
        for marker in batch {
            if marker.id == 5 { activated = Int(marker.tick) }
            delivered.append(marker)
        }
    }

    private struct SavedMarker: Codable, Equatable {
        let tick: UInt64
        let id: UInt32
        init(_ marker: SkeletalEventCursor.Marker) { tick = marker.tick; id = marker.id }
    }
    private struct Saved: Codable {
        let version: Int
        let tick: Int
        let onset: Int
        let speedBits: UInt32
        let effects: [SavedMarker]
        let cursor: Data
    }
    // These IDs belong to this disposable one-shot lab take, not to a game.
    private static let contentID: UInt64 = 0x52494745564e5431
    private static let lifetimeID: UInt64 = 1

    func checkpoint(at tick: Int) throws -> Data {
        guard (0...576).contains(tick), events.consumedThrough == UInt64(tick) else { throw RenderError.resources }
        let saved = Saved(version: 1, tick: tick, onset: onset, speedBits: speed.bitPattern,
                          effects: delivered.map(SavedMarker.init),
                          cursor: try events.checkpoint(contentID: Self.contentID, lifetimeID: Self.lifetimeID,
                                                        maximumMarkers: 16))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(saved)
    }

    mutating func restoreCheckpoint(_ data: Data) throws -> Int {
        guard data.count <= 4096 else { throw RenderError.resources }
        let saved = try JSONDecoder().decode(Saved.self, from: data)
        guard saved.version == 1, (0...576).contains(saved.tick), saved.onset == onset,
              saved.speedBits == speed.bitPattern,
              saved.effects.count <= 13 else { throw RenderError.resources }
        // The lab's effects must match a fresh take, not merely a valid cursor.
        var expected = self
        expected.events.reset()
        expected.delivered.removeAll()
        expected.activated = nil
        try expected.accept(saved.tick)
        guard saved.effects == expected.delivered.map(SavedMarker.init) else { throw RenderError.resources }
        var candidate = self
        try candidate.events.restoreCheckpoint(saved.cursor, contentID: Self.contentID, lifetimeID: Self.lifetimeID,
                                               committedThrough: UInt64(saved.tick), maximumMarkers: 16)
        candidate.delivered = expected.delivered
        candidate.activated = expected.activated
        self = candidate
        return saved.tick
    }

    func position(at time: Float) -> SIMD3<Float> {
        let f = min(Float(positions.count - 1), max(0, time - Float(Self.start)))
        let i = min(positions.count - 2, Int(f))
        return positions[i] + (positions[i+1] - positions[i]) * (f - Float(i))
    }

    func roll(at time: Float) -> Float {
        guard let activated else { return 0 }
        let t = time - Float(activated)
        return -min(0.12, speed * 0.14) * RigMotion.ease(t / 5) * RigMotion.ease((30 - t) / 25)
    }
}
