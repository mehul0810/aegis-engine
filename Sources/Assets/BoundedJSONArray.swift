import Foundation

protocol AssetJSONArrayLimit {
    static var maximumCount: Int { get }
}

struct AssetJSONArrayLimitError: Error {}

/// A typed JSON array that checks its item count before decoding each element.
struct BoundedJSONArray<Element: Decodable, Limit: AssetJSONArrayLimit>: Decodable, RandomAccessCollection {
    typealias Index = Int

    let values: [Element]

    var startIndex: Int { values.startIndex }
    var endIndex: Int { values.endIndex }
    subscript(position: Int) -> Element { values[position] }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        if let count = container.count, count > Limit.maximumCount {
            throw AssetJSONArrayLimitError()
        }

        var decoded: [Element] = []
        if let count = container.count {
            decoded.reserveCapacity(count)
        }
        while !container.isAtEnd {
            guard decoded.count < Limit.maximumCount else {
                throw AssetJSONArrayLimitError()
            }
            decoded.append(try container.decode(Element.self))
        }
        values = decoded
    }
}

enum AssetJSONShapeError: Error {
    case tooManyTokens
    case malformed
}

/// Performs a small, allocation-free structural scan before Foundation decodes JSON values.
enum AssetJSONShape {
    static func validate(_ data: Data, maximumDepth: Int = 16, maximumTokens: Int = 100_000) throws {
        var depth = 0
        var tokens = 0
        var inString = false
        var escaped = false

        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard !bytes.isEmpty else { throw AssetJSONShapeError.malformed }
            let (encoding, start) = detectEncoding(bytes)
            var offset = start

            while offset < bytes.count {
                let scalar = try nextScalar(encoding, bytes: bytes, offset: &offset)
                if inString {
                    if escaped { escaped = false }
                    else if scalar == 0x5C { escaped = true }
                    else if scalar == 0x22 { inString = false }
                    continue
                }

                switch scalar {
                case 0x22:
                    inString = true
                    tokens += 1
                case 0x7B, 0x5B:
                    depth += 1
                    tokens += 1
                    guard depth <= maximumDepth else { throw AssetJSONShapeError.malformed }
                case 0x7D, 0x5D:
                    depth -= 1
                    guard depth >= 0 else { throw AssetJSONShapeError.malformed }
                case 0x2C, 0x3A:
                    tokens += 1
                default:
                    break
                }
                guard tokens <= maximumTokens else { throw AssetJSONShapeError.tooManyTokens }
            }
        }

