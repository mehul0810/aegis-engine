/// Per-actor confirmed support contacts. The game owns surface classification,
/// impact recordings or synthesis and the monotonically increasing event IDs.
public struct SurfaceStep: Sendable {
    public enum Material: Hashable, Sendable { case stone, timber, shallowWater }
    public enum Footwear: Hashable, Sendable { case soft, hard }
    public enum Action: Hashable, Sendable { case walk, run, slide, land }
    public struct Cue: Sendable, Equatable {
        public let id: UInt64
        public let center: SIMD2<Float>
        public let material: Material
        public let footwear: Footwear
        public let action: Action
        public let wetness: Float
        public let gain: Float
        public let pitch: Float
        public let variant: Int
        public let rustle: Float
    }

    public private(set) var trail = SurfaceTransfer()
    public private(set) var lastID: UInt64?
    private var seed: UInt32

    public init(seed: UInt32) { self.seed = seed }

    @discardableResult
    public mutating func advance(seconds: Float) -> Bool { trail.advance(seconds: seconds) }

    mutating func discardMarks(for contactIDs: Set<UInt64>) {
        trail.discardMarks(for: contactIDs)
    }

    /// Call once per confirmed strike or start of slide. No contact, no cue.
    /// Reject duplicates and malformed samples before advancing variation.
    public mutating func contact(id: UInt64, grounded: Bool, at center: SIMD2<Float>, heading: Float,
                                 material: Material?, wetness: Float, force: Float, footwear: Footwear,
                                 action: Action, optionalVoice: Bool = true) -> Cue? {
        guard grounded, lastID.map({ id > $0 }) ?? true, (0...1).contains(wetness),
              force > 0, force <= 1 else { return nil }
        let surface = material ?? .stone
        let water: Float = surface == .shallowWater ? 1 : wetness
        let film = max(water, trail.moisture)
        guard trail.touch(at: center, heading: heading, wetness: water, contactID: id) else { return nil }
        lastID = id
        seed = seed &* 1664525 &+ 1013904223
        let variant = Int(seed & 3)
        let pitch: Float = (footwear == .soft ? 0.87 : 1.06) + Float(variant) * 0.025
        let gain: Float = force * (footwear == .soft ? 0.66 : 0.9)
        return Cue(id: id, center: center, material: surface, footwear: footwear, action: action, wetness: film,
                   gain: gain, pitch: pitch, variant: variant, rustle: optionalVoice ? force * 0.09 : 0)
    }
}

extension SurfaceStep.Cue {
    /// Resolve one confirmed strike in the same metre-based local frame as
    /// the listener. The deposited impact stays at the contact point.
    public func spatial(height: Float, listener: SIMD3<Float>, listenerRight: SIMD3<Float>,
                        obstruction: Float = 0) -> SpatialAudioCue? {
        let impact = SIMD3(center.x, height, center.y)
        return SpatialAudioCue(offset: impact - listener, listenerRight: listenerRight,
                               obstruction: obstruction, level: gain, pitch: pitch)
    }
}
