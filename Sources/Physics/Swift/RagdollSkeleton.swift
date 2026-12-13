import Foundation
import simd

/// A game-authored, parent-first joint frame in world coordinates.
public struct RagdollJointDefinition: Sendable {
    public let parent: Int
    public let anchor: SIMD3<Float>
    public let twistAxis: SIMD3<Float>
    public let planeAxis: SIMD3<Float>
    public let swingRadians: Float
    public let twistMinimum: Float
    public let twistMaximum: Float

    public init(parent: Int, anchor: SIMD3<Float>, twistAxis: SIMD3<Float>, planeAxis: SIMD3<Float>,
                swingRadians: Float, twistMinimum: Float, twistMaximum: Float) {
        self.parent = parent
        self.anchor = anchor
        self.twistAxis = twistAxis
        self.planeAxis = planeAxis
        self.swingRadians = swingRadians
        self.twistMinimum = twistMinimum
        self.twistMaximum = twistMaximum
    }
}

/// Caller-authored body chain and joints. The caller orders all simulation and animation
/// operations on one executor and retains ownership of bodies and world.
public final class RagdollSkeleton {
    private let world: PhysicsWorld
    private let bodies: [PhysicsBody]
    private let parents: [Int]
    private var joints: [PhysicsJoint]
    private var chain: PhysicsCollisionChain?
    private var weight: Float = 0

    /// Body zero is root. Each subsequent definition refers to its parent by index.
    /// Self-collisions are disabled for all bodies in this chain.
    public init(world: PhysicsWorld, bodies: [PhysicsBody], joints definitions: [RagdollJointDefinition]) throws {
        guard (2...64).contains(bodies.count), definitions.count == bodies.count - 1,
              Set(bodies).count == bodies.count else { throw PhysicsError.invalidInput }
        for (index, definition) in definitions.enumerated() where !(0...index).contains(definition.parent) {
            throw PhysicsError.invalidInput
        }
        self.world = world
        self.bodies = bodies
        self.parents = [-1] + definitions.map(\.parent)
        self.joints = []
        self.chain = try world.createCollisionChain(bodies)
        do {
            for (index, d) in definitions.enumerated() {
                joints.append(try world.createJoint(bodies[d.parent], bodies[index + 1], anchor: d.anchor,
                    twistAxis: d.twistAxis, planeAxis: d.planeAxis, swingRadians: d.swingRadians,
                    twistMinimum: d.twistMinimum, twistMaximum: d.twistMaximum))
            }
        } catch {
            for joint in joints.reversed() { try? world.remove(joint) }
            if let chain { try? world.remove(chain) }
            self.chain = nil
            throw error
        }
    }

    deinit { try? close() }

    /// Releases joints first, then restores normal collisions. Bodies remain owned by the caller.
    public func close() throws {
        while let joint = joints.last {
            try world.remove(joint)
            joints.removeLast()
        }
        if let chain {
            try world.remove(chain)
            self.chain = nil
        }
    }

    /// Rate-limited visual blending weight. This does not drive physics bodies toward animation.
    public func advanceBlend(target: Float, seconds: Float, ratePerSecond: Float) throws -> Float {
        guard target.isFinite, (0...1).contains(target), seconds.isFinite, (0...0.1).contains(seconds),
              ratePerSecond.isFinite, (0...100).contains(ratePerSecond), chain != nil else {
            throw PhysicsError.invalidInput
        }
        let amount = seconds * ratePerSecond
        weight += min(amount, max(-amount, target - weight))
        return weight
    }

    /// Converts the blended world poses to parent-local poses for the game animation system.
    /// Animation and physics arrays use this skeleton's body order.
    public func blendedLocalPose(animationWorld: [RagdollBonePose]) throws -> [RagdollBonePose] {
        guard chain != nil else { throw PhysicsError.invalidInput }
        let physics = try bodies.map { body -> RagdollBonePose in
            guard let value = RagdollBonePose(try world.transform(of: body)) else {
                throw PhysicsError.simulationFailed
            }
            return value
        }
        guard let blended = RagdollPose.blend(animation: animationWorld, physics: physics, weight: weight)
        else { throw PhysicsError.invalidInput }
        var local = [blended[0]]
        local.reserveCapacity(blended.count)
        for index in 1..<blended.count {
            let parent = blended[parents[index]]
            let child = blended[index]
            let inverse = simd_quatf(vector: parent.rotation).inverse
            let position = inverse.act(child.position - parent.position)
            let rotation = (inverse * simd_quatf(vector: child.rotation)).normalized.vector
            guard let pose = RagdollBonePose(position: position, rotation: rotation) else {
                throw PhysicsError.simulationFailed
            }
            local.append(pose)
        }
        return local
    }
}
