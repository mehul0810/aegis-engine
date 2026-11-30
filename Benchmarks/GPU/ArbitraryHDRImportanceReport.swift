import Foundation
import simd

private enum HDRImportanceError: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message): "HDR importance report: \(message)"
        }
    }
}

private struct SyntheticHDRProbe {
    let name: String
    let width: Int
    let height: Int
    let pixels: [SIMD3<Double>]

    init(name: String, width: Int, height: Int, pixels: [SIMD3<Double>]) throws {
        guard (8...128).contains(width), (4...64).contains(height),
              pixels.count == width * height,
              pixels.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite
                  && (0...32).contains($0.x) && (0...32).contains($0.y) && (0...32).contains($0.z) })
        else { throw HDRImportanceError.failed("invalid bounded fixture \(name)") }
        self.name = name
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    var rgba16FloatBytes: Int { width * height * 8 }
    var texelCount: Int { width * height }

    func sample(_ direction: SIMD3<Double>) -> SIMD3<Double> {
        let normalized = simd_normalize(direction)
        var u = atan2(normalized.z, normalized.x) / (2 * Double.pi) + 0.5
        u -= floor(u)
        let v = acos(min(1, max(-1, normalized.y))) / Double.pi
        let fx = u * Double(width) - 0.5
        let fy = v * Double(height) - 0.5
        let x0 = Int(floor(fx))
        let y0 = Int(floor(fy))
        let tx = fx - Double(x0)
        let ty = fy - Double(y0)

        func pixel(_ x: Int, _ y: Int) -> SIMD3<Double> {
            let wrappedX = (x % width + width) % width
            let clampedY = min(height - 1, max(0, y))
            return pixels[clampedY * width + wrappedX]
        }

        let top = pixel(x0, y0) * (1 - tx) + pixel(x0 + 1, y0) * tx
        let bottom = pixel(x0, y0 + 1) * (1 - tx) + pixel(x0 + 1, y0 + 1) * tx
        return top * (1 - ty) + bottom * ty
    }

    func texelIndex(for direction: SIMD3<Double>) -> Int {
        let normalized = simd_normalize(direction)
        var u = atan2(normalized.z, normalized.x) / (2 * Double.pi) + 0.5
        u -= floor(u)
        let v = acos(min(1, max(-1, normalized.y))) / Double.pi
        let x = min(width - 1, max(0, Int(floor(u * Double(width)))))
        let y = min(height - 1, max(0, Int(floor(v * Double(height)))))
        return y * width + x
    }

    func texelSolidAngle(at index: Int) -> Double {
        let row = index / width
        let theta0 = Double.pi * Double(row) / Double(height)
        let theta1 = Double.pi * Double(row + 1) / Double(height)
        return (2 * Double.pi / Double(width)) * (cos(theta0) - cos(theta1))
    }
}

private struct HDRAliasEntry {
    let threshold: Float
    let alias: UInt32
    let directProbability: Float
    let aliasProbability: Float
}

/// Walker alias table for texel selection. Each 16-byte entry contains the
/// threshold, alternate texel, and both resulting PMFs, allowing one table
/// read to return an exact piecewise-constant solid-angle PDF.
private struct HDRImportanceSampler {
    let probe: SyntheticHDRProbe
    let entries: [HDRAliasEntry]
    let probabilitySum: Double
    let reconstructionError: Double

    var logicalTableBytes: Int { entries.count * MemoryLayout<HDRAliasEntry>.stride }

