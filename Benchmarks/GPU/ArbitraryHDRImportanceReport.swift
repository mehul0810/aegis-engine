import AegisMetal
import Foundation
import CryptoKit
import Darwin
import Metal
import simd

private enum HDRImportanceError: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message): "HDR importance report: \(message)"
        }
    }
}

struct SyntheticHDRProbe {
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

private enum HDRImportanceDistribution: Equatable {
    case luminanceWithFloor
    case misCompensatedLuminance
}

/// Walker alias table for texel selection. Each 16-byte entry contains the
/// threshold, alternate texel, and both resulting PMFs, allowing one table
/// read to return the piecewise-constant solid-angle PDF. The tent
/// experiment uses a single cumulative table instead of the alias table.
private struct HDRImportanceSampler {
    let probe: SyntheticHDRProbe
    let entries: [HDRAliasEntry]
    let probabilitySum: Double
    let reconstructionError: Double
    let usedBaselineFallback: Bool

    let tent: SpecularTentDistribution?

    var logicalTableBytes: Int {
        entries.count * MemoryLayout<HDRAliasEntry>.stride + (tent?.logicalBytes ?? 0)
    }

    init(probe: SyntheticHDRProbe,
         distribution: HDRImportanceDistribution = .luminanceWithFloor) throws {
        let luminances = probe.pixels.map { color in
            max(0, 0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z)
        }
        let average: Double
        if distribution == .misCompensatedLuminance {
            let solidAngles = luminances.indices.map { probe.texelSolidAngle(at: $0) }
            let solidAngleSum = solidAngles.reduce(0, +)
            average = zip(luminances, solidAngles).reduce(0) { $0 + $1.0 * $1.1 } / solidAngleSum
        } else {
            average = luminances.reduce(0, +) / Double(luminances.count)
        }
        let luminanceFloor = max(1e-6, average * 0.01)
        let solidAngles = luminances.indices.map { probe.texelSolidAngle(at: $0) }
        let baselineMasses = luminances.indices.map { index in
            max(luminances[index], luminanceFloor) * solidAngles[index]
        }
        let compensatedMasses = luminances.indices.map { index in
            max(0, luminances[index] - average) * solidAngles[index]
        }
        let compensatedMass = compensatedMasses.reduce(0, +)
        let baselineMass = baselineMasses.reduce(0, +)
        let hasCompensatedMass = compensatedMass > max(1e-12, baselineMass * 1e-12)
        let usedBaselineFallback = distribution == .misCompensatedLuminance && !hasCompensatedMass
        let masses = distribution == .misCompensatedLuminance && hasCompensatedMass
            ? compensatedMasses : baselineMasses
        try self.init(probe: probe, importanceMasses: masses,
                      usedBaselineFallback: usedBaselineFallback)
    }

    init(probe: SyntheticHDRProbe, productFor material: ProbeMaterial, view: HeldView, tent: Bool = false) throws {
        let productMasses = heldOutProductImportanceMasses(probe: probe, material: material, view: view)
        let baselineMasses = Self.baselineImportanceMasses(probe: probe)
        let productMass = productMasses.reduce(0, +)
        let baselineMass = baselineMasses.reduce(0, +)
        let usedBaselineFallback = productMass <= max(1e-12, baselineMass * 1e-12)
        try self.init(probe: probe,
                      importanceMasses: usedBaselineFallback ? baselineMasses : productMasses,
                      usedBaselineFallback: usedBaselineFallback, tent: tent)
    }

    private init(probe: SyntheticHDRProbe, importanceMasses masses: [Double],
                 usedBaselineFallback: Bool, tent: Bool = false) throws {
        guard MemoryLayout<HDRAliasEntry>.stride == 16 else {
            throw HDRImportanceError.failed("alias entry layout is not 16 bytes")
        }
        guard masses.count == probe.texelCount,
              masses.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw HDRImportanceError.failed("invalid importance distribution weights")
        }
        self.probe = probe
        self.usedBaselineFallback = usedBaselineFallback
        let total = masses.reduce(0, +)
        guard total.isFinite, total > 0 else { throw HDRImportanceError.failed("empty importance distribution") }
        let probabilities = masses.map { $0 / total }
        let sum = probabilities.reduce(0, +)
        guard abs(sum - 1) <= 1e-12 else { throw HDRImportanceError.failed("PMF normalization") }

        if tent {
            guard let density = SpecularTentDistribution(width: probe.width, height: probe.height,
                                                          probabilities: probabilities) else {
                throw HDRImportanceError.failed("tent distribution")
            }
            self.tent = density
            entries = []
            probabilitySum = density.probabilitySum
            reconstructionError = density.reconstructionError
            return
        }
        self.tent = nil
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

    private static func baselineImportanceMasses(probe: SyntheticHDRProbe) -> [Double] {
        let luminances = probe.pixels.map { color in
            max(0, 0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z)
        }
        let average = luminances.reduce(0, +) / Double(luminances.count)
        let floor = max(1e-6, average * 0.01)
        return luminances.indices.map { index in
            max(luminances[index], floor) * probe.texelSolidAngle(at: index)
        }
    }

