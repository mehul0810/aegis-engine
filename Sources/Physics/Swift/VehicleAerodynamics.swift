import Foundation
import simd

/// Quadratic aerodynamic loads in the air's reference frame. Callers choose
/// coefficients for their vehicle and apply the resulting impulse at its centre
/// of pressure before stepping the world. No wind field or chassis geometry is
/// inferred by the engine.
public struct VehicleAerodynamics: Sendable {
    public let dragArea: Float
    public let downforceArea: Float
    public let airDensity: Float

    /// Areas are dimensionless coefficients multiplied by square metres.
    /// Density is kilograms per cubic metre.
    public init?(dragArea: Float, downforceArea: Float, airDensity: Float = 1.225) {
        guard dragArea.isFinite, (0...20).contains(dragArea),
              downforceArea.isFinite, (0...20).contains(downforceArea),
              airDensity.isFinite, (0...5).contains(airDensity) else { return nil }
        self.dragArea = dragArea
        self.downforceArea = downforceArea
        self.airDensity = airDensity
    }

    /// Wind and velocity are metres per second. `up` is the chassis unit up
    /// direction. Zero relative wind produces zero load. Impulse components
    /// outside the physics API's supported range are rejected before mutation.
    public func impulse(velocity: SIMD3<Float>, wind: SIMD3<Float>, up: SIMD3<Float>,
                        seconds: Float) -> SIMD3<Float>? {
        guard seconds.isFinite, (0.001...0.05).contains(seconds),
              [velocity.x, velocity.y, velocity.z, wind.x, wind.y, wind.z,
               up.x, up.y, up.z].allSatisfy(\.isFinite),
              abs(simd_length_squared(up) - 1) <= 0.001 else { return nil }
        let relative = velocity - wind
        let speedSquared = simd_length_squared(relative)
        guard speedSquared.isFinite, speedSquared <= 1_000_000 else { return nil }
        if speedSquared == 0 { return .zero }
        let pressure = 0.5 * airDensity * speedSquared
        let result = (-relative / sqrt(speedSquared) * dragArea - up * downforceArea) * pressure * seconds
        guard [result.x, result.y, result.z].allSatisfy({ $0.isFinite && abs($0) <= 100_000 }) else { return nil }
        return result
    }

    /// Applies the load as a single point impulse. The world checks the body,
    /// point and resulting velocity before changing the chassis.
    public func apply(in world: PhysicsWorld, to body: PhysicsBody, point: SIMD3<Float>,
                      wind: SIMD3<Float>, up: SIMD3<Float>, seconds: Float) throws {
        let velocity = try world.velocity(at: point, of: body)
        guard let value = impulse(velocity: velocity, wind: wind, up: up, seconds: seconds) else {
            throw PhysicsError.invalidInput
        }
        try world.applyImpulse(value, at: point, to: body)
    }
}
