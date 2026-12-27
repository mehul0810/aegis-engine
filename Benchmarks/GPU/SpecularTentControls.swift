import Foundation
import simd

/// Check the density in solid angle independently of the sampler. After
/// applying the spherical Jacobian, midpoint area is exact on each full
/// and half-width patch of the bilinear interpolant.
enum SpecularTentControls {
    static func integralError(_ density: SpecularTentDistribution,
                              width: Int, height: Int) -> Double {
        func interval(_ i: Int, _ extent: Int) -> (mid: Double, span: Double) {
            let start = max(0, Double(i) - 0.5)
            let end = min(Double(extent), Double(i) + 0.5)
            return ((start + end) / (2 * Double(extent)), (end - start) / Double(extent))
        }
        var total = 0.0
        for row in 0...height {
            let y = interval(row, height)
            let theta = y.mid * Double.pi
            for column in 0...width {
                let x = interval(column, width)
                let phi = (x.mid - 0.5) * 2 * Double.pi
                let d = SIMD3<Double>(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
                let p = density.pdf(d)
                guard p.isFinite, p >= 0 else { return .infinity }
                total += p * 2 * Double.pi * Double.pi * sin(theta) * x.span * y.span
            }
        }
        return abs(total - 1)
    }

    /// Unit impulses exercise wrap and mirrored support at both polar caps.
    /// Reloading a sample through the same PDF alone would miss a shared bug.
    static func pass() -> Bool {
        func make(_ p: [Double]) -> SpecularTentDistribution? {
            SpecularTentDistribution(width: 8, height: 4, probabilities: p)
        }
        let zero = [Double](repeating: 0, count: 32)
        var invalid = zero
        invalid[0] = .nan
        guard make([]) == nil, make(zero) == nil, make(invalid) == nil,
              SpecularTentDistribution(width: .max, height: .max, probabilities: zero) == nil,
              let uniform = make(Array(repeating: 1.0 / 32, count: 32)),
              integralError(uniform, width: 8, height: 4) < 1e-8 else { return false }

        // Use an analytic density at the exact center, independent of
        // both the three-stream sampler and its directional PDF reload.
        func center(_ d: SpecularTentDistribution, _ column: Double,
                    _ index: Int, _ mass: Double) -> Bool {
            let theta = Double.pi * (Double(index / 8) + 0.5) / 4
            let phi = Double.pi * ((Double(index % 8) + 0.5) / 4 - 1)
            let expected = SIMD3<Double>(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
            let pdf = mass * 32 / (2 * Double.pi * Double.pi * sin(theta))
            let a = d.sample(column: column, u: 0.5, v: 0.5)
            let b = d.sample(column: column, u: 0.5, v: 0.5)
            return simd_distance(a.direction, expected) < 1e-12 && abs(a.pdf - pdf) < 1e-12
                && abs(d.pdf(expected) - pdf) < 1e-12 && abs(d.pdf(a.direction) - pdf) < 1e-12
                && a.direction == b.direction && a.pdf == b.pdf
        }
        // Skip zero-mass plateaus at the start, breakpoint and end.
        var split = zero
        split[6] = 0.25
        split[13] = 0.75
        guard let two = make(split),
              center(two, 0, 6, 0.25), center(two, 0.25.nextDown, 6, 0.25),
              center(two, 0.25, 13, 0.75), center(two, 1.0.nextDown, 13, 0.75),
              two.sample(column: .nan, u: 0.5, v: 0.5).direction == .zero,
              two.sample(column: 0.5, u: 1, v: 0.5).pdf == 0,
              two.sample(column: 0.5, u: 0.5, v: -.infinity).pdf == 0,
              two.pdf(.zero) == 0, two.pdf([0, .nan, 0]) == 0 else { return false }

        for south in [false, true] {
            var impulse = zero
            impulse[south ? 31 : 0] = 1
            guard let density = make(impulse),
                  center(density, 0.5, south ? 31 : 0, 1),
                  density.sample(column: 0.5, u: 0.5, v: south ? 0.875 : 0.125).pdf == 0,
                  integralError(density, width: 8, height: 4) < 1e-8 else { return false }
            // ±0.75 texel, so a quarter of the basis weight wraps around
            // the seam. The folded cap preserves the entire vertical weight.
            let offset = south ? 0.96875 : 0.03125
            let sample = density.sample(column: 0.5, u: offset, v: offset)
            let theta = Double.pi * (south ? 3.75 : 0.25) / 4
            let phi = Double.pi * (south ? -0.9375 : 0.9375)
            let expected = SIMD3<Double>(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
            let pdf = 0.25 * 32 / (2 * Double.pi * Double.pi * sin(theta))
            guard simd_distance(sample.direction, expected) < 1e-12, abs(sample.pdf - pdf) < 1e-12,
                  abs(density.pdf(expected) - pdf) < 1e-12 else { return false }
        }
        return true
    }
}

/// Extra original scenes fixed before evaluating the selected estimator.
/// Longitude wraps between columns 63 and 0. The second map lights a pole.
func makeSeamHDRProbes() throws -> [SyntheticHDRProbe] {
    var arcade = [SIMD3<Double>](), canopy = [SIMD3<Double>]()
    arcade.reserveCapacity(2_048)
    canopy.reserveCapacity(2_048)
    for y in 0..<32 {
        let h = max(0, cos(Double.pi * (Double(y) + 0.5) / 32))
        for x in 0..<64 {
            var copper = SIMD3<Double>(0.09, 0.08, 0.07) + SIMD3<Double>(0.24, 0.32, 0.49) * h
            if (x == 63 || x == 0) && (11...13).contains(y) { copper += [26, 10.5, 3.25] }
            if x == 63 && y == 12 { copper += [4.5, 3, 1] }
            if (43...48).contains(x) && x != 46 && (8...13).contains(y) { copper += [2.7, 5.4, 9.3] }
            if (18...31).contains(x) && (19...22).contains(y) { copper += [0.68, 0.31, 0.16] }
            arcade.append(copper)

            var glass = SIMD3<Double>(0.045, 0.052, 0.07) + SIMD3<Double>(0.83, 1.05, 1.38) * h
            if y == 0 && (11...19).contains(x) { glass += [11, 18, 29] }
            if y == 1 && (13...17).contains(x) { glass += [3.5, 5.5, 8.5] }
            if (23...25).contains(x) && (10...16).contains(y) { glass += [13, 5.75, 1.35] }
            if x == 24 && y == 13 { glass += [15.5, 7.25, 2] }
            if (35...56).contains(x) && y == 6 { glass += [0.85, 2.6, 5.4] }
            canopy.append(glass)
        }
    }
    return try [SyntheticHDRProbe(name: "copper-arcade", width: 64, height: 32, pixels: arcade),
                SyntheticHDRProbe(name: "glass-canopy", width: 64, height: 32, pixels: canopy)]
}

func seamHDRViews() -> [HeldView] {
    let directions: [(Double, Double, Double, Double)] = [
        (179.35, 40.3125, -1, 30), (75.9375, 15.3125, -1, 55),
        (-92.8125, 44.0625, 1, 41.25), (-42.1875, 7.6875, -1, 68.25),
        (118.125, 0, -1, 36.5625), (151.875, 76.875, 1, 22.5),
    ]
    let radians = Double.pi / 180
    return directions.enumerated().map { index, direction in
        let a = direction.0 * radians, e = direction.1 * radians
        let n = SIMD3<Double>(sin(e) * cos(a), cos(e), sin(e) * sin(a))
        let t = SIMD3<Double>(cos(e) * cos(a), -sin(e), cos(e) * sin(a))
        let axis = ProbeSurfaceBasis(normal: n).localDirection(t)
        return HeldView(name: "seam-view-\(index)", nv: cos(direction.3 * radians),
                        sign: direction.2, azimuth: atan2(axis.y, axis.x), normal: n)
    }
}