        guard depth == 0, !inString, !escaped else { throw AssetJSONShapeError.malformed }
    }

    private enum Encoding: Equatable {
        case utf8
        case utf16LittleEndian
        case utf16BigEndian
        case utf32LittleEndian
        case utf32BigEndian
    }

    private static func detectEncoding(_ bytes: UnsafeBufferPointer<UInt8>) -> (Encoding, Int) {
        if bytes.count >= 4 {
            if bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0xFE, bytes[3] == 0xFF {
                return (.utf32BigEndian, 4)
            }
            if bytes[0] == 0xFF, bytes[1] == 0xFE, bytes[2] == 0x00, bytes[3] == 0x00 {
                return (.utf32LittleEndian, 4)
            }
        }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return (.utf8, 3)
        }
        if bytes.count >= 2 {
            if bytes[0] == 0xFE, bytes[1] == 0xFF { return (.utf16BigEndian, 2) }
            if bytes[0] == 0xFF, bytes[1] == 0xFE { return (.utf16LittleEndian, 2) }
        }
        if bytes.count >= 4 {
            if bytes[0] == 0, bytes[1] == 0, bytes[2] == 0, bytes[3] < 0x80 {
                return (.utf32BigEndian, 0)
            }
            if bytes[0] < 0x80, bytes[1] == 0, bytes[2] == 0, bytes[3] == 0 {
                return (.utf32LittleEndian, 0)
            }
            if bytes[0] == 0, bytes[1] < 0x80, bytes[2] == 0 {
                return (.utf16BigEndian, 0)
            }
            if bytes[0] < 0x80, bytes[1] == 0, bytes[3] == 0 {
                return (.utf16LittleEndian, 0)
            }
        }
        if bytes.count >= 2 {
            if bytes[0] == 0, bytes[1] < 0x80 { return (.utf16BigEndian, 0) }
            if bytes[0] < 0x80, bytes[1] == 0 { return (.utf16LittleEndian, 0) }
        }
        return (.utf8, 0)
    }

    private static func nextScalar(
        _ encoding: Encoding,
        bytes: UnsafeBufferPointer<UInt8>,
        offset: inout Int
    ) throws -> UInt32 {
        switch encoding {
        case .utf8:
            return try nextUTF8Scalar(bytes: bytes, offset: &offset)
        case .utf16LittleEndian, .utf16BigEndian:
            let littleEndian = encoding == .utf16LittleEndian
            let first = try nextUTF16Unit(bytes: bytes, offset: &offset, littleEndian: littleEndian)
            if (0xD800...0xDBFF).contains(first) {
                let second = try nextUTF16Unit(bytes: bytes, offset: &offset, littleEndian: littleEndian)
                guard (0xDC00...0xDFFF).contains(second) else { throw AssetJSONShapeError.malformed }
                return 0x1_0000 + (UInt32(first - 0xD800) << 10) + UInt32(second - 0xDC00)
            }
            guard !(0xDC00...0xDFFF).contains(first) else { throw AssetJSONShapeError.malformed }
            return UInt32(first)
        case .utf32LittleEndian, .utf32BigEndian:
            let littleEndian = encoding == .utf32LittleEndian
            guard offset <= bytes.count - 4 else { throw AssetJSONShapeError.malformed }
            let a = UInt32(bytes[offset]), b = UInt32(bytes[offset + 1])
            let c = UInt32(bytes[offset + 2]), d = UInt32(bytes[offset + 3])
            offset += 4
            let scalar = littleEndian ? a | (b << 8) | (c << 16) | (d << 24)
                                      : (a << 24) | (b << 16) | (c << 8) | d
            guard scalar <= 0x10_FFFF, !(0xD800...0xDFFF).contains(scalar) else {
                throw AssetJSONShapeError.malformed
            }
            return scalar
        }
    }

    private static func nextUTF16Unit(
        bytes: UnsafeBufferPointer<UInt8>, offset: inout Int, littleEndian: Bool
    ) throws -> UInt16 {
        guard offset <= bytes.count - 2 else { throw AssetJSONShapeError.malformed }
        let first = UInt16(bytes[offset]), second = UInt16(bytes[offset + 1])
        offset += 2
        return littleEndian ? first | (second << 8) : (first << 8) | second
    }

    private static func nextUTF8Scalar(bytes: UnsafeBufferPointer<UInt8>, offset: inout Int) throws -> UInt32 {
        let first = bytes[offset]
        offset += 1
        if first < 0x80 { return UInt32(first) }

        let continuationCount: Int
        var scalar: UInt32
        switch first {
        case 0xC2...0xDF:
            continuationCount = 1
            scalar = UInt32(first & 0x1F)
        case 0xE0...0xEF:
            continuationCount = 2
            scalar = UInt32(first & 0x0F)
        case 0xF0...0xF4:
            continuationCount = 3
            scalar = UInt32(first & 0x07)
        default:
            throw AssetJSONShapeError.malformed
        }

        for index in 0..<continuationCount {
            guard offset < bytes.count else { throw AssetJSONShapeError.malformed }
            let next = bytes[offset]
            offset += 1
            guard (0x80...0xBF).contains(next) else { throw AssetJSONShapeError.malformed }
            if index == 0 {
                if first == 0xE0 && next < 0xA0 { throw AssetJSONShapeError.malformed }
                if first == 0xED && next >= 0xA0 { throw AssetJSONShapeError.malformed }
                if first == 0xF0 && next < 0x90 { throw AssetJSONShapeError.malformed }
                if first == 0xF4 && next > 0x8F { throw AssetJSONShapeError.malformed }
            }
            scalar = (scalar << 6) | UInt32(next & 0x3F)
        }
        return scalar
    }
}
