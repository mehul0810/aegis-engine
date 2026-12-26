import Foundation

/// Bounded composition of existing deterministic state machines. The serialized
/// game owner interprets admitted numeric action IDs. No scripts or callbacks run.
/// Keep one serialized owning value: copying it preserves its logical owner
/// identity, not an independent session. Construct a new composition for that.
public struct GameplayCompositionV1: Sendable {
    public struct Action: Sendable {
        public let id: UInt16
        public let provider: UInt16?
        public init(id: UInt16, provider: UInt16? = nil) {
            self.id = id
            self.provider = provider
        }
    }

    public struct Machine: Sendable {
        public let id: UInt16
        public let states: [UInt16]
        public let start: UInt16
        public let rules: [GameplayRules.Rule]
        public init(id: UInt16, states: [UInt16], start: UInt16, rules: [GameplayRules.Rule]) {
            self.id = id
            self.states = states
            self.start = start
            self.rules = rules
        }
    }

    public struct Input: Sendable {
        public let machine: UInt16
        public let value: UInt16
        public init(machine: UInt16, value: UInt16) {
            self.machine = machine
            self.value = value
        }
    }

    /// Distinguishes an installed provider lifetime from a later installation.
    public struct ProviderLease: Equatable, Sendable {
        public let id: UInt16
        public let generation: UInt64
        fileprivate let owner: UUID
    }

    public struct Directive: Equatable, Sendable {
        public let machine: UInt16
        public let input: UInt16
        public let previousState: UInt16
        public let resultingState: UInt16
        public let action: UInt16
        public let providerLease: ProviderLease?
    }

    /// Candidate state is private. Previewed directives are not dispatch
    /// authority; commit must succeed on the same owner and revision first.
    public struct Plan: Sendable {
        public let baseRevision: UInt64
        public let directives: [Directive]
        fileprivate let owner: UUID
        fileprivate let candidate: [UInt16: GameplayRules]
    }

    public enum Failure: Error, Equatable {
        case unsupportedVersion(Int), limit
        case invalidAction(index: Int), invalidMachine(index: Int)
        case invalidActionReference(machine: UInt16, rule: Int)
        case invalidRules(machine: UInt16, reason: GameplayRules.Failure)
        case unknownMachine(index: Int, id: UInt16)
        case inputRejected(index: Int, machine: UInt16, reason: GameplayRules.Failure)
        case unknownProvider(UInt16), alreadyInstalled(UInt16)
        case staleLease, staleRevision, wrongOwner, closed
        case invalidCheckpoint, checkpointDefinitionMismatch
    }

    private let owner = UUID()
    private var machines: [UInt16: GameplayRules]
    private var actions: [UInt16: Action]
    private var providerMachines: [UInt16: [UInt16]]
    private var installed: [UInt16: ProviderLease] = [:]
    public private(set) var revision: UInt64 = 0
    public private(set) var isClosed = false
    public var logicalRuleBytes: Int { machines.values.reduce(0) { $0 + $1.logicalRuleBytes } }
    public var activeProviderCount: Int { installed.count }

    public init(version: Int, actions: [Action], machines: [Machine]) throws {
        guard version == 1 else { throw Failure.unsupportedVersion(version) }
        guard (1...256).contains(actions.count), (1...32).contains(machines.count) else { throw Failure.limit }
        var actionTable: [UInt16: Action] = [:]
        var providers = Set<UInt16>()
        for (index, action) in actions.enumerated() {
            guard action.id != 0, action.provider != 0,
                  actionTable.updateValue(action, forKey: action.id) == nil else {
                throw Failure.invalidAction(index: index)
            }
            if let provider = action.provider { providers.insert(provider) }
            guard providers.count <= 32 else { throw Failure.limit }
        }
        var machineTable: [UInt16: GameplayRules] = [:]
        var providerIndex: [UInt16: [UInt16]] = [:]
        var remainingRules = 1024
        for (index, machine) in machines.enumerated() {
            guard machine.id != 0, machineTable[machine.id] == nil else { throw Failure.invalidMachine(index: index) }
            guard machine.rules.count <= remainingRules else { throw Failure.limit }
            remainingRules -= machine.rules.count
            var requiredProviders = Set<UInt16>()
            for (ruleIndex, rule) in machine.rules.enumerated() {
                guard let action = actionTable[rule.action], action.provider == rule.provider else {
                    throw Failure.invalidActionReference(machine: machine.id, rule: ruleIndex)
                }
                if let provider = rule.provider { requiredProviders.insert(provider) }
            }
            do {
                machineTable[machine.id] = try GameplayRules(version: 1, states: machine.states,
                                                            start: machine.start, rules: machine.rules)
            } catch let failure as GameplayRules.Failure {
                throw Failure.invalidRules(machine: machine.id, reason: failure)
            }
            for provider in requiredProviders.sorted() { providerIndex[provider, default: []].append(machine.id) }
        }
        self.machines = machineTable
        self.actions = actionTable
        providerMachines = providerIndex.mapValues { $0.sorted() }
    }

