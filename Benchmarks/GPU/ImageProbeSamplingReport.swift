import AegisMetal
import Foundation
import simd

/// Reference proposal for a piecewise-constant lat-long image. Probabilities
/// are measured per steradian, including the texels nearest the poles.
private struct ImageProbeProposal {
    let width: Int
    let height: Int
    let limits: [Double]
    let cdf: [Double]
    let rgb: [SIMD3<Float>]
    let longitudeStep: Double

    init?(width: Int, height: Int, rgb: [SIMD3<Float>]) {
        typealias Probe = StreetDiffuseEnvironmentProbe
        guard (Probe.minimumWidth...Probe.maximumWidth).contains(width),
              (Probe.minimumHeight...Probe.maximumHeight).contains(height),
              rgb.count == width * height,
              rgb.allSatisfy({ (0...Probe.maximumRadiance).contains($0.x)
                  && (0...Probe.maximumRadiance).contains($0.y)
                  && (0...Probe.maximumRadiance).contains($0.z) }) else { return nil }
        self.width = width
        self.height = height
        self.rgb = rgb
        let longitudeStep = 2 * Double.pi / Double(width)
        self.longitudeStep = longitudeStep
        let limits = (0...height).map { cos(Double.pi * Double($0) / Double(height)) }
        self.limits = limits
        let luma = SIMD3<Double>(0.2126, 0.7152, 0.0722)
        let weights = rgb.indices.map { i in
            let y = i / width
            let angle = longitudeStep * (limits[y] - limits[y + 1])
            return simd_dot(Self.doubleColor(rgb[i]), luma) * angle
        }
        let total = weights.reduce(0, +)
        var accum = 0.0
        var cdf = [Double]()
        cdf.reserveCapacity(rgb.count)
        for i in weights.indices {
            let y = i / width
            let uniform = longitudeStep * (limits[y] - limits[y + 1]) / (4 * Double.pi)
            accum += total == 0 ? uniform : uniform / 16 + (weights[i] / total) * (15.0 / 16)
            cdf.append(accum)
        }
        cdf[cdf.count - 1] = 1
        self.cdf = cdf
    }

    var proposalBytes: Int { (cdf.count + limits.count) * MemoryLayout<Double>.stride }

    func texel(_ direction: SIMD3<Double>) -> Int {
        let longitude = atan2(direction.z, direction.x)
        let polar = acos(max(-1, min(1, direction.y)))
        let x = min(width - 1, Int((longitude + .pi) / longitudeStep))
        let y = min(height - 1, Int(polar / .pi * Double(height)))
        return y * width + x
    }

    func pdf(_ index: Int) -> Double {
        let y = index / width
        let previous = index == 0 ? 0 : cdf[index - 1]
        return (cdf[index] - previous) / (longitudeStep * (limits[y] - limits[y + 1]))
    }

    /// The inputs lie strictly inside [0, 1) in this benchmark's sequence.
    func sample(_ choice: Double, _ u: Double, _ v: Double) -> SIMD3<Double> {
        var low = 0
        var high = cdf.count - 1
        while low < high {
            let middle = (low + high) / 2
            if choice < cdf[middle] { high = middle } else { low = middle + 1 }
        }
        let polar = low / width
        let y = limits[polar] + (limits[polar + 1] - limits[polar]) * v
        let longitude = (Double(low % width) + u) * longitudeStep - .pi
        let radius = sqrt(max(0, 1 - y * y))
        return SIMD3(radius * cos(longitude), y, radius * sin(longitude))
    }

    static func doubleColor(_ rgb: SIMD3<Float>) -> SIMD3<Double> {
        SIMD3(Double(rgb.x), Double(rgb.y), Double(rgb.z))
    }
}

private struct ImageSpecularView {
    let name: String
    let normal: SIMD3<Double>
    let tangent: SIMD3<Double>
    let view: SIMD3<Double>
    let nv: Double
    let a2: Double
    let gv: Double
    let f0: SIMD3<Double>

    init(_ name: String, normal: SIMD3<Double>, nv: Double, roughness: Double, metallic: Bool) {
        self.name = name
        let n = simd_normalize(normal)
        let t = simd_normalize(simd_cross(SIMD3<Double>(0, 0, 1), n))
        self.normal = n
        tangent = t
        self.nv = nv
        view = t * sqrt(1 - nv * nv) + n * nv
        a2 = pow(roughness, 4)
        gv = nv + sqrt(a2 + (1 - a2) * nv * nv)
        f0 = metallic ? probeBase : SIMD3(repeating: 0.04)
    }

