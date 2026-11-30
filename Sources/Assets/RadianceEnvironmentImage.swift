import Foundation

/// A bounded Radiance RGBE image whose channels the caller authored as linear sRGB.
/// RGBE stores the shared exponent; it does not itself identify RGB primaries.
public struct RadianceEnvironmentImage: Sendable {
    public enum Rejection: Error, Equatable {
        case invalidFile, tooLarge, malformed, unsupportedHeader, invalidDimensions, unsupportedScanline
    }

    public static let maximumBytes = 2 * 1024 * 1024
    public let width: Int
    public let height: Int
    public let linearRGB: [SIMD3<Float>]

    public static func readLinearSRGB(from url: URL) throws -> Self {
        let data: Data
        do { data = try BoundedAssetFile.read(url, maximumBytes: maximumBytes) }
        catch BoundedAssetFile.Rejection.tooLarge { throw Rejection.tooLarge }
        catch BoundedAssetFile.Rejection.invalidFile { throw Rejection.invalidFile }
        return try decodeLinearSRGB(data)
    }

    public static func decodeLinearSRGB(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw Rejection.tooLarge }
        return try data.withUnsafeBytes { bytes in
            var cursor = Cursor(bytes: bytes)
            let (width, height) = try cursor.dimensions()
            var plane = Array(repeating: UInt8(0), count: width * 4)
            var pixels: [SIMD3<Float>] = []
            pixels.reserveCapacity(width * height)
            for _ in 0..<height {
                let first = try cursor.byte()
                let second = try cursor.byte()
                let high = try cursor.byte()
                let low = try cursor.byte()
                guard first == 2, second == 2, ((Int(high) << 8) | Int(low)) == width
                else { throw Rejection.unsupportedScanline }
                for channel in 0..<4 {
                    try cursor.decodePlane(into: &plane, start: channel * width, count: width)
                }
                for x in 0..<width {
                    let exponent = plane[3 * width + x]
                    if exponent == 0 {
                        pixels.append(.zero)
                    } else {
                        let scale = Float(sign: .plus, exponent: Int(exponent) - 136, significand: 1)
                        let mantissas = SIMD3(Float(plane[x]), Float(plane[width + x]), Float(plane[2 * width + x]))
                        pixels.append((mantissas + 0.5) * scale)
                    }
                }
            }
            guard cursor.offset == bytes.count else { throw Rejection.malformed }
            return Self(width: width, height: height, linearRGB: pixels)
        }
    }

    private struct Cursor {
        private static let headerMaximum = 4096
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        mutating func dimensions() throws -> (Int, Int) {
            guard try line() == "#?RADIANCE" else { throw Rejection.unsupportedHeader }
            var format = false
            while true {
                let header = try line()
                if header.isEmpty { break }
                if header == "FORMAT=32-bit_rle_rgbe", !format {
                    format = true
                    continue
                }
                if header.hasPrefix("#") || header.hasPrefix("SOFTWARE=") || header.hasPrefix("CAPDATE=") { continue }
                let parts = header.split(separator: "=", maxSplits: 1)
                if parts.count == 2, acceptsMetadata(key: parts[0], value: parts[1]) { continue }
                throw Rejection.unsupportedHeader
            }
            guard format else { throw Rejection.unsupportedHeader }
            let fields = try line().split(whereSeparator: \.isWhitespace)
            guard fields.count == 4, fields[0] == "-Y", fields[2] == "+X",
                  let height = Int(fields[1]), let width = Int(fields[3]),
                  (8...512).contains(width), (4...256).contains(height), width == 2 * height
            else { throw Rejection.invalidDimensions }
            return (width, height)
        }

        private func acceptsMetadata(key: Substring, value: Substring) -> Bool {
            if key == "EXPOSURE" || key == "GAMMA" { return Double(value) == 1 }
            let fields = value.split(whereSeparator: \.isWhitespace)
            let values = fields.compactMap { Double($0) }
            guard values.count == fields.count else { return false }
            if key == "COLORCORR" { return values == [1, 1, 1] }
            if key == "PRIMARIES" {
                let srgb = [0.64, 0.33, 0.30, 0.60, 0.15, 0.06, 0.3127, 0.3290]
                return values.count == srgb.count && zip(values, srgb).allSatisfy { abs($0 - $1) <= 0.00001 }
            }
            return false
        }

        mutating func line() throws -> String {
            let start = offset
            while offset < min(bytes.count, Self.headerMaximum) {
                let value = bytes[offset]
                offset += 1
                if value == 10 {
                    let end = offset > start + 1 && bytes[offset - 2] == 13 ? offset - 2 : offset - 1
                    guard let string = String(bytes: bytes[start..<end], encoding: .ascii)
                    else { throw Rejection.malformed }
                    return string
                }
                guard value == 13 || value == 9 || (32...126).contains(value) else { throw Rejection.malformed }
            }
            throw Rejection.malformed
        }

        mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw Rejection.malformed }
            let result = bytes[offset]
            offset += 1
            return result
        }

        mutating func decodePlane(into output: inout [UInt8], start: Int, count: Int) throws {
            var written = 0
            while written < count {
                let code = Int(try byte())
                let run = code > 128
                let length = run ? code - 128 : code
                guard length > 0, length <= count - written else { throw Rejection.malformed }
                if run {
                    let value = try byte()
                    for index in 0..<length { output[start + written + index] = value }
                } else {
                    guard length <= bytes.count - offset else { throw Rejection.malformed }
                    for index in 0..<length { output[start + written + index] = bytes[offset + index] }
                    offset += length
                }
                written += length
            }
        }
    }
}