    public func state(of machine: UInt16) -> UInt16? { machines[machine]?.state }
    public func states() -> [(machine: UInt16, state: UInt16)] {
        machines.keys.sorted().compactMap { id in machines[id].map { (id, $0.state) } }
    }

    private func requireRevision(_ expected: UInt64) throws {
        guard !isClosed else { throw Failure.closed }
        guard revision == expected, revision < UInt64.max else { throw Failure.staleRevision }
    }

    /// Install availability throughout all affected machines atomically.
    /// The game owns the actual service. No code is loaded here.
    public mutating func installProvider(_ id: UInt16, expectedRevision: UInt64) throws -> ProviderLease {
        try requireRevision(expectedRevision)
        guard let dependent = providerMachines[id] else { throw Failure.unknownProvider(id) }
        guard installed[id] == nil else { throw Failure.alreadyInstalled(id) }
        var staged = machines
        try Self.setProvider(id, available: true, dependent: dependent, machines: &staged)
        let lease = ProviderLease(id: id, generation: revision + 1, owner: owner)
        machines = staged
        installed[id] = lease
        revision += 1
        return lease
    }

    public func isCurrent(_ lease: ProviderLease) -> Bool {
        !isClosed && installed[lease.id] == lease
    }

    public mutating func removeProvider(_ lease: ProviderLease, expectedRevision: UInt64) throws {
        try requireRevision(expectedRevision)
        guard isCurrent(lease), let dependent = providerMachines[lease.id] else { throw Failure.staleLease }
        var staged = machines
        try Self.setProvider(lease.id, available: false, dependent: dependent, machines: &staged)
        machines = staged
        installed.removeValue(forKey: lease.id)
        revision += 1
    }

    private static func setProvider(_ id: UInt16, available: Bool, dependent: [UInt16],
                                    machines: inout [UInt16: GameplayRules]) throws {
        for machine in dependent {
            guard var rules = machines[machine] else { throw Failure.unknownProvider(id) }
            do { try rules.setProvider(id, available: available) }
            catch let failure as GameplayRules.Failure {
                throw Failure.invalidRules(machine: machine, reason: failure)
            }
            machines[machine] = rules
        }
    }

    /// Stage ordered input against a private copy. One rejected transition
    /// discards the whole batch, leaving every committed state unchanged.
    public func prepare(_ inputs: [Input], expectedRevision: UInt64) throws -> Plan {
        try requireRevision(expectedRevision)
        guard (1...64).contains(inputs.count) else { throw Failure.limit }
        var staged = machines
        var directives: [Directive] = []
        directives.reserveCapacity(inputs.count)
        for (index, input) in inputs.enumerated() {
            guard var rules = staged[input.machine] else {
                throw Failure.unknownMachine(index: index, id: input.machine)
            }
            let prior = rules.state
            let actionID: UInt16
            do { actionID = try rules.advance(input: input.value) }
            catch let failure as GameplayRules.Failure {
                throw Failure.inputRejected(index: index, machine: input.machine, reason: failure)
            }
            guard let action = actions[actionID] else {
                throw Failure.invalidActionReference(machine: input.machine, rule: index)
            }
            let lease = action.provider.flatMap { installed[$0] }
            if let provider = action.provider, lease == nil {
                throw Failure.inputRejected(index: index, machine: input.machine, reason: .providerUnavailable(provider))
            }
            directives.append(.init(machine: input.machine, input: input.value,
                                    previousState: prior, resultingState: rules.state,
                                    action: actionID, providerLease: lease))
            staged[input.machine] = rules
        }
        return .init(baseRevision: revision, directives: directives, owner: owner, candidate: staged)
    }

