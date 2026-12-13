import Foundation

/// A one-axis compliant rigid box. Its shape does not deform; the bounded
/// displacement is available to drive a consumer-owned visual deformation.
/// This approximation uses a kinematic collider and a critically damped spring.
public final class CompliantProp {
    public enum Failure: Error, Equatable { case invalidInput, unloaded }
    private let world: PhysicsWorld
    private let rest: SIMD3<Float>
    private let maximum: Float
    private let frequency: Float
    private var body: PhysicsBody?
    public private(set) var displacement: Float = 0
    private var speed: Float = 0

    public init(world: PhysicsWorld, position: SIMD3<Float>, halfExtent: SIMD3<Float>,
                maximumDisplacement: Float, angularFrequency: Float) throws {
        guard maximumDisplacement.isFinite, (0.001...1).contains(maximumDisplacement),
              angularFrequency.isFinite, (1...20).contains(angularFrequency) else { throw Failure.invalidInput }
        self.world = world
        rest = position
        maximum = maximumDisplacement
        frequency = angularFrequency
        body = try world.createBox(position: position, halfExtent: halfExtent, motion: .kinematic)
    }

    deinit { if let body { try? world.remove(body) } }

    /// A bounded signed displacement request in metres.
    public func displace(_ meters: Float) throws {
        guard body != nil else { throw Failure.unloaded }
        guard meters.isFinite else { throw Failure.invalidInput }
        displacement = max(-maximum, min(maximum, displacement + meters))
        speed = 0
    }

    /// Move the collider and then step the world with the same time interval.
    public func advance(seconds: Float) throws {
        guard let body else { throw Failure.unloaded }
        guard seconds.isFinite, seconds > 0, seconds <= 0.05 else { throw Failure.invalidInput }
        // Exact critical damping avoids unstable explicit integration at the permitted limits.
        let b = speed + frequency * displacement
        let decay = exp(-frequency * seconds)
        let next = (displacement + b * seconds) * decay
        let nextSpeed = (speed - frequency * b * seconds) * decay
        try world.moveKinematic(body, to: rest + [next, 0, 0], seconds: seconds)
        displacement = next
        speed = nextSpeed
    }

    public func unload() throws {
        if let body { try world.remove(body); self.body = nil }
    }
}