    func sample(column: Double, longitude: Double, cosine: Double) -> (direction: SIMD3<Double>, pdf: Double) {
        if let tent { return tent.sample(column: column, u: longitude, v: cosine) }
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
        if let tent { return tent.pdf(direction) }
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

private enum HDRGGXProposal: String {
    case ndfMIS = "ndf-mis"
    case visibleNormalMIS = "visible-normal-mis"
}

enum HDRHeldOutProposalMode: Equatable {
    case baseline
    case misCompensated
    case product
    case productPower
    case owenScrambled
    case tent, movingTent, seamTent

    var usesTent: Bool { self == .tent || self == .movingTent || self == .seamTent }
}

private let heldOutHDRSampleCounts = [32, 64, 128, 256, 512, 1_024]
private let heldOutHDRRoughnesses: [Double] = [0.08, 0.12, 0.20, 0.35]

private func makeHeldOutHDRProbes() throws -> [SyntheticHDRProbe] {
    let width = 64
    let height = 32
    var sunSlit = [SIMD3<Double>]()
    var gallery = [SIMD3<Double>]()
    sunSlit.reserveCapacity(width * height)
    gallery.reserveCapacity(width * height)
    for y in 0..<height {
        let t = Double(y) / Double(height - 1)
        for x in 0..<width {
            var city = SIMD3<Double>(0.018, 0.024, 0.055) * (1 - t)
                + SIMD3<Double>(0.065, 0.048, 0.032) * t
            if (12...16).contains(x) && (13...19).contains(y) { city = [1.5, 0.55, 0.18] }
            if (45...46).contains(x) && (5...6).contains(y) { city = [32, 24, 12] }
            if x == 7 && (4...5).contains(y) { city = [8, 20, 32] }
            sunSlit.append(city)

            var indoor = y < 16 ? SIMD3<Double>(0.025, 0.03, 0.05) : [0.04, 0.03, 0.025]
            if (8...11).contains(x) && (7...14).contains(y) { indoor = [24, 14, 8] }
            if (42...44).contains(x) && (18...23).contains(y) { indoor = [3, 16, 28] }
            if (54...57).contains(x) && (5...8).contains(y) { indoor = [30, 4, 1] }
            gallery.append(indoor)
        }
    }
    return try [
        SyntheticHDRProbe(name: "heldout-sun-slit", width: width, height: height, pixels: sunSlit),
        SyntheticHDRProbe(name: "heldout-gallery-panels", width: width, height: height, pixels: gallery),
    ]
}

private func heldOutHDRViews() -> [HeldView] {
    let nv = [0.22, 0.38, 0.58, 0.78, 0.94, 0.47]
    let azimuth = [-1.15, -0.55, 0.05, 0.55, 1.15, 2.10]
    return nv.indices.map { index in
        HeldView(
            name: "heldout-view-\(index)", nv: nv[index], sign: -1, azimuth: azimuth[index],
            normal: index == nv.count - 1 ? SIMD3<Double>(0.31, 0.22, 0.925) : [0, 0, 1]
        )
    }
}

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

private func splitMixBits(_ input: UInt64) -> UInt64 {
    var value = input &+ 0x9E37_79B9_7F4A_7C15
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
}

private func owenScrambledRadicalUnit(
    _ index: Int, base: Int, sequenceSeed: UInt64, stream: UInt64
) -> Double {
    var value = index + 1
    var prefix: UInt64 = 0
    var factor = 1 / Double(base)
    var result = 0.0
    var position: UInt64 = 0
    while value > 0 {
        let originalDigit = UInt64(value % base)
        let baseValue = UInt64(base)
        let node = sequenceSeed ^ (stream &* 0xD1B5_4A32_D192_ED03)
            ^ (prefix &* 0x9E37_79B9_7F4A_7C15) ^ position
        let hash = splitMixBits(node)
        let offset = hash % baseValue
        let multiplier = base == 2 ? 1 : Int((hash / baseValue) % (baseValue - 1)) + 1
        let scrambledDigit = (UInt64(multiplier) * originalDigit + offset) % baseValue
        result += Double(scrambledDigit) * factor
        prefix = prefix * baseValue + scrambledDigit
        value /= base
        factor /= Double(base)
        position += 1
    }
    return result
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

private func sampleShiftedGGXHalfVector(
    roughness: Double, index: Int, sequenceSeed: UInt64
) -> SIMD3<Double> {
    let alpha = roughness * roughness
    let alphaSquared = alpha * alpha
    let u = shiftedRadicalUnit(index, base: 2, sequenceSeed: sequenceSeed, stream: 31)
    let phi = 2 * Double.pi * shiftedRadicalUnit(index, base: 3, sequenceSeed: sequenceSeed, stream: 37)
    let nh = sqrt((1 - u) / (1 + (alphaSquared - 1) * u))
    let radius = sqrt(max(0, 1 - nh * nh))
    return [radius * cos(phi), radius * sin(phi), nh]
}

/// Heitz isotropic GGX visible-normal sampling in the local surface frame.
private func sampleVisibleGGXHalfVector(
    roughness: Double, index: Int, count: Int, view: SIMD3<Double>, sequenceSeed: UInt64,
    owenScramble: Bool = false
) -> SIMD3<Double> {
    let alpha = roughness * roughness
    let stretchedView = simd_normalize(SIMD3<Double>(alpha * view.x, alpha * view.y, view.z))
    let tangentCross = simd_cross(SIMD3<Double>(0, 0, 1), stretchedView)
    let tangent = simd_length_squared(tangentCross) > 1e-24
        ? simd_normalize(tangentCross)
        : SIMD3<Double>(1, 0, 0)
    let bitangent = simd_cross(stretchedView, tangent)
    let sequence = owenScramble ? owenScrambledRadicalUnit : shiftedRadicalUnit
    let u = sequence(index, 2, sequenceSeed, 31)
    let v = sequence(index, 3, sequenceSeed, 37)
    let radius = sqrt(u)
    let phi = 2 * Double.pi * v
    let diskX = radius * cos(phi)
    var diskY = radius * sin(phi)
    let blend = 0.5 * (1 + stretchedView.z)
    diskY = (1 - blend) * sqrt(max(0, 1 - diskX * diskX)) + blend * diskY
    let normalZ = sqrt(max(0, 1 - diskX * diskX - diskY * diskY))
    let visibleNormal = tangent * diskX + bitangent * diskY + stretchedView * normalZ
    return simd_normalize(SIMD3<Double>(alpha * visibleNormal.x,
                                        alpha * visibleNormal.y,
                                        max(0, visibleNormal.z)))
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
    environmentPDF: Double? = nil,
    proposal: HDRGGXProposal = .ndfMIS,
    sampleSourceIsEnvironment: Bool = false,
    misExponent: Double = 1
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
    let gv = nv + sqrt(alphaSquared + (1 - alphaSquared) * nv * nv)
    let pdfGGX = proposal == .ndfMIS ? distribution * nh / (4 * vh) : distribution / (2 * gv)
    let worldLight = view.basis.worldDirection(localLight)
    let pdfEnvironment = environmentPDF ?? sampler.pdf(worldLight)
    let denominator = pdfGGX + pdfEnvironment
    guard denominator.isFinite, denominator > 0 else { return .zero }

    let nl = localLight.z
    let gl = nl + sqrt(alphaSquared + (1 - alphaSquared) * nl * nl)
    let geometry = 4 * nl * nv / (gl * gv)
    let f0 = SIMD3<Double>(repeating: 0.04) * (1 - material.metallic) + probeBase * material.metallic
    let fresnel = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - vh, 5)
    let integrand = probe.sample(worldLight) * fresnel * (distribution * geometry / (4 * nv))
    if misExponent != 1 {
        let samplePDF = sampleSourceIsEnvironment ? pdfEnvironment : pdfGGX
        let ggxWeight = pow(pdfGGX, misExponent)
        let environmentWeight = pow(pdfEnvironment, misExponent)
        let sourceWeight = pow(samplePDF, misExponent - 1)
        let weightSum = ggxWeight + environmentWeight
        guard misExponent.isFinite, misExponent > 0, samplePDF.isFinite, samplePDF > 0,
              sourceWeight.isFinite, weightSum.isFinite, weightSum > 0 else { return .zero }
        return integrand * (sourceWeight / weightSum)
    }
    return integrand / denominator
}

private func heldOutProductImportanceMasses(
    probe: SyntheticHDRProbe, material: ProbeMaterial, view: HeldView
) -> [Double] {
    probe.pixels.indices.map { index in
        let row = index / probe.width
        let column = index % probe.width
        let theta0 = Double.pi * Double(row) / Double(probe.height)
        let theta1 = Double.pi * Double(row + 1) / Double(probe.height)
        let cosTheta = 0.5 * (cos(theta0) + cos(theta1))
        let sinTheta = sqrt(max(0, 1 - cosTheta * cosTheta))
        let phi = 2 * Double.pi * (Double(column) + 0.5) / Double(probe.width) - Double.pi
        let worldLight = SIMD3<Double>(sinTheta * cos(phi), cosTheta, sinTheta * sin(phi))
        let localLight = view.basis.localDirection(worldLight)
        guard localLight.z > 0 else { return 0 }

        let v = view.vector
        let nv = view.nv
        let halfSum = v + localLight
        let halfLength = simd_length(halfSum)
        guard halfLength > 1e-12 else { return 0 }
        let h = halfSum / halfLength
        let nh = max(0, h.z)
        let vh = max(0, simd_dot(v, h))
        guard nh > 0, vh > 0 else { return 0 }

        let alpha = material.roughness * material.roughness
        let alphaSquared = alpha * alpha
        let distribution = ggxDistribution(nh: nh, alphaSquared: alphaSquared)
        let gl = localLight.z + sqrt(alphaSquared + (1 - alphaSquared) * localLight.z * localLight.z)
        let gv = nv + sqrt(alphaSquared + (1 - alphaSquared) * nv * nv)
        let geometry = 4 * localLight.z * nv / (gl * gv)
        let f0 = SIMD3<Double>(repeating: 0.04) * (1 - material.metallic) + probeBase * material.metallic
        let fresnel = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - vh, 5)
        let radiance = probe.sample(worldLight)
        let contribution = radiance * fresnel * (distribution * geometry / (4 * nv))
        let luminance = max(0, 0.2126 * contribution.x + 0.7152 * contribution.y + 0.0722 * contribution.z)
        return luminance * probe.texelSolidAngle(at: index)
    }
}

private func arbitraryHDRMIS(
    probe: SyntheticHDRProbe,
    sampler: HDRImportanceSampler,
    material: ProbeMaterial,
    view: HeldView,
    count: Int,
    sequenceSeed: UInt64,
    proposal: HDRGGXProposal = .ndfMIS,
    shiftGGXSamples: Bool = false,
    misExponent: Double = 1,
    owenScramble: Bool = false
) -> SIMD3<Double> {
    var result = SIMD3<Double>.zero
    for index in 0..<count {
        let halfVector: SIMD3<Double>
        if proposal == .ndfMIS && shiftGGXSamples {
            halfVector = sampleShiftedGGXHalfVector(
                roughness: material.roughness, index: index, sequenceSeed: sequenceSeed
            )
        } else if proposal == .ndfMIS {
            halfVector = sampleGGXHalfVector(roughness: material.roughness, index: index, count: count)
        } else {
            halfVector = sampleVisibleGGXHalfVector(
                roughness: material.roughness, index: index, count: count,
                view: view.vector, sequenceSeed: sequenceSeed, owenScramble: owenScramble
            )
        }
        let reflected = 2 * simd_dot(view.vector, halfVector) * halfVector - view.vector
        result += arbitraryHDRMISContribution(
            probe: probe, sampler: sampler, material: material, view: view, localLight: reflected,
            proposal: proposal, sampleSourceIsEnvironment: false,
            misExponent: misExponent
        )

        let sequence = owenScramble ? owenScrambledRadicalUnit : shiftedRadicalUnit
        let environmentSample = sampler.sample(
            column: sequence(index, 5, sequenceSeed, 13),
            longitude: sequence(index, 7, sequenceSeed, 17),
            cosine: sequence(index, 11, sequenceSeed, 23)
        )
        let localLight = view.basis.localDirection(environmentSample.direction)
        result += arbitraryHDRMISContribution(
            probe: probe, sampler: sampler, material: material, view: view, localLight: localLight,
            environmentPDF: environmentSample.pdf, proposal: proposal,
            sampleSourceIsEnvironment: true, misExponent: misExponent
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
        guard sample.pdf.isFinite, reloadedPDF.isFinite, sample.pdf >= 0, reloadedPDF >= 0 else {
            return Double.infinity
        }
        return abs(sample.pdf - reloadedPDF) / max(1e-12, abs(sample.pdf))
    }.max() ?? 0
}

private func heldOutOracleConverged(_ coarse: SIMD3<Double>, _ fine: SIMD3<Double>) -> Bool {
    (0..<3).allSatisfy { abs(coarse[$0] - fine[$0]) <= max(0.005, 0.01 * abs(fine[$0])) }
}

private struct HDRHeldOutFixtureDigest: Encodable {
    let name: String
    let width: Int
    let height: Int
    let sha256LittleEndianFloat64RGB: String
}

private func heldOutFixtureDigest(_ probe: SyntheticHDRProbe) -> HDRHeldOutFixtureDigest {
    var bytes = Data()
    func append(_ value: UInt64) {
        var encoded = value.littleEndian
        withUnsafeBytes(of: &encoded) { bytes.append(contentsOf: $0) }
    }
    append(UInt64(probe.width))
    append(UInt64(probe.height))
    for pixel in probe.pixels {
        append(pixel.x.bitPattern)
        append(pixel.y.bitPattern)
        append(pixel.z.bitPattern)
    }
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return HDRHeldOutFixtureDigest(name: probe.name, width: probe.width, height: probe.height,
                                   sha256LittleEndianFloat64RGB: digest)
}

private struct HDRHeldOutCandidateOutcome: Encodable {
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
            abs(value[$0] - reference[$0]) <= max(0.01, 0.03 * abs(reference[$0]))
        }
    }
}

private struct HDRHeldOutSequenceMeasurement: Encodable {
    let samplesPerProposal: Int
    let firstSequence: HDRHeldOutCandidateOutcome
    let passingSequences: Int
    let sequenceCount: Int
    let sequenceOutcomes: [HDRHeldOutCandidateOutcome]
}

private struct HDRHeldOutCaseMeasurement: Encodable {
    let fixture: String
    let view: String
    let nDotV: Double
    let normal: SIMD3<Double>
    let viewDirection: SIMD3<Double>
    let roughness: Double
    let metallic: Double
    let coarseOracle: SIMD3<Double>
    let fineOracle: SIMD3<Double>
    let reference: SIMD3<Double>
    let coarseFineAgreement: Bool
    let fineReferenceAgreement: Bool
    let referenceConverged: Bool
    let referenceSamples: Int
    let candidates: [String: [HDRHeldOutSequenceMeasurement]]
}

private struct HDRHeldOutCountSummary: Encodable {
    let proposal: String
    let samplesPerProposal: Int
    let cases: Int
    let firstSequenceMisses: Int
    let sequenceVariantsPerCase: Int
    let sequenceVariantMisses: Int
    let firstSequenceMeanMaximumAbsoluteError: Double
    let firstSequenceMaximumAbsoluteError: Double
    let firstSequenceMaximumRelativeError: Double
}

private struct HDRHeldOutManifest: Encodable {
    let schemaVersion: Int
    let scope: String
    let oracle: String
    let samplingMethod: String
    let environmentProposalMode: String
    let proposalTablePreparationMilliseconds: Double
    let uniformControlFallbackStatus: String
    let tolerance: String
    let metalProfileMethod: String
    let sampleCountsPerProposal: [Int]
    let sequenceShiftsPerCase: Int
    let fixtureDigests: [HDRHeldOutFixtureDigest]
    let fixtures: [String]
    let fixtureDimensions: [Int]
    let caseCount: Int
    let aliasTableBytes: Int
    let aliasPDFConsistencyError: Double
    let oracleMilliseconds: Double
    let candidateMilliseconds: [String: [String: Double]]
    let metalProfile: HDRMetalProfileReport
    let summaries: [HDRHeldOutCountSummary]
    let measurements: [HDRHeldOutCaseMeasurement]
    var tentTableBytes: Int?
    var tentIntegralError: Double?
    var tentControlMilliseconds: Double?
    var fixtureGenerationMilliseconds: Double?
    var peakRSSBeforeEncodingBytes: Int64?
    var interleaved: [StorefrontSpecularCheckPoint]?
    var diffuseCoefficients: [SIMD4<Float>]?
}

private struct HDRGPUCase {
    let view: SIMD4<Float>
    let tangent: SIMD4<Float>
    let bitangent: SIMD4<Float>
    let normal: SIMD4<Float>
    let material: SIMD4<Float>
}

private struct HDRMetalProfile: Encodable {
    let fixture: String
    let proposal: String
    let samplesPerProposal: Int
    let outputWidth: Int
    let outputHeight: Int
    let timingSamples: Int
    let medianGPUTimeMilliseconds: Double
    let minimumGPUTimeMilliseconds: Double
    let maximumGPUTimeMilliseconds: Double
    let maximumAbsoluteOutputError: Double
    let maximumRelativeOutputError: Double
    var tent: SpecularTentProfile?
}

private struct HDRMetalProfileReport: Encodable {
    let status: String
    let deviceName: String?
    let unavailableReason: String?
    let profiles: [HDRMetalProfile]
}

private let heldOutHDRMetalKernel = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct HDRGPUCase {
        float4 view;
        float4 tangent;
        float4 bitangent;
        float4 normal;
        float4 material;
    };
    struct HDRGPUParams { uint width; uint height; uint caseCount; uint sampleCount; uint visibleNormal; };

