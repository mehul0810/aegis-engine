/// Synchronous residency for a game-selected set of sectors. The game owns discovery,
/// payload loading and the accounting used to estimate each payload's resident bytes.
/// Budgets cover declared costs in this window. They exclude loader scratch space and any
/// resources the caller retains outside the window.
public struct WorldSectorWindow<ID: Hashable, Payload> {
    public struct Request: Equatable {
        public let id: ID
        public let origin: WorldPosition
        public let residentBytes: Int

        public init(id: ID, origin: WorldPosition, residentBytes: Int) {
            self.id = id
            self.origin = origin
            self.residentBytes = residentBytes
        }
    }

    public enum Rejection: Error, Equatable {
        case tooManySectors, duplicateSector, invalidSectorCost, windowBudgetExceeded, changedResidentSector
    }

    private struct Resident {
        let request: Request
        let payload: Payload
    }

    private let maximumSectors: Int
    private let maximumSectorBytes: Int
    private let maximumResidentBytes: Int
    private var residents: [ID: Resident] = [:]
    public private(set) var residentBytes = 0
    public var residentCount: Int { residents.count }

    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int) {
        guard maximumSectors > 0, maximumSectorBytes > 0, maximumSectorBytes <= maximumResidentBytes else {
            return nil
        }
        self.maximumSectors = maximumSectors
        self.maximumSectorBytes = maximumSectorBytes
        self.maximumResidentBytes = maximumResidentBytes
    }

    public func payload(for id: ID) -> Payload? { residents[id]?.payload }

    /// Composes the sector's world origin with a caller-owned floating origin.
    public func localOrigin(for id: ID, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        residents[id]?.request.origin.relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// Replaces the desired active set. Invalid requests leave the existing window intact.
    /// Old sectors are released before new loads. If a load fails, previously loaded and
    /// retained sectors remain usable and a retry loads only the missing sectors.
    public mutating func reconcile(_ requested: [Request], load: (Request) throws -> Payload) throws {
        try retainRequested(requested)
        for request in requested where residents[request.id] == nil {
            let payload = try load(request)
            admit(request, payload: payload)
        }
    }

    mutating func retainRequested(_ requested: [Request]) throws {
        guard requested.count <= maximumSectors else { throw Rejection.tooManySectors }
        var wanted = Set<ID>()
        wanted.reserveCapacity(requested.count)
        var remaining = maximumResidentBytes
        for request in requested {
            guard wanted.insert(request.id).inserted else { throw Rejection.duplicateSector }
            guard (1...maximumSectorBytes).contains(request.residentBytes) else {
                throw Rejection.invalidSectorCost
            }
            guard request.residentBytes <= remaining else { throw Rejection.windowBudgetExceeded }
            remaining -= request.residentBytes
            if let resident = residents[request.id]?.request {
                guard resident.origin == request.origin, resident.residentBytes == request.residentBytes else {
                    throw Rejection.changedResidentSector
                }
            }
        }

        let expired = residents.keys.filter { !wanted.contains($0) }
        for id in expired {
            if let resident = residents.removeValue(forKey: id) { residentBytes -= resident.request.residentBytes }
        }
    }

    func contains(_ id: ID) -> Bool { residents[id] != nil }

    // The caller has already validated this request and its reservation.
    mutating func admit(_ request: Request, payload: Payload) {
        residents[request.id] = Resident(request: request, payload: payload)
        residentBytes += request.residentBytes
    }
}

extension WorldSectorWindow.Request: Sendable where ID: Sendable {}
