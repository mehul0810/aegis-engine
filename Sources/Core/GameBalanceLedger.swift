/// Bounded integer balances for game-owned resources. Values are abstract units,
/// not real money. The game owns denominations, pricing and persistence.
/// Serialize all operations with the owning simulation tick.
public struct GameBalanceLedger<ID: Hashable & Comparable & Sendable>: Sendable {
    public struct Entry: Sendable, Equatable {
        public let account: ID
        public let balance: UInt64
    }
    public struct Transfer: Sendable {
        public let from: ID
        public let to: ID
        public let amount: UInt64
        public init(from: ID, to: ID, amount: UInt64) {
            self.from = from
            self.to = to
            self.amount = amount
        }
    }
    public enum Failure: Error, Equatable {
        case invalidInput, capacityReached, duplicateAccount, missingAccount
        case nonzeroBalance, insufficientBalance, overflow, staleRevision
    }
    public let capacity: Int
    public private(set) var revision: UInt64 = 0
    private var balances: [ID: UInt64] = [:]

    public init(capacity: Int) throws {
        guard (1...4096).contains(capacity) else { throw Failure.invalidInput }
        self.capacity = capacity
    }

    /// Create an account at zero. The consumer decides when creation is valid.
    public mutating func create(_ id: ID) throws {
        guard balances[id] == nil else { throw Failure.duplicateAccount }
        guard balances.count < capacity else { throw Failure.capacityReached }
        guard revision < UInt64.max else { throw Failure.overflow }
        balances[id] = 0
        revision += 1
    }

    public mutating func remove(_ id: ID) throws {
        guard let balance = balances[id] else { throw Failure.missingAccount }
        guard balance == 0 else { throw Failure.nonzeroBalance }
        guard revision < UInt64.max else { throw Failure.overflow }
        balances.removeValue(forKey: id)
        revision += 1
    }

    /// Authoritative issuance and destruction are deliberately explicit. The
    /// caller controls when they happen and records them in its save or journal.
    public mutating func setBalance(_ value: UInt64, for id: ID, expectedRevision: UInt64) throws {
        guard revision == expectedRevision else { throw Failure.staleRevision }
        guard balances[id] != nil else { throw Failure.missingAccount }
        guard revision < UInt64.max else { throw Failure.overflow }
        balances[id] = value
        revision += 1
    }

    /// Applies one ordered batch atomically. No transfer is visible on failure.
    /// Revision prevents the same request from being accidentally applied twice.
    public mutating func transfer(_ transfers: [Transfer], expectedRevision: UInt64) throws {
        guard revision == expectedRevision else { throw Failure.staleRevision }
        guard (1...64).contains(transfers.count), revision < UInt64.max else { throw Failure.invalidInput }
        var staged = balances
        for item in transfers {
            guard item.from != item.to, item.amount > 0 else { throw Failure.invalidInput }
            guard let source = staged[item.from], let destination = staged[item.to] else { throw Failure.missingAccount }
            guard source >= item.amount else { throw Failure.insufficientBalance }
            let (sum, overflow) = destination.addingReportingOverflow(item.amount)
            guard !overflow else { throw Failure.overflow }
            staged[item.from] = source - item.amount
            staged[item.to] = sum
        }
        balances = staged
        revision += 1
    }

    public func balance(of id: ID) -> UInt64? { balances[id] }
    /// Stable ordering is useful to consumers building their own save format.
    public func snapshot() -> [Entry] {
        balances.keys.sorted().map { Entry(account: $0, balance: balances[$0]!) }
    }
}
