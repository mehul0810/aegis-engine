/// One bounded allocation of indivisible units. Higher priority requests are
/// served first. Within each class the caller can rotate the first claimant
/// by retaining the last served ID from the previous allocation.
public enum DistrictSupply {
    public struct Request: Sendable {
        public let id: UInt64
        public let units: Int
        public let priority: UInt8

        public init(id: UInt64, units: Int, priority: UInt8 = 0) {
            self.id = id
            self.units = units
            self.priority = priority
        }
    }

    public struct Allocation: Sendable, Equatable {
        public let grants: [UInt64: Int]
        public let remaining: Int
        public let lastServed: UInt64?
    }

    public enum Failure: Error { case invalidRequest }

    public static func allocate(units: Int, requests: [Request], after cursor: UInt64? = nil) throws -> Allocation {
        guard units >= 0, requests.count <= 256,
              requests.allSatisfy({ $0.units > 0 }), Set(requests.map(\.id)).count == requests.count
        else { throw Failure.invalidRequest }
        let ordered = requests.sorted { a, b in
            if a.priority != b.priority { return a.priority > b.priority }
            if let cursor, (a.id > cursor) != (b.id > cursor) { return a.id > cursor }
            return a.id < b.id
        }
        var remaining = units
        var grants = [UInt64: Int]()
        var last = cursor
        for request in ordered {
            guard remaining > 0 else { break }
            let amount = min(remaining, request.units)
            grants[request.id] = amount
            remaining -= amount
            last = request.id
        }
        return Allocation(grants: grants, remaining: remaining, lastServed: last)
    }
}