    @discardableResult
    public mutating func commit(_ plan: Plan) throws -> [Directive] {
        try requireRevision(plan.baseRevision)
        guard owner == plan.owner else { throw Failure.wrongOwner }
        machines = plan.candidate
        revision += 1
        return plan.directives
    }

    @discardableResult
    public mutating func advance(_ inputs: [Input], expectedRevision: UInt64) throws -> [Directive] {
        let plan = try prepare(inputs, expectedRevision: expectedRevision)
        return try commit(plan)
    }

    /// Fixed-byte state checkpoint. The consumer must authenticate this
    /// payload and bind its nonzero definition revision to the exact authored
    /// recipe before using it. Providers and directives are never serialized.
    public func checkpoint(definitionRevision: UInt64) throws -> Data {
        guard !isClosed else { throw Failure.closed }
        guard definitionRevision > 0, revision < UInt64.max - 1 else { throw Failure.invalidCheckpoint }
        var result = Data("AEGGCP01".utf8)
        for value in [definitionRevision, revision] {
            withUnsafeBytes(of: value.bigEndian) { result.append(contentsOf: $0) }
        }
        withUnsafeBytes(of: UInt16(machines.count).bigEndian) { result.append(contentsOf: $0) }
        for entry in states() {
            withUnsafeBytes(of: entry.machine.bigEndian) { result.append(contentsOf: $0) }
            withUnsafeBytes(of: entry.state.bigEndian) { result.append(contentsOf: $0) }
        }
        return result
    }

    /// Restore into a fresh, already validated definition before installing
    /// any providers. A successful restore advances revision, so even plans
    /// prepared before restoring revision zero cannot commit.
    /// No effects, actions or provider leases are recreated or dispatched.
    public mutating func restoreCheckpoint(_ data: Data, definitionRevision: UInt64) throws {
        try requireRevision(0)
        guard installed.isEmpty, definitionRevision > 0,
              (30...154).contains(data.count) else { throw Failure.invalidCheckpoint }
        let bytes = Array(data)
        func number(_ offset: Int, _ width: Int) -> UInt64 {
            bytes[offset..<offset + width].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        guard bytes.prefix(8).elementsEqual("AEGGCP01".utf8) else { throw Failure.invalidCheckpoint }
        guard number(8, 8) == definitionRevision else { throw Failure.checkpointDefinitionMismatch }
        let previousRevision = number(16, 8)
        let count = Int(number(24, 2))
        guard (1...32).contains(count), data.count == 26 + count * 4,
              previousRevision < UInt64.max - 1 else { throw Failure.invalidCheckpoint }
        guard count == machines.count else { throw Failure.checkpointDefinitionMismatch }
        var candidate = machines
        var lastID: UInt16 = 0
        for index in 0..<count {
            let offset = 26 + index * 4
            let id = UInt16(number(offset, 2)), state = UInt16(number(offset + 2, 2))
            guard id > lastID else { throw Failure.invalidCheckpoint }
            guard var rules = candidate[id] else { throw Failure.checkpointDefinitionMismatch }
            do { try rules.restoreCheckpointState(state) }
            catch { throw Failure.checkpointDefinitionMismatch }
            candidate[id] = rules
            lastID = id
        }
        machines = candidate
        revision = previousRevision + 1
    }

    /// Stop the owner permanently, releasing its rules and leases.
    /// Prior values or plans retained by the caller are not mutated.
    public mutating func close() {
        isClosed = true
        installed.removeAll()
        machines.removeAll()
        actions.removeAll()
        providerMachines.removeAll()
    }
}
