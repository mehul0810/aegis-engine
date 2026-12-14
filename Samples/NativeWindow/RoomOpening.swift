import AegisCore
import AegisMetal
import Foundation
import simd

extension RoomRoute {
    /// Independent midpoint quadrature over the door area. The sensor is
    /// two metres from the opening and level with its centre.
    private static func reference(normal: SIMD3<Double>) -> Double {
        let n = 128
        var sum = 0.0
        for y in 0..<n {
            for x in 0..<n {
                let u = (Double(x) + 0.5) * 2 / Double(n) - 1
                let v = (Double(y) + 0.5) * 2.4 / Double(n) - 1.2
                let ray = SIMD3<Double>(u, v, 2)
                let squared = simd_length_squared(ray)
                sum += max(0, simd_dot(normal, ray)) * 2 / (squared * squared)
            }
        }
        return sum * 4.8 / (Double.pi * Double(n * n))
    }

    func doorwayLight() async throws {
        let room = try Self.interior(false)
        guard let opening = RectangularLightOpening(center: [0, 1.2, room.doorway.upper.y],
            halfU: [(room.doorway.upper.x - room.doorway.lower.x) / 2, 0, 0], halfV: [0, 1.2, 0])
        else { throw RenderError.resources }
        var levels: [Float] = []
        var luminance: [Int] = []
        for (enabled, normal): (Bool, SIMD3<Float>) in [(true, [0, 0, 1]), (false, [0, 0, 1]), (true, [1, 0, 0])] {
            let visibility = enabled ? opening.diffuseVisibility(at: [0, 1.2, 1], normal: normal) : 0
            let expected = enabled ? Self.reference(normal: SIMD3<Double>(normal)) : 0
            guard abs(Double(visibility) - expected) < 0.002 else { throw RenderError.resources }
            let pixels = try await draw(scene(distance: 1, intensity: 0.15 + visibility * 10), display: true)
            var total = 0
            for row in 164..<196 {
                for x in 304..<336 { total += Int(pixels[(row * 640 + x) * 4 + 1]) }
            }
            levels.append(visibility)
            luminance.append(total)
        }
        guard luminance[0] > luminance[2], luminance[2] > luminance[1] else {
            throw RenderError.badCommand("Door light response")
        }
        print("Opening visibility", levels, "interior green sums", luminance)
    }
}
