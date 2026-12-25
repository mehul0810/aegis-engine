import AegisCore
import Foundation
import simd

enum CharacterLabScenario: String, CaseIterable {
    case portrait, anatomy, movement, interaction, recovery, conversation, environment, population, replay, sustained

    var endsAtRest: Bool { self == .movement || self == .recovery || self == .replay }
    var usesGuides: Bool { self == .conversation || self == .population || self == .environment }

    var frames: [Int] {
        switch self {
        case .movement: [0, 12, 34, 52, 62, 77, 86, 95]
        case .interaction: [0, 16, 30, 44, 62, 84, 95]
        case .recovery: [0, 23, 40, 58, 92]
        case .conversation: [0, 8, 21, 35, 44, 68, 83]
        case .environment: [0, 20, 48, 72, 95]
        case .sustained: Array(0..<96)
        default: [0, 12, 19, 42, 68]
        }
    }

    var label: String {
        switch self {
        case .interaction: "Handle reach"
        case .anatomy: "Joint flexion"
        case .movement: "Stairs and turn"
        case .recovery: "Balance recovery"
        case .environment: "Gust and wetness"
        case .sustained: "Frame timing"
        default: rawValue.capitalized
        }
    }
}

enum CharacterLabLight: String, CaseIterable {
    case studio, grazing, daylight, interior, night
    typealias V = SIMD3<Float>
    var key: (direction: V, color: V, intensity: Float) {
        switch self {
        case .studio: ([-0.7, 0.82, 1], [1, 0.93, 0.86], 2.9)
        case .grazing: ([1, 0.38, 0.23], [1, 0.93, 0.86], 2.9)
        case .daylight: ([-0.42, 0.9, 0.48], [1, 0.96, 0.9], 3.9)
        case .interior: ([0.63, 0.58, 1], [1, 0.68, 0.44], 2.55)
        case .night: ([-0.96, 0.76, 0.3], [0.62, 0.72, 1], 1.85)
        }
    }
    var fill: (sky: V, ground: V) {
        switch self {
        case .daylight: ([0.57, 0.67, 0.85], [0.23, 0.2, 0.17])
        case .night: ([0.15, 0.2, 0.4], [0.09, 0.07, 0.12])
        case .interior: ([0.38, 0.31, 0.25], [0.21, 0.14, 0.1])
        default: ([0.49, 0.55, 0.67], [0.19, 0.16, 0.15])
        }
    }
}