    init(probe: SyntheticHDRProbe) throws {
        guard MemoryLayout<HDRAliasEntry>.stride == 16 else {
            throw HDRImportanceError.failed("alias entry layout is not 16 bytes")
        }
        self.probe = probe

        let luminances = probe.pixels.map { color in
            max(0, 0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z)
        }
        let average = luminances.reduce(0, +) / Double(luminances.count)
        let luminanceFloor = max(1e-6, average * 0.01)
        let masses = luminances.enumerated().map { index, value in
            max(value, luminanceFloor) * probe.texelSolidAngle(at: index)
        }
        let total = masses.reduce(0, +)
        guard total.isFinite, total > 0 else { throw HDRImportanceError.failed("empty importance distribution") }
        let probabilities = masses.map { $0 / total }
        let sum = probabilities.reduce(0, +)
        guard abs(sum - 1) <= 1e-12 else { throw HDRImportanceError.failed("PMF normalization") }

        let count = probabilities.count
        var scaled = probabilities.map { $0 * Double(count) }
        var small = [Int]()
        var large = [Int]()
        small.reserveCapacity(count)
        large.reserveCapacity(count)
        for index in scaled.indices {
            if scaled[index] < 1 { small.append(index) } else { large.append(index) }
        }
        var thresholds = [Double](repeating: 1, count: count)
        var aliases = Array(0..<count)
        while let smallIndex = small.popLast(), let largeIndex = large.popLast() {
            thresholds[smallIndex] = min(1, max(0, scaled[smallIndex]))
            aliases[smallIndex] = largeIndex
            scaled[largeIndex] = scaled[largeIndex] + scaled[smallIndex] - 1
            if scaled[largeIndex] < 1 {
                small.append(largeIndex)
            } else {
                large.append(largeIndex)
            }
        }
        for index in small + large {
            thresholds[index] = 1
            aliases[index] = index
        }

        entries = probabilities.indices.map { index in
            let aliasIndex = aliases[index]
            return HDRAliasEntry(
                threshold: Float(thresholds[index]),
                alias: UInt32(aliasIndex),
                directProbability: Float(probabilities[index]),
                aliasProbability: Float(probabilities[aliasIndex])
            )
        }

        var reconstructed = [Double](repeating: 0, count: count)
        for index in entries.indices {
            let entry = entries[index]
            let directMass = Double(entry.threshold) / Double(count)
            let aliasMass = (1 - Double(entry.threshold)) / Double(count)
            reconstructed[index] += directMass
            reconstructed[Int(entry.alias)] += aliasMass
        }
        reconstructionError = zip(reconstructed, probabilities).map { abs($0 - $1) }.max() ?? 0
        probabilitySum = sum
        guard reconstructionError <= 1e-6 else {
            throw HDRImportanceError.failed("alias table reconstruction error \(reconstructionError)")
        }
    }

    func sample(column: Double, longitude: Double, cosine: Double) -> (direction: SIMD3<Double>, pdf: Double) {
        let count = entries.count
        let scaledColumn = min(Double(count) - Double.ulpOfOne, max(0, column)) * Double(count)
        let baseIndex = min(count - 1, Int(scaledColumn))
        let fraction = scaledColumn - Double(baseIndex)
        let base = entries[baseIndex]
        let selectedIndex = fraction < Double(base.threshold) ? baseIndex : Int(base.alias)
        let row = selectedIndex / probe.width
        let x = selectedIndex % probe.width
        let theta0 = Double.pi * Double(row) / Double(probe.height)
        let theta1 = Double.pi * Double(row + 1) / Double(probe.height)
        let cosTheta = cos(theta0) * (1 - cosine) + cos(theta1) * cosine
        let sinTheta = sqrt(max(0, 1 - cosTheta * cosTheta))
        let phi = 2 * Double.pi * ((Double(x) + longitude) / Double(probe.width) - 0.5)
        let direction = SIMD3<Double>(sinTheta * cos(phi), cosTheta, sinTheta * sin(phi))
        let probability = fraction < Double(base.threshold)
            ? Double(base.directProbability)
            : Double(base.aliasProbability)
        let solidAngle = probe.texelSolidAngle(at: selectedIndex)
        return (direction, probability / solidAngle)
    }

    func pdf(_ direction: SIMD3<Double>) -> Double {
        let index = probe.texelIndex(for: direction)
        return Double(entries[index].directProbability) / probe.texelSolidAngle(at: index)
    }
}

private struct HDRCandidateOutcome: Encodable {
    let radiance: SIMD3<Double>
    let maximumAbsoluteError: Double
    let maximumRelativeError: Double
    let passed: Bool

    init(value: SIMD3<Double>, reference: SIMD3<Double>) {
        radiance = value
        maximumAbsoluteError = (0..<3).map { abs(value[$0] - reference[$0]) }.max() ?? 0
        maximumRelativeError = (0..<3).map {
            abs(value[$0] - reference[$0]) / max(1e-5, abs(reference[$0]))
        }.max() ?? 0
        passed = (0..<3).allSatisfy {
            abs(value[$0] - reference[$0]) <= max(0.02, 0.05 * abs(reference[$0]))
        }
    }
}