    static float3 environmentLookup(texture2d<half, access::read> environment, float3 direction) {
        float3 d = normalize(direction);
        float u = atan2(d.z, d.x) / (2.0f * M_PI_F) + 0.5f;
        u -= floor(u);
        float v = acos(clamp(d.y, -1.0f, 1.0f)) / M_PI_F;
        float2 position = float2(u * float(environment.get_width()) - 0.5f,
                                 v * float(environment.get_height()) - 0.5f);
        int2 origin = int2(floor(position));
        float2 fraction = position - floor(position);
        uint width = environment.get_width();
        uint height = environment.get_height();
        int x0 = ((origin.x % int(width)) + int(width)) % int(width);
        int x1 = (x0 + 1) % int(width);
        int y0 = clamp(origin.y, 0, int(height) - 1);
        int y1 = clamp(origin.y + 1, 0, int(height) - 1);
        float3 c00 = float3(environment.read(uint2(x0, y0)).rgb);
        float3 c10 = float3(environment.read(uint2(x1, y0)).rgb);
        float3 c01 = float3(environment.read(uint2(x0, y1)).rgb);
        float3 c11 = float3(environment.read(uint2(x1, y1)).rgb);
        return mix(mix(c00, c10, fraction.x), mix(c01, c11, fraction.x), fraction.y);
    }