    func halfVector(_ u: Double, _ azimuth: Double) -> SIMD3<Double> {
        let nh = sqrt((1 - u) / (1 + (a2 - 1) * u))
        let radius = sqrt(max(0, 1 - nh * nh))
        let bitangent = simd_cross(normal, tangent)
        return nh * normal + radius * (cos(azimuth) * tangent + sin(azimuth) * bitangent)
    }

    // Specular integrand includes NoL. The PDF is over reflected light, not H.
    func evaluate(_ light: SIMD3<Double>) -> (integrand: SIMD3<Double>, ggxPDF: Double) {
        let nl = simd_dot(normal, light)
        guard nl > 0 else { return (.zero, 0) }
        let h = simd_normalize(view + light)
        let nh = min(1, simd_dot(normal, h))
        let vh = min(1, simd_dot(view, h))
        guard nh > 0, vh > 0 else { return (.zero, 0) }
        let d = (1 - nh) * (1 + nh) + a2 * nh * nh
        let distribution = a2 / (Double.pi * d * d)
        let gl = nl + sqrt(a2 + (1 - a2) * nl * nl)
        let fresnel = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - vh, 5)
        return (fresnel * (distribution * nl / (gl * gv)), distribution * nh / (4 * vh))
    }
}

private func radicalInverse(_ index: Int, base: Int) -> Double {
    var digits = index
    var fraction = 1.0 / Double(base)
    var result = 0.0
    while digits > 0 {
        result += Double(digits % base) * fraction
        digits /= base
        fraction /= Double(base)
    }
    return result
}

private func integrateImageProbe(_ probe: ImageProbeProposal, view: ImageSpecularView,
                                 samples: Int, mixed: Bool) -> SIMD3<Double> {
    func weighted(_ light: SIMD3<Double>) -> SIMD3<Double> {
        let response = view.evaluate(light)
        guard response.ggxPDF > 0 else { return .zero }
        let index = probe.texel(light)
        let denominator = response.ggxPDF + (mixed ? probe.pdf(index) : 0)
        return ImageProbeProposal.doubleColor(probe.rgb[index]) * response.integrand / denominator
    }
    let count = mixed ? samples / 2 : samples
    var sum = SIMD3<Double>.zero
    for i in 1...count {
        let half = view.halfVector((Double(i) - 0.5) / Double(count), 2 * .pi * radicalInverse(i, base: 2))
        sum += weighted(2 * simd_dot(view.view, half) * half - view.view)
        if mixed {
            sum += weighted(probe.sample((Double(i) - 0.5) / Double(count),
                                         radicalInverse(i, base: 3), radicalInverse(i, base: 5)))
        }
    }
    return sum / Double(count)
}

// Integrate disjoint texels directly; the proposal and its PDF are never
// consulted by this reference. Equal increments in longitude and cos(theta)
// have equal solid angle within a texel.
private func imageProbeOracle(_ probe: ImageProbeProposal, view: ImageSpecularView,
                              subdivisions: Int) -> SIMD3<Double> {
    let step = 2 * Double.pi / Double(probe.width * subdivisions)
    let longitude = (0..<(probe.width * subdivisions)).map { (Double($0) + 0.5) * step - .pi }
    let planar = longitude.map { SIMD2(cos($0), sin($0)) }
    var sum = SIMD3<Double>.zero
    for row in 0..<probe.height {
        let top = cos(.pi * Double(row) / Double(probe.height))
        let bottom = cos(.pi * Double(row + 1) / Double(probe.height))
        let rowStep = (top - bottom) / Double(subdivisions)
        for v in 0..<subdivisions {
            let y = top - (Double(v) + 0.5) * rowStep
            let radius = sqrt(max(0, 1 - y * y))
            for column in 0..<probe.width {
                let color = ImageProbeProposal.doubleColor(probe.rgb[row * probe.width + column])
                if color == .zero { continue }
                for u in 0..<subdivisions {
                    let direction = planar[column * subdivisions + u]
                    let response = view.evaluate(SIMD3(radius * direction.x, y, radius * direction.y))
                    sum += color * response.integrand * (step * rowStep)
                }
            }
        }
    }
    return sum
}

private struct ImageProbeMeasurement: Encodable {
    struct Outcome: Encodable {
        let radiance: SIMD3<Double>
        let maximumAbsoluteError: Double
        let maximumRelativeError: Double
        let passed: Bool

        init(_ radiance: SIMD3<Double>, reference: SIMD3<Double>) {
            self.radiance = radiance
            maximumAbsoluteError = probeDistance(radiance, reference)
            maximumRelativeError = (0..<3).reduce(0) { maximum, channel in
                max(maximum, abs(radiance[channel] - reference[channel]) / max(1e-6, abs(reference[channel])))
            }
            passed = within(radiance, reference, absolute: 0.02, relative: 0.05)
        }
    }

