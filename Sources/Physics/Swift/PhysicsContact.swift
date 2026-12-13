/// Rigid-body manifold observation. A body may have been removed before delivery.
/// The normal points from the first body toward the second. Ended contacts have
/// zero geometry. Negative penetration denotes a speculative contact.
public struct PhysicsContact: Sendable, Equatable {
    public enum Phase: Sendable { case began, persisted, ended }
    public let step: UInt64
    public let phase: Phase
    public let first: PhysicsBody
    public let second: PhysicsBody
    public let firstSubshape: UInt32
    public let secondSubshape: UInt32
    public let point: SIMD3<Float>
    public let normal: SIMD3<Float>
    /// Pre-solve closing speed in metres per second, not solver impulse.
    public let closingSpeed: Float
    public let penetration: Float
    public let isSensor: Bool
}

public struct PhysicsContactBatch: Sendable {
    public let events: [PhysicsContact]
    public let discardedCount: Int
}