    static float3 evaluateSample(float4 sample, HDRGPUCase query,
                                 texture2d<half, access::read> environment,
                                 constant HDRGPUParams &params) {
        float3 light = sample.xyz;
        float nl = light.z;
        if (nl <= 0.0f) return float3(0.0f);
        float3 view = query.view.xyz;
        float3 halfSum = view + light;
        float halfLength = length(halfSum);
        if (halfLength <= 1e-12f) return float3(0.0f);
        float3 h = halfSum / halfLength;
        float nh = max(0.0f, h.z);
        float vh = max(0.0f, dot(view, h));
        if (nh <= 0.0f || vh <= 0.0f) return float3(0.0f);

        float roughness = query.material.x;
        float alpha = roughness * roughness;
        float alphaSquared = alpha * alpha;
        float dBase = nh * nh * (alphaSquared - 1.0f) + 1.0f;
        float distribution = alphaSquared / (M_PI_F * dBase * dBase);
        float nv = query.view.z;
        float gv = nv + sqrt(alphaSquared + (1.0f - alphaSquared) * nv * nv);
        float pdfGGX = params.visibleNormal != 0 ? distribution / (2.0f * gv)
                                                   : distribution * nh / (4.0f * vh);
        float pdfEnvironment = sample.w;
        float denominator = pdfGGX + pdfEnvironment;
        if (!isfinite(denominator) || denominator <= 0.0f) return float3(0.0f);

        float gl = nl + sqrt(alphaSquared + (1.0f - alphaSquared) * nl * nl);
        float geometry = 4.0f * nl * nv / (gl * gv);
        float3 f0 = query.material.yzw;
        float3 fresnel = f0 + (1.0f - f0) * pow(1.0f - vh, 5.0f);
        float3 worldLight = query.tangent.xyz * light.x + query.bitangent.xyz * light.y
                          + query.normal.xyz * light.z;
        float3 radiance = environmentLookup(environment, worldLight);
        float3 integrand = radiance * fresnel * (distribution * geometry / (4.0f * nv));
        return integrand / denominator;
    }