private struct HDRCaseMeasurement: Encodable {
    let fixture: String
    let view: String
    let normal: SIMD3<Double>
    let viewDirection: SIMD3<Double>
    let material: String
    let roughness: Double
    let metallic: Double
    let coarseOracle: SIMD3<Double>
    let reference: SIMD3<Double>
    let referenceSamples: Int
    let referenceConverged: Bool
    let outcomes: [String: HDRCandidateOutcome]
    let sequenceVariantPasses: [String: Int]
}

private struct HDRCountSummary: Encodable {
    let samplesPerProposal: Int
    let misses: Int
    let cases: Int
    let meanMaximumAbsoluteError: Double
    let maximumAbsoluteError: Double
    let maximumRelativeError: Double
    let sequenceVariantsPerCase: Int
    let sequenceVariantMisses: Int
    let minimumPassingVariantsPerCase: Int
}

private struct HDRImportanceManifest: Encodable {
    let schemaVersion: Int
    let scope: String
    let fixtures: [String]
    let fixtureDimensions: [Int]
    let fixtureCount: Int
    let caseCount: Int
    let samplingMethod: String
    let samplesPerProposal: [Int]
    let qualityTolerance: String
    let sourceMapBytesRGBA16F: Int
    let aliasTableBytes: Int
    let aliasPMFSum: Double
    let aliasReconstructionError: Double
    let aliasPDFConsistencyError: Double
    let preparationMilliseconds: Double
    let oracleMilliseconds: Double
    let candidateMilliseconds: [Int: Double]
    let summaries: [HDRCountSummary]
    let measurements: [HDRCaseMeasurement]
}

private let hdrSamplesPerProposal = [64, 256, 512, 1_024, 16_384, 65_536]
private let hdrMaterials = [
    ProbeMaterial(label: "matte dielectric", metallic: 0, roughness: 0.72),
    ProbeMaterial(label: "painted dielectric", metallic: 0, roughness: 0.30),
    ProbeMaterial(label: "metallic paint", metallic: 0.7, roughness: 0.28),
    ProbeMaterial(label: "brushed metal", metallic: 1, roughness: 0.55),
]

private func makeCityDuskProbe() throws -> SyntheticHDRProbe {
    let width = 64
    let height = 32
    var pixels = [SIMD3<Double>]()
    pixels.reserveCapacity(width * height)
    for y in 0..<height {
        for x in 0..<width {
            var color: SIMD3<Double>
            if y < 16 {
                let t = Double(y) / 16
                color = SIMD3<Double>(0.025, 0.055, 0.17) * (1 - t)
                    + SIMD3<Double>(0.55, 0.19, 0.075) * t
                let cloud = Double((x * 37 + y * 19) % 23) / 23
                color += SIMD3<Double>(0.035, 0.026, 0.018) * cloud
            } else {
                let t = Double(y - 16) / 16
                color = SIMD3<Double>(0.11, 0.075, 0.055) * (1 - t)
                    + SIMD3<Double>(0.025, 0.022, 0.019) * t
            }

            let roof = 12 + (x * 11 + x / 3) % 7
            let inBuilding = (x % 19 < 12 || x % 19 > 16) && y >= roof && y < 20
            if inBuilding {
                color = SIMD3<Double>(0.035, 0.032, 0.045)
                let window = (x % 6 == 2 || x % 8 == 5) && y % 3 == 0
                if window { color += SIMD3<Double>(1.1, 0.52, 0.16) }
            }

            let dx = Double(x) - 23.5
            let dy = Double(y) - 7.5
            let sun = max(0, 1 - (dx * dx + dy * dy) / 6.25)
            color += SIMD3<Double>(25, 17, 8) * (sun * sun)
            pixels.append(color)
        }
    }
    return try SyntheticHDRProbe(name: "city-dusk", width: width, height: height, pixels: pixels)
}

