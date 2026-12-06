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