    kernel void evaluateHeldOutHDR(texture2d<half, access::read> environment [[texture(0)]],
                                   device const float4 *samples [[buffer(0)]],
                                   device const HDRGPUCase *queries [[buffer(1)]],
                                   device float4 *output [[buffer(2)]],
                                   constant HDRGPUParams &params [[buffer(3)]],
                                   uint2 id [[thread_position_in_grid]]) {
        if (id.x >= params.width || id.y >= params.height) return;
        uint caseIndex = id.x % params.caseCount;
        HDRGPUCase query = queries[caseIndex];
        uint sampleBase = caseIndex * params.sampleCount * 2;
        float3 sum = float3(0.0f);
        for (uint index = 0; index < params.sampleCount; ++index) {
            sum += evaluateSample(samples[sampleBase + index], query, environment, params);
            sum += evaluateSample(samples[sampleBase + params.sampleCount + index], query, environment, params);
        }
        output[id.y * params.width + id.x] = float4(sum / float(params.sampleCount), 1.0f);
    }
    """#

private func metalFloat4(_ value: SIMD3<Double>) -> SIMD4<Float> {
    [Float(value.x), Float(value.y), Float(value.z), 0]
}

private func heldOutMetalSamples(
    probe: SyntheticHDRProbe, sampler: HDRImportanceSampler, material: ProbeMaterial,
    view: HeldView, count: Int, sequenceSeed: UInt64, proposal: HDRGGXProposal, owenScramble: Bool
) -> [SIMD4<Float>] {
    var records = [SIMD4<Float>]()
    records.reserveCapacity(count * 2)
    for index in 0..<count {
        let halfVector = proposal == .ndfMIS
            ? sampleShiftedGGXHalfVector(roughness: material.roughness, index: index,
                                         sequenceSeed: sequenceSeed)
            : sampleVisibleGGXHalfVector(roughness: material.roughness, index: index, count: count,
                                         view: view.vector, sequenceSeed: sequenceSeed, owenScramble: owenScramble)
        let localLight = 2 * simd_dot(view.vector, halfVector) * halfVector - view.vector
        let worldLight = view.basis.worldDirection(localLight)
        let pdfEnvironment = sampler.pdf(worldLight)
        records.append(SIMD4<Float>(Float(localLight.x), Float(localLight.y), Float(localLight.z),
                                    Float(pdfEnvironment)))
    }
    let sequence = owenScramble ? owenScrambledRadicalUnit : shiftedRadicalUnit
    for index in 0..<count {
        let sample = sampler.sample(
            column: sequence(index, 5, sequenceSeed, 13),
            longitude: sequence(index, 7, sequenceSeed, 17),
            cosine: sequence(index, 11, sequenceSeed, 23)
        )
        let localLight = view.basis.localDirection(sample.direction)
        records.append(SIMD4<Float>(Float(localLight.x), Float(localLight.y), Float(localLight.z), Float(sample.pdf)))
    }
    return records
}

private func profileHeldOutCandidateOnMetal(
    probes: [SyntheticHDRProbe], samplers: [HDRImportanceSampler], views: [HeldView],
    caseSamplers: [String: HDRImportanceSampler], materials: [ProbeMaterial],
    proposals: [HDRGGXProposal], owenScramble: Bool, guided: Bool
) throws -> HDRMetalProfileReport {
    let setupStart = ProcessInfo.processInfo.systemUptime
    guard let device = MTLCreateSystemDefaultDevice() else {
        return HDRMetalProfileReport(status: "unavailable", deviceName: nil,
                                     unavailableReason: "MTLCreateSystemDefaultDevice returned nil in this execution context",
                                     profiles: [])
    }
    guard let queue = device.makeCommandQueue() else {
        throw HDRImportanceError.failed("Metal command queue unavailable")
    }
    let library: any MTLLibrary
    do {
        library = try device.makeLibrary(source: heldOutHDRMetalKernel, options: nil)
    } catch {
        throw HDRImportanceError.failed("Metal held-out shader compilation failed: \(error)")
    }
    guard let function = library.makeFunction(name: "evaluateHeldOutHDR") else {
        throw HDRImportanceError.failed("Metal held-out function unavailable")
    }
    let pipeline: any MTLComputePipelineState
    do {
        pipeline = try device.makeComputePipelineState(function: function)
    } catch {
        throw HDRImportanceError.failed("Metal held-out pipeline creation failed: \(error)")
    }

    let outputWidth = 320
    let outputHeight = 180
    let outputCount = outputWidth * outputHeight
    let queryCount = views.count * materials.count
    let outputBytes = outputCount * MemoryLayout<SIMD4<Float>>.stride
    let queryBytes = queryCount * MemoryLayout<HDRGPUCase>.stride
    let profileCounts = guided ? [64, 512, 1_024] : [64, 512]
    let maximumSampleBytes = queryCount * (guided ? 1_024 : 512) * 2 * MemoryLayout<SIMD4<Float>>.stride
    let maximumBufferBytes = max(outputBytes, queryBytes, maximumSampleBytes)
    let metalByteBudget = outputBytes + queryBytes + maximumSampleBytes
        + probes.reduce(0) { $0 + $1.rgba16FloatBytes }
    guard (1...32).contains(queryCount), metalByteBudget <= 32 * 1_024 * 1_024,
          device.recommendedMaxWorkingSetSize == 0
            || UInt64(metalByteBudget) <= device.recommendedMaxWorkingSetSize / 8,
          UInt64(maximumBufferBytes) <= device.maxBufferLength else {
        throw HDRImportanceError.failed("held-out Metal profile allocation budget")
    }
    guard let output = device.makeBuffer(length: outputBytes,
                                         options: .storageModeShared) else {
        throw HDRImportanceError.failed("held-out Metal output allocation")
    }

    let setupMS = (ProcessInfo.processInfo.systemUptime - setupStart) * 1_000

    func makeEnvironmentTexture(_ probe: SyntheticHDRProbe) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: probe.width, height: probe.height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw HDRImportanceError.failed("held-out environment texture allocation")
        }
        var pixels = [UInt16]()
        pixels.reserveCapacity(probe.texelCount * 4)
        for color in probe.pixels {
            pixels.append(Float16(color.x).bitPattern)
            pixels.append(Float16(color.y).bitPattern)
            pixels.append(Float16(color.z).bitPattern)
            pixels.append(Float16(1).bitPattern)
        }
        pixels.withUnsafeBytes { raw in
            if let baseAddress = raw.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, probe.width, probe.height), mipmapLevel: 0,
                                withBytes: baseAddress, bytesPerRow: probe.width * 8)
            }
        }
        return texture
    }

    func execute(texture: any MTLTexture, records: any MTLBuffer, queries: any MTLBuffer,
                 count: Int, proposal: HDRGGXProposal, sparse: Bool = false) throws -> SpecularMetalDispatch {
        let width = sparse ? queryCount : outputWidth
        let height = sparse ? 1 : outputHeight
        let params = [UInt32(width), UInt32(height), UInt32(queryCount),
                      UInt32(count), proposal == .visibleNormalMIS ? UInt32(1) : UInt32(0)]
        let bytes = output.allocatedSize + queries.allocatedSize + records.allocatedSize + texture.allocatedSize
        guard (1...32).contains(queryCount), records.length == queryCount * count * 32,
              queries.length == queryBytes, output.length >= width * height * 16,
              bytes <= 32 * 1_024 * 1_024 else {
            throw HDRImportanceError.failed("Metal input layout or working set")
        }
        if guided { memset(output.contents(), 0xff, width * height * 16) }
        let start = ProcessInfo.processInfo.systemUptime
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else {
            throw HDRImportanceError.failed("held-out Metal command creation")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(records, offset: 0, index: 0)
        encoder.setBuffer(queries, offset: 0, index: 1)
        encoder.setBuffer(output, offset: 0, index: 2)
        encoder.setBytes(params, length: MemoryLayout<UInt32>.stride * params.count, index: 3)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        command.commit()
        let submitMS = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        command.waitUntilCompleted()
        let gpuMS = (command.gpuEndTime - command.gpuStartTime) * 1_000
        guard command.status == .completed, submitMS > 0, submitMS.isFinite,
              command.gpuStartTime.isFinite, command.gpuStartTime > 0, gpuMS > 0, gpuMS.isFinite else { throw HDRImportanceError.failed("held-out Metal command failed") }
        let values = output.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        if guided {
            for index in 0..<(width * height) {
                let value = values[index]
                guard value.w == 1, value.x.isFinite, value.y.isFinite, value.z.isFinite,
                      value == values[(index % width) % queryCount] else {
                    throw HDRImportanceError.failed("missing, nonfinite or inconsistent IBL pixel")
                }
            }
        }
        return SpecularMetalDispatch(gpuMS: gpuMS, submitMS: submitMS, allocationBytes: bytes,
                                   values: Array(UnsafeBufferPointer(start: values, count: queryCount)))
    }

    var profiles = [HDRMetalProfile]()
    for (probeIndex, probe) in probes.enumerated() {
        let uploadStart = ProcessInfo.processInfo.systemUptime
        let texture = try makeEnvironmentTexture(probe)
        let commonSampler = probeIndex < samplers.count ? samplers[probeIndex] : nil
        var queries = [HDRGPUCase]()
        queries.reserveCapacity(queryCount)
        var seeds = [UInt64]()
        for (viewIndex, view) in views.enumerated() {
            for (materialIndex, material) in materials.enumerated() {
                queries.append(HDRGPUCase(
                    view: metalFloat4(view.vector), tangent: metalFloat4(view.basis.tangent),
                    bitangent: metalFloat4(view.basis.bitangent), normal: metalFloat4(view.normal),
                    material: [Float(material.roughness), Float(probeBase.x), Float(probeBase.y), Float(probeBase.z)]
                ))
                seeds.append(UInt64(probeIndex * 10_000 + viewIndex * 100 + materialIndex * 10))
            }
        }
        guard let queryBuffer = queries.withUnsafeBytes({ raw in
            raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
        }) else { throw HDRImportanceError.failed("held-out Metal query buffer") }

        let uploadMS = (ProcessInfo.processInfo.systemUptime - uploadStart) * 1_000
        for proposal in proposals {
            for count in profileCounts {
                let profile: HDRMetalProfile = try autoreleasepool {
                    var timing = SpecularTentProfile(pipelineSetupMS: setupMS, fixtureUploadMS: uploadMS)

                    func prepare(shift: Int) throws -> any MTLBuffer {
                        let start = ProcessInfo.processInfo.systemUptime
                        var allRecords = [SIMD4<Float>]()
                        allRecords.reserveCapacity(queries.count * count * 2)
                        for (viewIndex, view) in views.enumerated() {
                            for (materialIndex, material) in materials.enumerated() {
                                let key = "\(probe.name)/\(view.name)/\(material.label)"
                                guard let sampler = caseSamplers[key] ?? commonSampler else {
                                    throw HDRImportanceError.failed("held-out Metal environment proposal missing")
                                }
                                let seed = seeds[viewIndex * materials.count + materialIndex] + UInt64(shift) * 100_003
                                allRecords += heldOutMetalSamples(
                                    probe: probe, sampler: sampler, material: material, view: view, count: count,
                                    sequenceSeed: seed, proposal: proposal, owenScramble: owenScramble
                                )
                            }
                        }
                        guard allRecords.count == queryCount * count * 2,
                              allRecords.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite
                                  && $0.w.isFinite && $0.w >= 0 }) else {
                            throw HDRImportanceError.failed("invalid direction or density")
                        }
                        let copy = ProcessInfo.processInfo.systemUptime
                        guard let records = allRecords.withUnsafeBytes({ raw in
                            raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
                        }) else { throw HDRImportanceError.failed("held-out Metal proposal buffer") }
                        timing.proposalMS.append((copy - start) * 1_000)
                        timing.inputUploadMS.append((ProcessInfo.processInfo.systemUptime - copy) * 1_000)
                        return records
                    }

                    let records = try prepare(shift: 0)
                    let warm = try execute(texture: texture, records: records, queries: queryBuffer,
                                           count: count, proposal: proposal)
                    var gpuValues = warm.values
                    for _ in 0..<7 {
                        let result = try execute(texture: texture, records: records, queries: queryBuffer,
                                                 count: count, proposal: proposal)
                        guard !guided || result.values == warm.values else {
                            throw HDRImportanceError.failed("inconsistent repeated IBL draw")
                        }
                        gpuValues = result.values
                        timing.record(result, sparse: false)
                    }
                    if guided && count == 1_024 {
                        for shift in 0..<8 {
                            try autoreleasepool {
                                let inputs = shift == 0 ? records : try prepare(shift: shift)
                                let sparse = try execute(texture: texture, records: inputs, queries: queryBuffer,
                                                         count: count, proposal: proposal, sparse: true)
                                guard shift != 0 || sparse.values == warm.values else {
                                    throw HDRImportanceError.failed("sparse and repeated IBL diverged")
                                }
                                timing.record(sparse, sparse: true)
                            }
                        }
                    }
                    let elapsed = timing.gpuMS
                    let ordered = elapsed.sorted()
                    var maxAbsolute = 0.0
                    var maxRelative = 0.0
                    for caseIndex in 0..<queries.count {
                        let viewIndex = caseIndex / materials.count
                        let materialIndex = caseIndex % materials.count
                        let view = views[viewIndex]
                        let material = materials[materialIndex]
                        let key = "\(probe.name)/\(view.name)/heldout-smooth-metal-\(materialIndex)"
                        guard let sampler = caseSamplers[key] ?? commonSampler else {
                            throw HDRImportanceError.failed("held-out Metal CPU comparison proposal missing")
                        }
                        let cpu = arbitraryHDRMIS(
                            probe: probe, sampler: sampler, material: material, view: view, count: count,
                            sequenceSeed: seeds[caseIndex], proposal: proposal, shiftGGXSamples: true,
                            owenScramble: owenScramble
                        )
                        let gpu = gpuValues[caseIndex]
                        guard gpu.w == 1, gpu.x.isFinite, gpu.y.isFinite, gpu.z.isFinite,
                              cpu.x.isFinite, cpu.y.isFinite, cpu.z.isFinite else {
                            throw HDRImportanceError.failed("nonfinite IBL comparison")
                        }
                        for channel in 0..<3 {
                            let error = abs(Double(gpu[channel]) - cpu[channel])
                            maxAbsolute = max(maxAbsolute, error)
                            maxRelative = max(maxRelative, error / max(1e-5, abs(cpu[channel])))
                        }
                    }
                    return HDRMetalProfile(
                        fixture: probe.name, proposal: proposal.rawValue, samplesPerProposal: count,
                        outputWidth: outputWidth, outputHeight: outputHeight,
                        timingSamples: elapsed.count,
                        medianGPUTimeMilliseconds: ordered[ordered.count / 2],
                        minimumGPUTimeMilliseconds: ordered.first ?? 0,
                        maximumGPUTimeMilliseconds: ordered.last ?? 0,
                        maximumAbsoluteOutputError: maxAbsolute, maximumRelativeOutputError: maxRelative,
                        tent: guided ? timing : nil
                    )
                }
                profiles.append(profile)
            }
        }
    }
    return HDRMetalProfileReport(status: "completed", deviceName: device.name,
                                 unavailableReason: nil, profiles: profiles)
}

func runHeldOutHDRSpecularReport(mode: HDRHeldOutProposalMode = .baseline) throws {
    try printSpecularReport(heldOutReport(mode: mode))
}

func runStorefrontSpecularReport() throws {
    var results = [String: HDRHeldOutManifest]()
    for camera in StorefrontSpecularView.allCases {
        results[camera.rawValue] = try autoreleasepool {
            try heldOutReport(mode: .tent, storefront: camera)
        }
    }
    try printSpecularReport(results)
}

private func heldOutReport(mode: HDRHeldOutProposalMode,
                           storefront: StorefrontSpecularView? = nil) throws -> HDRHeldOutManifest {
    let fixtureStart = ProcessInfo.processInfo.systemUptime
    let probes: [SyntheticHDRProbe]
    let views: [HeldView]
    if let storefront {
        switch storefront {
        case .street: probes = try [makeCityDuskProbe()]
        case .inside: probes = try [makeGalleryProbe()]
        case .threshold:
            let city = try makeCityDuskProbe(), gallery = try makeGalleryProbe()
            let pixels = zip(city.pixels, gallery.pixels).map { ($0 + $1) * 0.5 }
            probes = try [SyntheticHDRProbe(name: "threshold", width: 64, height: 32, pixels: pixels)]
        }
        views = storefront.views(interleaved: false)
    } else {
        switch mode {
        case .movingTent: probes = try [makeCityDuskProbe(), makeGalleryProbe()]; views = hdrMovingViews()
        case .seamTent: probes = try makeSeamHDRProbes(); views = seamHDRViews()
        default: probes = try makeHeldOutHDRProbes(); views = heldOutHDRViews()
        }
    }
    var diffuse: [SIMD4<Float>]?
    if storefront != nil {
        let source = probes[0]
        guard let sh = StreetDiffuseEnvironmentProbe(width: source.width, height: source.height,
            linearRGB: source.pixels.map({ SIMD3<Float>($0) }))?.sceneDiffuseIrradiance else {
            throw HDRImportanceError.failed("storefront diffuse projection")
        }
        diffuse = sh.coefficients
    }
    let roughnesses = storefront == nil ? heldOutHDRRoughnesses : [0.35]
    let materials = roughnesses.enumerated().map { index, roughness in
        ProbeMaterial(label: "heldout-smooth-metal-\(index)", metallic: 1, roughness: roughness)
    }
    let preparationStart = ProcessInfo.processInfo.systemUptime
    let fixtureMS = (preparationStart - fixtureStart) * 1_000
    var samplers = [HDRImportanceSampler]()
    var caseSamplers = [String: HDRImportanceSampler]()
    switch mode {
    case .baseline:
        samplers = try probes.map { try HDRImportanceSampler(probe: $0) }
    case .misCompensated:
        samplers = try probes.map {
            try HDRImportanceSampler(probe: $0, distribution: .misCompensatedLuminance)
        }
    case .product, .productPower, .tent, .movingTent, .seamTent:
        caseSamplers.reserveCapacity(probes.count * views.count * materials.count)
        for probe in probes {
            for view in views {
                for material in materials {
                    let key = "\(probe.name)/\(view.name)/\(material.label)"
                    caseSamplers[key] = try HDRImportanceSampler(probe: probe, productFor: material, view: view,
                                                                    tent: mode.usesTent)
                }
            }
        }
    case .owenScrambled:
        samplers = try probes.map { try HDRImportanceSampler(probe: $0) }
    }
    let proposalTablePreparationMilliseconds = (ProcessInfo.processInfo.systemUptime - preparationStart) * 1_000
    let controlStart = ProcessInfo.processInfo.systemUptime
    let uniformControlFallbackStatus: String
    if mode.usesTent {
        let black = try SyntheticHDRProbe(name: "black-control", width: 8, height: 4,
                                          pixels: Array(repeating: .zero, count: 32))
        let fallback = try HDRImportanceSampler(probe: black, productFor: materials[0], view: views[0], tent: true)
        guard SpecularTentControls.pass(), fallback.usedBaselineFallback,
              let density = fallback.tent, aliasPDFConsistencyError(fallback) <= 1e-5,
              SpecularTentControls.integralError(density, width: 8, height: 4) <= 1e-8,
              arbitraryHDRMIS(probe: black, sampler: fallback, material: materials[0], view: views[0],
                              count: 1_024, sequenceSeed: 0, proposal: .visibleNormalMIS) == .zero else {
            throw HDRImportanceError.failed("tent distribution controls")
        }
        uniformControlFallbackStatus = "passed"
    } else if mode == .misCompensated {
        let uniform = try makeUniformControlProbe()
        let fallback = try HDRImportanceSampler(probe: uniform, distribution: .misCompensatedLuminance)
        guard fallback.usedBaselineFallback, aliasPDFConsistencyError(fallback) <= 1e-5 else {
            throw HDRImportanceError.failed("uniform environment did not recover to the baseline alias PDF")
        }
        uniformControlFallbackStatus = "passed"
    } else {
        uniformControlFallbackStatus = "not_run"
    }
    let proposals: [HDRGGXProposal] = mode == .baseline
        ? [.ndfMIS, .visibleNormalMIS] : [.visibleNormalMIS]
    let activeSamplers = caseSamplers.isEmpty ? samplers : Array(caseSamplers.values)
    var integralError = 0.0
    if mode.usesTent {
        for sampler in activeSamplers {
            guard let density = sampler.tent else { throw HDRImportanceError.failed("missing tent density") }
            let error = SpecularTentControls.integralError(density, width: sampler.probe.width,
                                                          height: sampler.probe.height)
            guard error <= 1e-8 else { throw HDRImportanceError.failed("tent density integral") }
            integralError = max(integralError, error)
        }
    }
    let pdfConsistencyError = activeSamplers.map(aliasPDFConsistencyError).max() ?? 0
    guard pdfConsistencyError <= 1e-5 else {
        throw HDRImportanceError.failed("held-out directional sample/PDF mismatch \(pdfConsistencyError)")
    }

    let controlMS = (ProcessInfo.processInfo.systemUptime - controlStart) * 1_000
    let oracleStart = ProcessInfo.processInfo.systemUptime
    func reference(_ probe: SyntheticHDRProbe, _ material: ProbeMaterial, _ view: HeldView)
        -> (coarse: SIMD3<Double>, fine: SIMD3<Double>, refined: SIMD3<Double>) {
        let coarse = arbitraryHDRSpecularOracle(
            probe: probe, material: material, view: view, polarCount: 512, azimuthCount: 1_024
        )
        let fine = arbitraryHDRSpecularOracle(
            probe: probe, material: material, view: view, polarCount: 1_024, azimuthCount: 2_048
        )
        let refined = arbitraryHDRSpecularOracle(
            probe: probe, material: material, view: view, polarCount: 2_048, azimuthCount: 4_096
        )
        return (coarse, fine, refined)
    }
    let interleaved = storefront?.views(interleaved: true).map { view in
        let tiers = reference(probes[0], materials[0], view)
        return StorefrontSpecularCheckPoint(viewDirection: view.worldVector,
            coarseOracle: tiers.coarse, fineOracle: tiers.fine, reference: tiers.refined)
    }
    var oracleResults = [String: (coarse: SIMD3<Double>, fine: SIMD3<Double>, refined: SIMD3<Double>)]()
    for (probe, view, material) in probes.flatMap({ probe in
        views.flatMap { view in materials.map { (probe, view, $0) } }
    }) {
        let key = "\(probe.name)/\(view.name)/\(material.label)"
        oracleResults[key] = reference(probe, material, view)
    }
    let oracleMilliseconds = (ProcessInfo.processInfo.systemUptime - oracleStart) * 1_000

    var measurements = [HDRHeldOutCaseMeasurement]()
    var candidateMilliseconds = [String: [String: Double]]()
    for (probeIndex, probe) in probes.enumerated() {
        for (viewIndex, view) in views.enumerated() {
            for (materialIndex, material) in materials.enumerated() {
                let key = "\(probe.name)/\(view.name)/\(material.label)"
                guard let oracle = oracleResults[key] else { throw HDRImportanceError.failed("held-out oracle result missing") }
                guard let sampler = caseSamplers[key] ?? (probeIndex < samplers.count ? samplers[probeIndex] : nil) else {
                    throw HDRImportanceError.failed("held-out environment proposal missing")
                }
                let coarseFineAgreement = heldOutOracleConverged(oracle.coarse, oracle.fine)
                let fineReferenceAgreement = heldOutOracleConverged(oracle.fine, oracle.refined)
                var methodMeasurements = [String: [HDRHeldOutSequenceMeasurement]]()
                for proposal in proposals {
                    var counts = [HDRHeldOutSequenceMeasurement]()
                    for count in heldOutHDRSampleCounts {
                        let sequenceCount = 8
                        var outcomes = [HDRHeldOutCandidateOutcome]()
                        outcomes.reserveCapacity(sequenceCount)
                        for sequence in 0..<sequenceCount {
                            let start = ProcessInfo.processInfo.systemUptime
                            let seed = UInt64(probeIndex * 10_000 + viewIndex * 100 + materialIndex * 10)
                                &+ UInt64(sequence) &* 100_003
                            let value = arbitraryHDRMIS(
                                probe: probe, sampler: sampler, material: material, view: view,
                                count: count, sequenceSeed: seed, proposal: proposal, shiftGGXSamples: true,
                                misExponent: mode == .productPower ? 1.5 : 1,
                                owenScramble: mode == .owenScrambled
                            )
                            candidateMilliseconds[proposal.rawValue, default: [:]][String(count), default: 0]
                                += (ProcessInfo.processInfo.systemUptime - start) * 1_000
                            let outcome = HDRHeldOutCandidateOutcome(value: value, reference: oracle.refined)
                            outcomes.append(outcome)
                        }
                        guard outcomes.count == sequenceCount else { throw HDRImportanceError.failed("held-out sequence missing") }
                        counts.append(HDRHeldOutSequenceMeasurement(
                            samplesPerProposal: count, firstSequence: outcomes[0],
                            passingSequences: outcomes.filter(\.passed).count, sequenceCount: outcomes.count,
                            sequenceOutcomes: outcomes
                        ))
                    }
                    methodMeasurements[proposal.rawValue] = counts
                }
                measurements.append(HDRHeldOutCaseMeasurement(
                    fixture: probe.name, view: view.name, nDotV: view.nv, normal: view.normal,
                    viewDirection: view.worldVector, roughness: material.roughness, metallic: material.metallic,
                    coarseOracle: oracle.coarse, fineOracle: oracle.fine, reference: oracle.refined,
                    coarseFineAgreement: coarseFineAgreement, fineReferenceAgreement: fineReferenceAgreement,
                    referenceConverged: fineReferenceAgreement,
                    referenceSamples: 2_048 * 4_096,
                    candidates: methodMeasurements
                ))
            }
        }
    }

    let summaries = proposals.flatMap { proposal in
        heldOutHDRSampleCounts.map { count in
            let caseSequences = measurements.compactMap { $0.candidates[proposal.rawValue] }
                .compactMap { $0.first(where: { $0.samplesPerProposal == count }) }
            let first = caseSequences.map(\.firstSequence)
            let missesAcrossSequences = caseSequences.reduce(0) { $0 + $1.sequenceCount - $1.passingSequences }
            return HDRHeldOutCountSummary(
                proposal: proposal.rawValue, samplesPerProposal: count, cases: first.count,
                firstSequenceMisses: first.filter { !$0.passed }.count,
                sequenceVariantsPerCase: caseSequences.first?.sequenceCount ?? 0,
                sequenceVariantMisses: missesAcrossSequences,
                firstSequenceMeanMaximumAbsoluteError: first.map(\.maximumAbsoluteError).reduce(0, +) / Double(max(1, first.count)),
                firstSequenceMaximumAbsoluteError: first.map(\.maximumAbsoluteError).max() ?? 0,
                firstSequenceMaximumRelativeError: first.map(\.maximumRelativeError).max() ?? 0
            )
        }
    }

    guard measurements.count == probes.count * views.count * materials.count else {
        throw HDRImportanceError.failed("held-out case coverage")
    }
    let metalProfile: HDRMetalProfileReport
    if mode == .productPower {
        metalProfile = HDRMetalProfileReport(
            status: "unavailable", deviceName: nil,
            unavailableReason: "The power-heuristic candidate is CPU-only; it has not been implemented or profiled in Metal.",
            profiles: []
        )
    } else {
        metalProfile = try profileHeldOutCandidateOnMetal(
            probes: probes, samplers: samplers, views: views, caseSamplers: caseSamplers,
            materials: materials, proposals: proposals, owenScramble: mode == .owenScrambled,
            guided: mode.usesTent
        )
    }
    let environmentProposalMode: String
    let samplingMethod: String
    switch mode {
    case .baseline:
        environmentProposalMode = "Uncompensated HDR luminance-times-solid-angle PDF with a 1% mean-luminance floor"
        samplingMethod = "balanced MIS between NDF-GGX or Heitz isotropic GGX visible normals and the same Walker alias environment proposal; both GGX proposal sequences use shifted radical inverses in bases 2/3, environment uses bases 5/7/11"
    case .misCompensated:
        environmentProposalMode = "MIS-compensated normal-independent HDR luminance PDF (cI=0.5; solid-angle mean; Walker alias table)"
        samplingMethod = "balanced MIS between Heitz isotropic GGX visible normals and the MIS-compensated Walker alias environment proposal; GGX sequences use shifted radical inverses in bases 2/3, environment uses bases 5/7/11"
    case .product:
        environmentProposalMode = "Per-case luminance times Cook-Torrance GGX target proxy over piecewise-constant lat-long cells, conditioned on the held-out view and material"
        samplingMethod = "balanced MIS between Heitz isotropic GGX visible normals and a per-case HDR-times-GGX product-proxy Walker alias proposal; GGX sequences use shifted radical inverses in bases 2/3, environment uses bases 5/7/11"
    case .productPower:
        environmentProposalMode = "Per-case luminance times Cook-Torrance GGX target proxy over piecewise-constant lat-long cells, conditioned on the held-out view and material"
        samplingMethod = "generalized power-heuristic MIS (beta=1.5) between Heitz isotropic GGX visible normals and a per-case HDR-times-GGX product-proxy Walker alias proposal; GGX sequences use shifted radical inverses in bases 2/3, environment uses bases 5/7/11"
    case .tent, .movingTent, .seamTent:
        environmentProposalMode = "Per-case GGX product CDF with overlapping linear tents, wrapped longitude and mirrored latitude caps"
        samplingMethod = "balanced visible-normal MIS and a bilinear tent proposal, shifted radical inverses in bases 2/3 and 5/7/11"
    case .owenScrambled:
        environmentProposalMode = "Uncompensated HDR luminance-times-solid-angle PDF with a 1% mean-luminance floor"
        samplingMethod = "balanced MIS between Heitz isotropic GGX visible normals and the Walker alias environment proposal using nested Owen digit scrambling in bases 2/3/5/7/11"
    }
    let tableBytes = activeSamplers.reduce(0) { $0 + $1.logicalTableBytes }
    let manifestProfile: String
    if mode.usesTent {
        manifestProfile = "320x180 repeated queries at 64, 512 and 1024 samples per proposal with precomputed local directions and environment PDFs. One warmup, seven timings. Also run all eight shifts as sparse 1024-sample queries. Separate host prep, upload and submit. No scene or display."
    } else if mode == .productPower {
        manifestProfile = "CPU-only power-heuristic candidate; no Metal implementation or profile is claimed"
    } else {
        manifestProfile = "320x180 repeated queries at 64 and 512 samples per proposal; one warmup and seven timed dispatches; GPU evaluates precomputed local directions and environment PDFs plus GGX BRDF and bilinear RGBA16Float lookup; excludes GPU proposal generation, alias preparation/PDF calculation, uploads, scene passes, temporal work and display costs"
    }
    var usage = rusage()
    if mode.usesTent && getrusage(RUSAGE_SELF, &usage) != 0 {
        throw HDRImportanceError.failed("missing memory measurement")
    }
    return HDRHeldOutManifest(
        schemaVersion: 1,
        scope: "frozen synthetic held-out gate; CPU oracle and candidate comparison, plus an optional compute-only Metal profile; not a runtime IBL result",
        oracle: "double-precision outgoing-hemisphere GGX Cook-Torrance midpoint quadrature; separable Smith visibility; bilinear lat-long radiance; 512x1024, 1024x2048, 2048x4096 polar/azimuth tiers",
        samplingMethod: samplingMethod,
        environmentProposalMode: environmentProposalMode,
        proposalTablePreparationMilliseconds: proposalTablePreparationMilliseconds,
        uniformControlFallbackStatus: uniformControlFallbackStatus,
        tolerance: "per channel abs(error) <= max(0.01 linear radiance, 3% of reference); oracle convergence max(0.005, 1% of finer value)",
        metalProfileMethod: manifestProfile,
        sampleCountsPerProposal: heldOutHDRSampleCounts, sequenceShiftsPerCase: 8,
        fixtureDigests: probes.map(heldOutFixtureDigest), fixtures: probes.map(\.name),
        fixtureDimensions: [probes[0].width, probes[0].height], caseCount: measurements.count,
        aliasTableBytes: mode.usesTent ? 0 : tableBytes,
        aliasPDFConsistencyError: pdfConsistencyError, oracleMilliseconds: oracleMilliseconds,
        candidateMilliseconds: candidateMilliseconds, metalProfile: metalProfile,
        summaries: summaries, measurements: measurements,
        tentTableBytes: mode.usesTent ? tableBytes : nil, tentIntegralError: mode.usesTent ? integralError : nil,
        tentControlMilliseconds: mode.usesTent ? controlMS : nil,
        fixtureGenerationMilliseconds: mode.usesTent ? fixtureMS : nil,
        peakRSSBeforeEncodingBytes: mode.usesTent ? Int64(usage.ru_maxrss) : nil,
        interleaved: interleaved, diffuseCoefficients: diffuse
    )
}

private func printSpecularReport(_ manifest: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(manifest)
    guard let output = String(data: data, encoding: .utf8) else {
        throw HDRImportanceError.failed("held-out manifest encoding")
    }
    print(output)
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