private func makeGalleryProbe() throws -> SyntheticHDRProbe {
    let width = 64
    let height = 32
    var pixels = [SIMD3<Double>]()
    pixels.reserveCapacity(width * height)
    for y in 0..<height {
        for x in 0..<width {
            let upper = y < 16
            var color = upper ? SIMD3<Double>(0.025, 0.035, 0.065)
                : SIMD3<Double>(0.042, 0.032, 0.027)
            let grain = Double((x * 13 + y * 29) % 17) / 17 * 0.009
            color += SIMD3<Double>(repeating: grain)

            if (10...25).contains(x) && (7...11).contains(y) {
                color += SIMD3<Double>(8, 11, 16)
            }
            if (43...56).contains(x) && (14...20).contains(y) {
                color += SIMD3<Double>(15, 5, 1.8)
            }
            if (28...41).contains(x) && y == 4 {
                color += SIMD3<Double>(2.5, 7, 10)
            }
            pixels.append(color)
        }
    }
    return try SyntheticHDRProbe(name: "gallery-panels", width: width, height: height, pixels: pixels)
}

private func makeUniformControlProbe() throws -> SyntheticHDRProbe {
    let width = 64
    let height = 32
    return try SyntheticHDRProbe(
        name: "uniform-control",
        width: width,
        height: height,
        pixels: Array(repeating: SIMD3<Double>(0.65, 0.4, 0.22), count: width * height)
    )
}

private func hdrMovingViews() -> [HeldView] {
    let azimuths = [-0.95, -0.57, -0.19, 0.19, 0.57, 0.95]
    let normals: [SIMD3<Double>] = [
        [0, 0, 1], [0, 0, 1], [0, 0, 1],
        [0, 0, 1], [0, 0, 1], [0, 0, 1],
        simd_normalize(SIMD3<Double>(0.31, 0.22, 0.925)),
        simd_normalize(SIMD3<Double>(-0.24, 0.43, 0.87)),
    ]
    return (0..<8).map { index in
        let nv = index < 6 ? [0.46, 0.58, 0.72, 0.84, 0.67, 0.51][index] : 0.34 + Double(index - 6) * 0.18
        let azimuth = index < 6 ? azimuths[index] : 1.1 * Double(index - 6)
        return HeldView(
            name: index < 6 ? "camera-arc-\(index)" : "rotated-normal-\(index - 6)",
            nv: nv,
            sign: index.isMultiple(of: 2) ? -1 : 1,
            azimuth: azimuth,
            normal: normals[index]
        )
    }
}

private func radicalBase(_ index: Int, base: Int) -> Double {
    var value = index
    var factor = 1 / Double(base)
    var result = 0.0
    while value > 0 {
        result += Double(value % base) * factor
        value /= base
        factor /= Double(base)
    }
    return result
}

private func splitMixUnit(_ index: Int, stream: UInt64) -> Double {
    var value = UInt64(index + 1) &* 0x9E37_79B9_7F4A_7C15
    value &+= stream &* 0xD1B5_4A32_D192_ED03
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    value ^= value >> 31
    return Double(value >> 11) * (1.0 / 9_007_199_254_740_992.0)
}

private func shiftedRadicalUnit(_ index: Int, base: Int, sequenceSeed: UInt64, stream: UInt64) -> Double {
    let rotation = splitMixUnit(Int(sequenceSeed), stream: stream)
    let value = radicalBase(index + 1, base: base) + rotation
    return value - floor(value)
}

private func sampleGGXHalfVector(roughness: Double, index: Int, count: Int) -> SIMD3<Double> {
    let alpha = roughness * roughness
    let alphaSquared = alpha * alpha
    let u = (Double(index) + 0.5) / Double(count)
    let phi = 2 * Double.pi * radicalBase(index + 1, base: 3)
    let nh = sqrt((1 - u) / (1 + (alphaSquared - 1) * u))
    let radius = sqrt(max(0, 1 - nh * nh))
    return [radius * cos(phi), radius * sin(phi), nh]
}

private func ggxDistribution(nh: Double, alphaSquared: Double) -> Double {
    let base = nh * nh * (alphaSquared - 1) + 1
    return alphaSquared / (Double.pi * base * base)
}

