import Foundation

/// Single authoritative weather state driving rendering wetness/haze, vehicle traction,
/// spatial rain audio intensity, and NPC shelter-seeking bias in lockstep.
public struct WeatherConsequenceState: Equatable, Sendable {
    public let rainIntensity: Float        // 0...1
    public let fogDensity: Float           // 0...1
    public let windSpeedMPS: Float         // >= 0
    public let puddleWetness: Float        // 0...1 accumulated wetness

    public static let clear = WeatherConsequenceState(
        rainIntensity: 0, fogDensity: 0.02, windSpeedMPS: 1.5, puddleWetness: 0)!

    public init?(rainIntensity: Float, fogDensity: Float, windSpeedMPS: Float, puddleWetness: Float) {
        guard (0...1).contains(rainIntensity),
              (0...1).contains(fogDensity),
              windSpeedMPS.isFinite, windSpeedMPS >= 0,
              (0...1).contains(puddleWetness) else { return nil }
        self.rainIntensity = rainIntensity
        self.fogDensity = fogDensity
        self.windSpeedMPS = windSpeedMPS
        self.puddleWetness = puddleWetness
    }

    /// Advances moisture toward rain intensity, preventing overshoot and
    /// wet/dry oscillation under steady weather. Invalid nonfinite inputs
    /// leave every consequence unchanged. Negative durations remain a
    /// zero-duration update; finite target values retain their clamping rules.
    public func stepped(deltaSeconds dt: Float, targetRain: Float, targetFog: Float, targetWindMPS: Float) -> WeatherConsequenceState {
        guard dt.isFinite, targetRain.isFinite, targetFog.isFinite, targetWindMPS.isFinite else {
            return self
        }
        let clampedDT = Double(max(dt, 0))
        let rain = min(max(targetRain, 0), 1)
        let fog = min(max(targetFog, 0), 1)
        let wind = max(targetWindMPS, 0)
        let current = Double(puddleWetness)
        let equilibrium = Double(rain)
        // Work in Double to avoid overflow even for extreme finite Float
        // durations and wind inputs. Stop exactly at the target rather than
        // changing wetting/drying direction on the next simulation step.
        let nextWetness: Double
        if equilibrium > current {
            nextWetness = min(equilibrium, current + 0.08 * equilibrium * clampedDT)
        } else {
            nextWetness = max(equilibrium, current - 0.015 * (1 + Double(wind) * 0.05) * clampedDT)
        }
        return WeatherConsequenceState(rainIntensity: rain, fogDensity: fog,
                                       windSpeedMPS: wind, puddleWetness: Float(nextWetness)) ?? self
    }

    /// Tyre traction multiplier `[0.55, 1.0]` used by vehicle physics.
    public var tyreGripMultiplier: Float {
        1.0 - 0.45 * puddleWetness
    }

    /// Linear atmospheric extinction per meter used by renderer haze.
    public var fogExtinctionPerMeter: Float {
        0.0005 + fogDensity * 0.04 + rainIntensity * 0.012
    }

    /// Normalized ambient rain audio bed gain `[0, 1]`.
    public var rainAudioGain: Float {
        rainIntensity * 0.85 + puddleWetness * 0.15
    }

    /// Probability/utility bias `[0, 1]` encouraging outdoor NPCs to seek shelter.
    public var npcShelterBias: Float {
        min(max(rainIntensity * 0.8 + (windSpeedMPS / 30.0) * 0.2, 0), 1)
    }
}
