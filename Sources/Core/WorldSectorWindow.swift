/// Synchronous residency for a game-selected set of sector generations. The game owns discovery,
/// payload loading and the accounting used to estimate each payload's resident bytes.
/// Budgets cover declared costs in this window. They exclude loader scratch space and any
/// resources the caller retains outside the window.
public struct WorldSectorWindow<ID: Hashable, Payload> {
    public struct Request: Equatable {
        public let id: ID
        public let origin: WorldPosition
        public let residentBytes: Int
        public let generationID: UInt64

        public init(id: ID, origin: WorldPosition, residentBytes: Int, generationID: UInt64 = 0) {
            self.id = id
            self.origin = origin
            self.residentBytes = residentBytes
            self.generationID = generationID
        }
    }

    public enum Rejection: Error, Equatable {
        case tooManySectors, duplicateSector, invalidSectorCost, windowBudgetExceeded
        case changedResidentSector, payloadDoesNotMatchRequest
    }

    // Optimized generic callers can reference both metadata accessors and
    // Key's Hashable witness across the module boundary. Swift 6.4 can emit
    // unresolved references for private nested types in release test builds.
    @usableFromInline
    internal struct Resident {
        let request: Request
        let payload: Payload
    }

    @usableFromInline
    internal struct Key: Hashable {
        let id: ID
        let generationID: UInt64
    }

    let maximumSectors: Int
    private let maximumSectorBytes: Int
    private let maximumResidentBytes: Int
    private var residents: [Key: Resident] = [:]
    private var residentGenerationsByID: [ID: Set<UInt64>] = [:]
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

    /// Returns a payload only when exactly one generation for `id` is resident.
    public func payload(for id: ID) -> Payload? {
        guard let generationID = uniqueResidentGenerationID(for: id) else { return nil }
        return payload(for: id, generationID: generationID)
    }

    public func payload(for id: ID, generationID: UInt64) -> Payload? {
        residents[Key(id: id, generationID: generationID)]?.payload
    }

    /// Qualified lookups match the entire admitted request. A reused ID and
    /// generation cannot authorize content created for a different origin or
    /// byte declaration.
    public func payload(for request: Request) -> Payload? {
        guard let resident = residents[Key(id: request.id, generationID: request.generationID)],
              resident.request == request else { return nil }
        return resident.payload
    }

    public func localOrigin(for request: Request, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        guard let resident = residents[Key(id: request.id, generationID: request.generationID)],
              resident.request == request else { return nil }
        return resident.request.origin.relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// A qualified resident lookup using a shared local precision contract.
    public func localOrigin(for request: Request, in frame: WorldPosition.LocalFrame) -> SIMD3<Float>? {
        guard let resident = residents[Key(id: request.id, generationID: request.generationID)],
              resident.request == request else { return nil }
        return frame.localPosition(of: resident.request.origin)
    }

    /// Composes the sector's world origin with a caller-owned floating origin.
    public func localOrigin(for id: ID, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        guard let generationID = uniqueResidentGenerationID(for: id) else { return nil }
        return localOrigin(for: id, generationID: generationID, relativeTo: origin,
                           maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    public func localOrigin(for id: ID, generationID: UInt64, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        residents[Key(id: id, generationID: generationID)]?.request.origin
            .relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// Replaces the desired active set. Invalid requests leave the existing window intact.
    /// Old generations are released before new loads. If a load fails, previously loaded and
    /// retained sectors remain usable and a retry loads only the missing generations. The
    /// generic default validator accepts any payload for source compatibility; pass a validator
    /// for manifest-bearing payloads, such as `WorldSectorGeneration.matches(request:payload:)`.
    public mutating func reconcile(_ requested: [Request],
                                   validate: (Request, Payload) -> Bool = { _, _ in true },
                                   load: (Request) throws -> Payload) throws {
        try retainRequested(requested)
        for request in requested where residents[Key(id: request.id, generationID: request.generationID)] == nil {
            let payload = try load(request)
            guard validate(request, payload) else { throw Rejection.payloadDoesNotMatchRequest }
            admit(request, payload: payload)
        }
    }

    mutating func retainRequested(_ requested: [Request]) throws {
        let wanted = try validatedKeys(requested)
        let expired = residents.keys.filter { !wanted.contains($0) }
        for key in expired { removeResident(for: key) }
    }

    func validateRequests(_ requested: [Request]) throws {
        _ = try validatedKeys(requested)
    }

    private func validatedKeys(_ requested: [Request]) throws -> Set<Key> {
        guard requested.count <= maximumSectors else { throw Rejection.tooManySectors }
        var wanted = Set<Key>()
        wanted.reserveCapacity(requested.count)
        var remaining = maximumResidentBytes
        for request in requested {
            let key = Key(id: request.id, generationID: request.generationID)
            guard wanted.insert(key).inserted else { throw Rejection.duplicateSector }
            guard (1...maximumSectorBytes).contains(request.residentBytes) else {
                throw Rejection.invalidSectorCost
            }
            guard request.residentBytes <= remaining else { throw Rejection.windowBudgetExceeded }
            remaining -= request.residentBytes
            if let resident = residents[key]?.request {
                guard resident.origin == request.origin, resident.residentBytes == request.residentBytes else {
                    throw Rejection.changedResidentSector
                }
            }
        }
        return wanted
    }

    func contains(_ id: ID, generationID: UInt64) -> Bool {
        residents[Key(id: id, generationID: generationID)] != nil
    }

    // The caller has already validated this request and its reservation.
    mutating func admit(_ request: Request, payload: Payload) {
        let key = Key(id: request.id, generationID: request.generationID)
        residents[key] = Resident(request: request, payload: payload)
        residentGenerationsByID[request.id, default: []].insert(request.generationID)
        residentBytes += request.residentBytes
    }

    private func uniqueResidentGenerationID(for id: ID) -> UInt64? {
        guard let generationIDs = residentGenerationsByID[id], generationIDs.count == 1 else { return nil }
        return generationIDs.first
    }

    private mutating func removeResident(for key: Key) {
        guard let resident = residents.removeValue(forKey: key) else { return }
        residentBytes -= resident.request.residentBytes
        guard var generationIDs = residentGenerationsByID[key.id] else { return }
        generationIDs.remove(key.generationID)
        if generationIDs.isEmpty {
            residentGenerationsByID.removeValue(forKey: key.id)
        } else {
            residentGenerationsByID[key.id] = generationIDs
        }
    }
}

extension WorldSectorWindow.Request: Sendable where ID: Sendable {}