private func arbitraryHDRSpecularOracle(
    probe: SyntheticHDRProbe,
    material: ProbeMaterial,
    view: HeldView,
    polarCount: Int,
    azimuthCount: Int
) -> SIMD3<Double> {
    let alpha = material.roughness * material.roughness
    let alphaSquared = alpha * alpha
    let nv = view.nv
    let v = view.vector
    let f0 = SIMD3<Double>(repeating: 0.04) * (1 - material.metallic) + probeBase * material.metallic
    let polarStep = Double.pi / (2 * Double(polarCount))
    let azimuthStep = 2 * Double.pi / Double(azimuthCount)
    let azimuthDirections = (0..<azimuthCount).map { index in
        let phi = 2 * Double.pi * (Double(index) + 0.5) / Double(azimuthCount)
        return SIMD2<Double>(cos(phi), sin(phi))
    }
    var result = SIMD3<Double>.zero

    for polarIndex in 0..<polarCount {
        let theta = (Double(polarIndex) + 0.5) * polarStep
        let nl = cos(theta)
        let tangent = sin(theta)
        let solidAngle = tangent * polarStep * azimuthStep
        let gl = nl + sqrt(alphaSquared + (1 - alphaSquared) * nl * nl)
        for azimuth in azimuthDirections {
            let light = SIMD3<Double>(tangent * azimuth.x, tangent * azimuth.y, nl)
            let halfSum = v + light
            let h = halfSum / simd_length(halfSum)
            let nh = max(0, h.z)
            let vh = max(0, simd_dot(v, h))
            guard nh > 0, vh > 0 else { continue }
            let gv = nv + sqrt(alphaSquared + (1 - alphaSquared) * nv * nv)
            let geometry = 4 * nl * nv / (gl * gv)
            let fresnel = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - vh, 5)
            let distribution = ggxDistribution(nh: nh, alphaSquared: alphaSquared)
            let radiance = probe.sample(view.basis.worldDirection(light))
            result += radiance * fresnel * (distribution * geometry / (4 * nv) * solidAngle)
        }
    }
    return result
}

private func arbitraryHDRMISContribution(
    probe: SyntheticHDRProbe,
    sampler: HDRImportanceSampler,
    material: ProbeMaterial,
    view: HeldView,
    localLight: SIMD3<Double>,
    environmentPDF: Double? = nil
) -> SIMD3<Double> {
    guard localLight.z > 0 else { return .zero }
    let v = view.vector
    let nv = view.nv
    let halfSum = v + localLight
    let length = simd_length(halfSum)
    guard length > 1e-12 else { return .zero }
    let h = halfSum / length
    let nh = max(0, h.z)
    let vh = max(0, simd_dot(v, h))
    guard nh > 0, vh > 0 else { return .zero }

    let alpha = material.roughness * material.roughness
    let alphaSquared = alpha * alpha
    let distribution = ggxDistribution(nh: nh, alphaSquared: alphaSquared)
    let pdfGGX = distribution * nh / (4 * vh)
    let worldLight = view.basis.worldDirection(localLight)
    let pdfEnvironment = environmentPDF ?? sampler.pdf(worldLight)
    let denominator = pdfGGX + pdfEnvironment
    guard denominator.isFinite, denominator > 0 else { return .zero }

    let nl = localLight.z
    let gl = nl + sqrt(alphaSquared + (1 - alphaSquared) * nl * nl)
    let gv = nv + sqrt(alphaSquared + (1 - alphaSquared) * nv * nv)
    let geometry = 4 * nl * nv / (gl * gv)
    let f0 = SIMD3<Double>(repeating: 0.04) * (1 - material.metallic) + probeBase * material.metallic
    let fresnel = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - vh, 5)
    let integrand = probe.sample(worldLight) * fresnel * (distribution * geometry / (4 * nv))
    return integrand / denominator
}

private func arbitraryHDRMIS(
    probe: SyntheticHDRProbe,
    sampler: HDRImportanceSampler,
    material: ProbeMaterial,
    view: HeldView,
    count: Int,
    sequenceSeed: UInt64
) -> SIMD3<Double> {
    var result = SIMD3<Double>.zero
    for index in 0..<count {
        let halfVector = sampleGGXHalfVector(roughness: material.roughness, index: index, count: count)
        let reflected = 2 * simd_dot(view.vector, halfVector) * halfVector - view.vector
        result += arbitraryHDRMISContribution(
            probe: probe, sampler: sampler, material: material, view: view, localLight: reflected
        )

        let environmentSample = sampler.sample(
            column: shiftedRadicalUnit(index, base: 5, sequenceSeed: sequenceSeed, stream: 13),
            longitude: shiftedRadicalUnit(index, base: 7, sequenceSeed: sequenceSeed, stream: 17),
            cosine: shiftedRadicalUnit(index, base: 11, sequenceSeed: sequenceSeed, stream: 23)
        )
        let localLight = view.basis.localDirection(environmentSample.direction)
        result += arbitraryHDRMISContribution(
            probe: probe, sampler: sampler, material: material, view: view, localLight: localLight,
            environmentPDF: environmentSample.pdf
        )
    }
    return result / Double(count)
}