    let fixture: String
    let view: String
    let samples: Int
    let referenceRGB: SIMD3<Double>
    let referenceDelta: Double
    let ggx: Outcome
    let mixed: Outcome
}

private struct ImageProbeSamplingReport: Encodable {
    let schemaVersion = 1
    let width: Int
    let height: Int
    let proposalBytes: Int
    let measurements: [ImageProbeMeasurement]
}

func runImageProbeSamplingReport() throws {
    let width = 48, height = 24
    let constant = [SIMD3<Float>](repeating: [0.2, 0.2, 0.2], count: width * height)
    var patches = constant.map { $0 * 0.03 }
    for y in 1...3 {
        for x in 38...41 { patches[y * width + x] = [1, 8, 32] }
    }
    for y in 8...11 {
        for x in [0, 1, 46, 47] { patches[y * width + x] = [25, 6, 1] }
    }
    for y in 13...15 {
        for x in 20...23 { patches[y * width + x] = [3, 10, 6] }
    }
    var invalid = constant
    invalid[0].x = .infinity
    guard ImageProbeProposal(width: width, height: height, rgb: invalid) == nil,
          ImageProbeProposal(width: .max, height: height, rgb: constant) == nil,
          ImageProbeProposal(width: width, height: height, rgb: []) == nil,
          let black = ImageProbeProposal(width: width, height: height, rgb: constant.map { _ in .zero }),
          let uniform = ImageProbeProposal(width: width, height: height, rgb: constant),
          let patterned = ImageProbeProposal(width: width, height: height, rgb: patches)
    else { throw PrefilterError.failed("image proposal validation") }
    let uniformPDF = 1 / (4 * Double.pi)
    guard black.rgb.indices.allSatisfy({ abs(black.pdf($0) - uniformPDF) < 1e-10 }),
          uniform.rgb.indices.allSatisfy({ abs(uniform.pdf($0) - uniformPDF) < 1e-10 })
    else { throw PrefilterError.failed("constant image did not produce a uniform solid-angle proposal") }
    for i in patterned.rgb.indices {
        let lower = i == 0 ? 0 : patterned.cdf[i - 1]
        let middle = (lower + patterned.cdf[i]) * 0.5
        guard patterned.pdf(i) > 0, patterned.texel(patterned.sample(middle, 0.5, 0.5)) == i else {
            throw PrefilterError.failed("image proposal PDF or sampled texel did not match")
        }
    }

    let views = [
        ImageSpecularView("front dielectric", normal: [0, 1, 0], nv: 1, roughness: 0.32, metallic: false),
        ImageSpecularView("rotated smooth metal", normal: [-0.8, 0.5, 0.15], nv: 0.7, roughness: 0.24, metallic: true),
        ImageSpecularView("seam grazing metal", normal: [-0.4, 0.85, -0.13], nv: 0.15, roughness: 0.27, metallic: true),
        ImageSpecularView("off-axis rough metal", normal: [0.65, 0.58, 0.25], nv: 0.38, roughness: 0.68, metallic: true),
    ]
    let budgets = [64, 96, 192, 384]
    var rows = [ImageProbeMeasurement]()
    for (name, probe) in [("constant", uniform), ("multiple HDR patches", patterned)] {
        for view in views {
            let fine = imageProbeOracle(probe, view: view, subdivisions: 32)
            let coarse = imageProbeOracle(probe, view: view, subdivisions: 16)
            guard within(coarse, fine, absolute: 0.003, relative: 0.01) else {
                throw PrefilterError.failed("image integral did not converge for \(name)/\(view.name)")
            }
            for budget in budgets {
                let ggx = integrateImageProbe(probe, view: view, samples: budget, mixed: false)
                let mixed = integrateImageProbe(probe, view: view, samples: budget, mixed: true)
                guard (0..<3).allSatisfy({ fine[$0].isFinite && ggx[$0].isFinite && mixed[$0].isFinite }) else {
                    throw PrefilterError.failed("nonfinite image proposal integral")
                }
                rows.append(.init(fixture: name, view: view.name, samples: budget,
                                  referenceRGB: fine, referenceDelta: probeDistance(coarse, fine),
                                  ggx: .init(ggx, reference: fine), mixed: .init(mixed, reference: fine)))
            }
        }
    }
    let report = ImageProbeSamplingReport(width: width, height: height, proposalBytes: patterned.proposalBytes,
                                          measurements: rows)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(report), as: UTF8.self))
}
