import AegisCore
import Foundation

// Internal, one-time preparation for the bounded mapped-decoration path.
// Area weights retain all texels for odd dimensions; color is averaged in linear light.
enum MaterialMipChain {
    enum Encoding { case linear, sRGB }
    struct Level {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }

    static func make(width: Int, height: Int, rgba: [UInt8], encoding: Encoding) -> [Level]? {
        guard (1...SceneMesh.BaseColor.maximumDimension).contains(width),
              (1...SceneMesh.BaseColor.maximumDimension).contains(height),
              rgba.count == width * height * 4 else { return nil }
        let decode: [Double] = (0...255).map { byte in
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        var levels = [Level(width: width, height: height, rgba: rgba)]
        while let source = levels.last, source.width > 1 || source.height > 1 {
            let w = max(1, source.width / 2), h = max(1, source.height / 2)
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
                                sums[channel] += value * weight
                            }
                        }
                    }
                    let weight = Double(source.width * source.height), offset = (y * w + x) * 4
                    for channel in 0..<4 {
                        var value = sums[channel] / weight
                        if encoding == .sRGB && channel < 3 {
                            value = value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
                        }
                        output[offset + channel] = UInt8(max(0, min(255, Int((value * 255).rounded()))))
                    }
                }
            }
            levels.append(Level(width: w, height: h, rgba: output))
        }
        return levels
    }
}