private func withinHDRTolerance(_ lhs: SIMD3<Double>, _ rhs: SIMD3<Double>) -> Bool {
    (0..<3).allSatisfy { abs(lhs[$0] - rhs[$0]) <= max(0.01, 0.02 * abs(rhs[$0])) }
}

private func aliasPDFConsistencyError(_ sampler: HDRImportanceSampler) -> Double {
    (0..<2_048).map { index in
        let sample = sampler.sample(
            column: splitMixUnit(index, stream: 3),
            longitude: splitMixUnit(index, stream: 4),
            cosine: splitMixUnit(index, stream: 5)
        )
        let reloadedPDF = sampler.pdf(sample.direction)
        return abs(sample.pdf - reloadedPDF) / max(1e-12, abs(sample.pdf))
    }.max() ?? 0
}

func runArbitraryHDRImportanceReport() throws {
    let probes = try [makeCityDuskProbe(), makeGalleryProbe(), makeUniformControlProbe()]
    let views = hdrMovingViews()
    let preparationStart = ProcessInfo.processInfo.systemUptime
    let samplers = try probes.map { try HDRImportanceSampler(probe: $0) }
    let preparationMilliseconds = (ProcessInfo.processInfo.systemUptime - preparationStart) * 1_000
    let pdfConsistencyError = samplers.map(aliasPDFConsistencyError).max() ?? 0
    guard pdfConsistencyError <= 1e-5 else {
        throw HDRImportanceError.failed("alias sample/PDF mismatch \(pdfConsistencyError)")
    }
    let oracleStart = ProcessInfo.processInfo.systemUptime
    var oracleResults = [String: (coarse: SIMD3<Double>, fine: SIMD3<Double>, refined: SIMD3<Double>?, samples: Int)]()

    for (probe, view, material) in probes.flatMap({ probe in
        views.flatMap { view in hdrMaterials.map { (probe, view, $0) } }
    }) {
        let key = "\(probe.name)/\(view.name)/\(material.label)"
        let coarse = arbitraryHDRSpecularOracle(
            probe: probe, material: material, view: view, polarCount: 64, azimuthCount: 128
        )
        let fine = arbitraryHDRSpecularOracle(
            probe: probe, material: material, view: view, polarCount: 128, azimuthCount: 256
        )
        let needsRefinement = !withinHDRTolerance(coarse, fine)
        let refined = needsRefinement
            ? arbitraryHDRSpecularOracle(
                probe: probe, material: material, view: view, polarCount: 256, azimuthCount: 512
            )
            : nil
        let converged = refined.map { withinHDRTolerance(fine, $0) } ?? !needsRefinement
        guard converged else { throw HDRImportanceError.failed("independent oracle did not converge at \(key)") }
        oracleResults[key] = (coarse, fine, refined, refined == nil ? 32_768 : 131_072)
    }
    let oracleMilliseconds = (ProcessInfo.processInfo.systemUptime - oracleStart) * 1_000

    var measurements = [HDRCaseMeasurement]()
    var candidateMilliseconds = [Int: Double]()
    for (probeIndex, probe) in probes.enumerated() {
        let sampler = samplers[probeIndex]
        for (viewIndex, view) in views.enumerated() {
            for (materialIndex, material) in hdrMaterials.enumerated() {
                let key = "\(probe.name)/\(view.name)/\(material.label)"
                guard let oracle = oracleResults[key] else { throw HDRImportanceError.failed("oracle result missing") }
                let reference = oracle.refined ?? oracle.fine
                let sequenceSeed = UInt64(probeIndex * 1_000 + viewIndex * 10 + materialIndex)
                var outcomes = [String: HDRCandidateOutcome]()
                var sequenceVariantPasses = [String: Int]()
                for count in hdrSamplesPerProposal {
                    let variantCount = count <= 1_024 ? 8 : 1
                    var passingVariants = 0
                    for variant in 0..<variantCount {
                        let start = ProcessInfo.processInfo.systemUptime
                        let variantSeed = sequenceSeed &+ UInt64(variant) &* 100_003
                        let result = arbitraryHDRMIS(
                            probe: probe, sampler: sampler, material: material, view: view, count: count,
                            sequenceSeed: variantSeed
                        )
                        candidateMilliseconds[count, default: 0] +=
                            (ProcessInfo.processInfo.systemUptime - start) * 1_000
                        let outcome = HDRCandidateOutcome(value: result, reference: reference)
                        if outcome.passed { passingVariants += 1 }
                        if variant == 0 { outcomes[String(count)] = outcome }
                    }
                    sequenceVariantPasses[String(count)] = passingVariants
                }
                measurements.append(HDRCaseMeasurement(
                    fixture: probe.name,
                    view: view.name,
                    normal: view.normal,
                    viewDirection: view.worldVector,
                    material: material.label,
                    roughness: material.roughness,
                    metallic: material.metallic,
                    coarseOracle: oracle.coarse,
                    reference: reference,
                    referenceSamples: oracle.samples,
                    referenceConverged: true,
                    outcomes: outcomes,
                    sequenceVariantPasses: sequenceVariantPasses
                ))
            }
        }
    }
    let totalCases = measurements.count
    let summaries = hdrSamplesPerProposal.map { count in
        let outcomes = measurements.compactMap { $0.outcomes[String(count)] }
        let variantCount = count <= 1_024 ? 8 : 1
        let passingVariants = measurements.compactMap { $0.sequenceVariantPasses[String(count)] }
        return HDRCountSummary(
            samplesPerProposal: count,
            misses: outcomes.filter { !$0.passed }.count,
            cases: outcomes.count,
            meanMaximumAbsoluteError: outcomes.map(\.maximumAbsoluteError).reduce(0, +) / Double(max(1, outcomes.count)),
            maximumAbsoluteError: outcomes.map(\.maximumAbsoluteError).max() ?? 0,
            maximumRelativeError: outcomes.map(\.maximumRelativeError).max() ?? 0,
            sequenceVariantsPerCase: variantCount,
            sequenceVariantMisses: passingVariants.reduce(0) { $0 + variantCount - $1 },
            minimumPassingVariantsPerCase: passingVariants.min() ?? 0
        )
    }

    guard totalCases == probes.count * views.count * hdrMaterials.count,
          summaries.allSatisfy({ $0.cases == totalCases }),
          measurements.allSatisfy({ $0.referenceConverged }) else {
        throw HDRImportanceError.failed("case coverage or reference validation")
    }

    let manifest = HDRImportanceManifest(
        schemaVersion: 1,
        scope: "synthetic benchmark only; CPU quality reference, not a runtime or GPU performance result",
        fixtures: probes.map(\.name),
        fixtureDimensions: [probes[0].width, probes[0].height],
        fixtureCount: probes.count,
        caseCount: totalCases,
        samplingMethod: "balanced MIS between GGX half-vector directions and Walker alias importance samples over texel luminance times exact texel solid angle, using per-case Cranley-Patterson shifted Halton samples for the environment proposal",
        samplesPerProposal: hdrSamplesPerProposal,
        qualityTolerance: "per channel max(0.02 linear radiance, 5% of reference)",
        sourceMapBytesRGBA16F: probes.reduce(0) { $0 + $1.rgba16FloatBytes },
        aliasTableBytes: samplers.reduce(0) { $0 + $1.logicalTableBytes },
        aliasPMFSum: samplers.map(\.probabilitySum).max() ?? 0,
        aliasReconstructionError: samplers.map(\.reconstructionError).max() ?? 0,
        aliasPDFConsistencyError: pdfConsistencyError,
        preparationMilliseconds: preparationMilliseconds,
        oracleMilliseconds: oracleMilliseconds,
        candidateMilliseconds: candidateMilliseconds,
        summaries: summaries,
        measurements: measurements
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(manifest)
    guard let output = String(data: data, encoding: .utf8) else {
        throw HDRImportanceError.failed("manifest encoding")
    }
    print(output)
}
