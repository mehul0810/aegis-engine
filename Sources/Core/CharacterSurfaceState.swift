import Foundation

/// Per-character exposure history. The caller supplies the same weather
/// sample as the scene plus shelter, effort and contacts in [0, 1].
/// Times are artistic response constants in seconds, not physiology.
public struct CharacterSurfaceState: Sendable, Equatable {
    public private(set) var rain: Float = 0
    public private(set) var sweat: Float = 0
    public private(set) var soil: Float = 0
    public private(set) var fabric: Float = 0

    public init() {}

    /// Integrate pickup and removal together under a constant input. A
    /// shelter stops new rain without erasing water retained by the cloth.
    /// A rejected step leaves every channel unchanged.
    @discardableResult
    public mutating func advance(weather: WeatherConsequenceState, shelter: Float,
                                 exertion: Float, soilContact: Float, seconds: Float) -> Bool {
        guard (0...1).contains(shelter), (0...1).contains(exertion),
              (0...1).contains(soilContact), seconds > 0, seconds <= 0.1 else { return false }
        let exposure = 1 - shelter
        let wind = min(weather.windSpeedMPS, 24) * exposure
        let shower = weather.rainIntensity * exposure
        let evaporation = (1 + wind * 0.06)
        func integrate(_ old: Float, gain: Float, loss: Float) -> Float {
            let total = gain + loss
            if total == 0 { return old }
            let amount = -expm1f(-total * seconds)
            return min(1, max(0, old + (gain / total - old) * amount))
        }
        rain = integrate(rain, gain: 1.2 * shower, loss: 0.19 * evaporation)
        sweat = integrate(sweat, gain: 0.17 * exertion, loss: 0.08 * evaporation + 0.42 * shower)
        soil = integrate(soil, gain: 0.9 * soilContact, loss: 0.29 * shower)
        fabric = integrate(fabric, gain: 0.55 * shower + 0.04 * exertion, loss: 0.042 * evaporation)
        return true
    }
}
