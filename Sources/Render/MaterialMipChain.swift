import Foundation

// Internal, bounded CPU reduction for generic scene-snapshot material textures.
// Area weights retain all texels for odd dimensions; color is averaged in linear light.
enum MaterialMipChain {
    enum Encoding { case linear, sRGB }

    /// Conservative payload bound for the sRGB decode table and the
    /// cutout coverage histogram, both indexed by one byte.
    static let reductionTableBytes = 256 * (MemoryLayout<Double>.stride + MemoryLayout<Int>.stride)

    struct Level {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }

    static func make(width: Int, height: Int, rgba: [UInt8], encoding: Encoding) -> [Level]? {
        reduce(width: width, height: height, rgba: rgba, encoding: encoding, cutoff: nil)
    }

    /// Match the V1 CPU comparison, including equality and a cutoff no byte reaches.
    static func firstCoveredByte(cutoff: Double, factor: Double) -> Int {
        (0...255).first { Double($0) / 255 * factor >= cutoff } ?? 256
    }

    /// Straight sRGB input, linear alpha. Preserve coverage at texel centers.
    static func makeCutout(width: Int, height: Int, rgba: [UInt8], cutoff: Double, factor: Double) -> [Level]? {
        guard cutoff.isFinite, cutoff >= 0, (0...1).contains(factor) else { return nil }
        let first = firstCoveredByte(cutoff: cutoff, factor: factor)
        return reduce(width: width, height: height, rgba: rgba, encoding: .sRGB, cutoff: first == 0 ? nil : first)
    }

    /// Only a validated face atlas can supply the extra top level.
    static func makePortrait(_ atlas: PortraitRig.FaceAtlas) -> [Level]? {
        let n = atlas.edge
        let first = (width: n, height: n)
        let tail = n == 1 ? [] : SceneSnapshotMaterialTexturePolicyV1.mipDimensions(width: n/2, height: n/2)
        guard let tail else { return nil }
        return reduce(width: n, height: n, rgba: atlas.pigment, encoding: .sRGB,
                      cutoff: nil, dimensions: [first] + tail, associateAlpha: true)
    }

    private static func encodeSRGB(_ value: Double) -> Double {
        value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
    }

    private static func reduce(width: Int, height: Int, rgba: [UInt8], encoding: Encoding, cutoff: Int?,
                               dimensions supplied: [(width: Int, height: Int)]? = nil,
                               associateAlpha: Bool = false) -> [Level]? {
        guard let dimensions = supplied ?? SceneSnapshotMaterialTexturePolicyV1.mipDimensions(width: width, height: height),
              rgba.count == width * height * 4 else { return nil }
        let coverage = cutoff.map { threshold in
            stride(from: 3, to: rgba.count, by: 4).reduce(0) { $0 + (Int(rgba[$1]) >= threshold ? 1 : 0) }
        }
        let decode: [Double] = (0...255).map { byte in
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        var base = rgba
        if associateAlpha {
            // Associate colour in linear light before even the first
            // hardware bilinear sample. Unpainted texels carry no pigment.
            for i in stride(from: 0, to: rgba.count, by: 4) where rgba[i+3] < 255 {
                let alpha = Double(rgba[i+3]) / 255
                for c in 0..<3 {
                    let value = decode[Int(rgba[i+c])] * alpha
                    base[i+c] = UInt8(clamping: Int((255 * encodeSRGB(value)).rounded()))
                }
            }
        }
        var levels = [Level(width: width, height: height, rgba: base)]
        for nextDimensions in dimensions.dropFirst() {
            let source = levels[levels.count - 1]
            let w = nextDimensions.width, h = nextDimensions.height
            var output = [UInt8](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                let top = y * source.height, bottom = (y + 1) * source.height
                for x in 0..<w {
                    let left = x * source.width, right = (x + 1) * source.width
                    var sums = SIMD4<Double>.zero
                    for sy in (top / h)..<((bottom + h - 1) / h) {
                        let wy = min(bottom, (sy + 1) * h) - max(top, sy * h)
                        for sx in (left / w)..<((right + w - 1) / w) {
                            let wx = min(right, (sx + 1) * w) - max(left, sx * w)
                            let weight = Double(wx * wy), offset = (sy * source.width + sx) * 4
                            for channel in 0..<4 {
                                let byte = source.rgba[offset + channel]
                                let value = encoding == .sRGB && channel < 3 ? decode[Int(byte)] : Double(byte) / 255
                                let opacity = cutoff != nil && channel < 3 ? Double(source.rgba[offset + 3]) / 255 : 1
                                sums[channel] += value * weight * opacity
                            }
                        }
                    }
                    let weight = Double(source.width * source.height), offset = (y * w + x) * 4
                    for channel in 0..<4 {
                        let divisor = cutoff != nil && channel < 3 ? sums.w : weight
                        var value = divisor == 0 ? 0 : sums[channel] / divisor
                        if encoding == .sRGB && channel < 3 {
                            value = encodeSRGB(value)
                        }
                        output[offset + channel] = UInt8(max(0, min(255, Int((value * 255).rounded()))))
                    }
                }
            }
            if let cutoff, let coverage, (1...255).contains(cutoff) {
                let baseCount = width * height
                let target = (coverage * w * h + baseCount / 2) / baseCount
                preserveCoverage(&output, threshold: UInt8(cutoff), target: target)
            }
            levels.append(Level(width: w, height: h, rgba: output))
        }
        return levels
    }

    // Keep the strongest target samples. Distribute equal boundary values evenly
    // in raster order, without allocating a per-pixel index or sorting the image.
    private static func preserveCoverage(_ pixels: inout [UInt8], threshold: UInt8, target: Int) {
        var bins = [Int](repeating: 0, count: 256)
        for i in stride(from: 3, to: pixels.count, by: 4) { bins[Int(pixels[i])] += 1 }
        var boundary = 255, remaining = target
        while remaining > bins[boundary] {
            remaining -= bins[boundary]
            boundary -= 1
        }
        var phase = 0
        for i in stride(from: 3, to: pixels.count, by: 4) {
            let value = Int(pixels[i])
            var keep = value > boundary
            if value == boundary {
                phase -= remaining
                keep = phase < 0
                if keep { phase += bins[boundary] }
            }
            pixels[i] = keep ? max(pixels[i], threshold) : min(pixels[i], threshold - 1)
        }
    }
}
