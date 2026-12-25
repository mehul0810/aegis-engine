import Foundation

/// Opt-in scene-linear Rec.709 grade and bloom for bounded CPU-authored
/// radiance (e.g. stills and preview frames). Display encoding and exposure
/// remain the responsibility of the existing resolve pass.
public struct CinematicLook: Sendable {
    public static let maximumPixels = 262_144
    public static let maximumDimension = 1_024
    private static let radianceLimit: Float = 65_504 // finite FP16

    /// A bounded, uniformly sampled RGB cube. R changes fastest, then G, B.
    /// Input and output are linear radiance within the authored domain.
    public struct Grade: Sendable {
        public let dimension: Int
        public let domain: Float
        private let entries: [SIMD3<Float>]

        public init?(dimension: Int, domain: Float, entries: [SIMD3<Float>]) {
            guard (2...33).contains(dimension), (1...64).contains(domain),
                  entries.count == dimension * dimension * dimension,
                  entries.allSatisfy({ value in value.indices.allSatisfy { (0...domain).contains(value[$0]) } })
            else { return nil }
            self.dimension = dimension
            self.domain = domain
            self.entries = entries.capacity > entries.count ? entries.map { $0 } : entries
        }

        /// Preserve out-of-domain highlight energy rather than clipping the
        /// input to the LUT cube. The residual bypasses the grade.
        fileprivate func sample(_ input: SIMD3<Float>) -> SIMD3<Float> {
            let n = dimension - 1
            var bounded = SIMD3<Float>.zero
            var indices = SIMD3<Int>.zero
            var weights = SIMD3<Float>.zero
            for channel in 0..<3 {
                bounded[channel] = min(domain, input[channel])
                let position = bounded[channel] / domain * Float(n)
                indices[channel] = min(n - 1, Int(position))
                weights[channel] = position - Float(indices[channel])
            }
            func at(_ x: Int, _ y: Int, _ z: Int) -> SIMD3<Float> {
                entries[(indices.z + z) * dimension * dimension + (indices.y + y) * dimension + indices.x + x]
            }
            func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
                a * (1 - t) + b * t
            }
            let near = mix(mix(at(0, 0, 0), at(1, 0, 0), weights.x),
                           mix(at(0, 1, 0), at(1, 1, 0), weights.x), weights.y)
            let far = mix(mix(at(0, 0, 1), at(1, 0, 1), weights.x),
                          mix(at(0, 1, 1), at(1, 1, 1), weights.x), weights.y)
            return mix(near, far, weights.z) + (input - bounded)
        }
    }

    public struct Bloom: Equatable, Sendable {
        /// Exposed linear luminance relative to reference white.
        public let threshold: Float
        public let strength: Float
        /// Radius in input pixels, at most eight each direction.
        public let radius: Int
        fileprivate let kernel: [Float]

        public init?(threshold: Float, strength: Float, radius: Int) {
            guard (0.01...64).contains(threshold), (0...1).contains(strength),
                  (1...8).contains(radius) else { return nil }
            self.threshold = threshold
            self.strength = strength
            self.radius = radius
            let sigma = max(0.5, Double(radius) / 2)
            let weights = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
            let sum = weights.reduce(0, +)
            kernel = weights.map { Float($0 / sum) }
        }
    }

    public static let neutral = CinematicLook(grade: nil, gradeStrength: 0, bloom: nil)!
    public let grade: Grade?
    public let gradeStrength: Float
    public let bloom: Bloom?

    public init?(grade: Grade?, gradeStrength: Float, bloom: Bloom?) {
        guard (0...1).contains(gradeStrength), grade != nil || gradeStrength == 0 else { return nil }
        self.grade = grade
        self.gradeStrength = gradeStrength
        self.bloom = bloom
    }

    public static func pixelCount(width: Int, height: Int) -> Int? {
        guard (1...maximumDimension).contains(width), (1...maximumDimension).contains(height),
              width <= maximumPixels / height else { return nil }
        return width * height
    }

    /// Logical scratch bytes excluding caller-owned input and authored LUT.
    /// Three pixel arrays are reserved for active separable bloom.
    public func requiredWorkingBytes(width: Int, height: Int, amount: Float) -> Int? {
        guard (0...1).contains(amount), let count = Self.pixelCount(width: width, height: height) else { return nil }
        let arrays: Int
        if amount == 0 || (gradeStrength == 0 && (bloom?.strength ?? 0) == 0) { arrays = 0 }
        else if (bloom?.strength ?? 0) > 0 { arrays = 3 }
        else { arrays = 1 }
        return arrays * count * MemoryLayout<SIMD3<Float>>.stride
    }

    /// Grade in scene-linear space, then extract bloom using luminance in the
    /// supplied exposed domain. Return UNexposed radiance so ToneMapPass still
    /// applies exposure exactly once. No display transfer or UI processing.
    /// The caller can smoothly fade amount to zero, change presets at neutral,
    /// and fade back up. A rejected image/setting never publishes a partial image.
    public func process(_ pixels: [SIMD3<Float>], width: Int, height: Int, exposureStops: Float,
                        amount: Float, maximumWorkingBytes: Int) -> [SIMD3<Float>]? {
        guard ExposureAdaptation.supportedStops.contains(exposureStops),
              let count = Self.pixelCount(width: width, height: height), pixels.count == count,
              pixels.capacity <= Self.maximumPixels,
              let required = requiredWorkingBytes(width: width, height: height, amount: amount),
              maximumWorkingBytes >= required,
              pixels.allSatisfy({ value in value.indices.allSatisfy { (0...Self.radianceLimit).contains(value[$0]) } })
        else { return nil }
        if required == 0 { return pixels }
        let mix = gradeStrength * amount
        var output = pixels.map { input -> SIMD3<Float> in
            guard let grade, mix > 0 else { return input }
            return clamp(input * (1 - mix) + grade.sample(input) * mix)
        }
        guard let bloom, bloom.strength > 0 else { return output }
        let exposure = exp2f(exposureStops)
        let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let bright = output.map { value -> SIMD3<Float> in
            let luminance = (value.x * weights.x + value.y * weights.y + value.z * weights.z) * exposure
            // Continuous crossing of the threshold; no divide by zero.
            return luminance > bloom.threshold ? value * (1 - bloom.threshold / luminance) : .zero
        }
        var horizontal = Array(repeating: SIMD3<Float>.zero, count: count)
        let radius = bloom.radius
        for y in 0..<height {
            for x in 0..<width {
                var filtered = SIMD3<Float>.zero
                for offset in -radius...radius {
                    let sampleX = min(width - 1, max(0, x + offset))
                    filtered += bright[y * width + sampleX] * bloom.kernel[offset + radius]
                }
                horizontal[y * width + x] = filtered
            }
        }
        let strength = bloom.strength * amount
        for y in 0..<height {
            for x in 0..<width {
                var filtered = SIMD3<Float>.zero
                for offset in -radius...radius {
                    let sampleY = min(height - 1, max(0, y + offset))
                    filtered += horizontal[sampleY * width + x] * bloom.kernel[offset + radius]
                }
                let index = y * width + x
                output[index] = clamp(output[index] + strength * filtered)
            }
        }
        return output
    }

    private func clamp(_ value: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(min(Self.radianceLimit, max(0, value.x)), min(Self.radianceLimit, max(0, value.y)),
              min(Self.radianceLimit, max(0, value.z)))
    }
}
