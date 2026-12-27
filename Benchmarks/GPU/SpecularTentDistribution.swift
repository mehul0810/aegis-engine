import Foundation
import simd

/// Density in continuous texture space. A texel contributes a separable
/// linear basis with support extending one texel either side of its center.
/// Masses are normalized by the importance sampler that owns this query.
struct SpecularTentDistribution {
    private let width: Int
    private let height: Int
    private let cumulative: [Double]
    let probabilitySum: Double
    let reconstructionError: Double
    var logicalBytes: Int { cumulative.count * MemoryLayout<Double>.stride }

    init?(width: Int, height: Int, probabilities: [Double]) {
        guard (8...128).contains(width), (4...64).contains(height),
              probabilities.count == width * height else { return nil }
        var running = 0.0
        var cumulative = [Double]()
        var error = 0.0
        cumulative.reserveCapacity(probabilities.count)
        for mass in probabilities {
            guard mass.isFinite, (0...1).contains(mass) else { return nil }
            let previous = running
            running += mass
            cumulative.append(running)
            error = max(error, abs((running - previous) - mass))
        }
        guard abs(running - 1) <= 1e-12, error <= 1e-12 else { return nil }
        self.width = width
        self.height = height
        self.cumulative = cumulative
        probabilitySum = running
        reconstructionError = error
    }

    /// Invert the CDF once, then sample a triangular filter centered on
    /// the selected texel. Base selection and within-texel offsets use
    /// the original three independent shifted streams.
    func sample(column: Double, u: Double, v: Double)
        -> (direction: SIMD3<Double>, pdf: Double) {
        guard (0..<1).contains(column), (0..<1).contains(u), (0..<1).contains(v) else {
            return (.zero, 0)
        }
        let target = min(column * probabilitySum, probabilitySum.nextDown)
        var low = 0, high = cumulative.count - 1
        while low < high {
            let middle = (low + high) / 2
            if target < cumulative[middle] { high = middle } else { low = middle + 1 }
        }
        let selected = low % width, row = low / width
        func offset(_ t: Double) -> Double {
            t < 0.5 ? sqrt(2 * t) - 1 : 1 - sqrt(2 * (1 - t))
        }
        let x = Double(selected) + 0.5 + offset(u)
        let rawY = Double(row) + 0.5 + offset(v)
        let y = min(abs(rawY), 2 * Double(height) - rawY)
        let phi = 2 * Double.pi * (x / Double(width) - 0.5)
        let theta = Double.pi * y / Double(height)
        let sinTheta = sin(theta)
        let direction = SIMD3<Double>(sinTheta * cos(phi), cos(theta), sinTheta * sin(phi))
        return (direction, tentPDF(x: x, y: y, sinTheta: sinTheta))
    }

    private func tentPDF(x: Double, y: Double, sinTheta: Double) -> Double {
        // Wrapping longitude and reflecting the two latitude half-caps
        // yields the same linear basis as wrapping and clamping the taps.
        guard sinTheta > 0, y > 0, y < Double(height) else { return 0 } // exact poles
        let i = Int(floor(x - 0.5)), j = Int(floor(y - 0.5))
        let tx = x - 0.5 - Double(i), ty = y - 0.5 - Double(j)
        func weight(_ a: Int, _ b: Int) -> Double {
            let index = min(max(b, 0), height - 1) * width + (a + width) % width
            return cumulative[index] - (index == 0 ? 0 : cumulative[index - 1])
        }
        let top = weight(i, j) * (1 - tx) + weight(i + 1, j) * tx
        let bottom = weight(i, j + 1) * (1 - tx) + weight(i + 1, j + 1) * tx
        // A unit texel in map coordinates subtends 2π² sin(θ) / (W H) sr.
        let density = top * (1 - ty) + bottom * ty
        return density * Double(width * height) / (2 * Double.pi * Double.pi * sinTheta * probabilitySum)
    }

    func pdf(_ direction: SIMD3<Double>) -> Double {
        let lengthSquared = simd_length_squared(direction)
        guard lengthSquared.isFinite, lengthSquared > 0 else { return 0 }
        let d = simd_normalize(direction)
        let sinTheta = hypot(d.x, d.z)
        let x = (atan2(d.z, d.x) / (2 * Double.pi) + 0.5) * Double(width)
        let y = atan2(sinTheta, d.y) * (Double(height) / Double.pi)
        return tentPDF(x: x, y: y, sinTheta: sinTheta)
    }
}
