/// Version-one, deterministic (state, input) transitions. The game owns all
/// meanings and interprets returned action IDs. No executable payloads.
public struct GameplayRules: Sendable {
    public struct Rule: Sendable {
        public let from, input, to, action: UInt16
        public let provider: UInt16?
        public init(from: UInt16, input: UInt16, to: UInt16, action: UInt16, provider: UInt16? = nil) {
            self.from = from
            self.input = input
            self.to = to
            self.action = action
            self.provider = provider
        }
    }
    public enum Failure: Error, Equatable {
        case unsupportedVersion, limit, invalidState(Int), duplicateState(Int), invalidStart
        case invalidReference(Int), duplicateTransition(Int), invalidProvider, providerUnavailable(UInt16)
        case unsupportedInput, closed
    }
    private let rules: [Rule]
    private let knownStates: Set<UInt16>
    private var installed: Set<UInt16> = []
    private var closed = false
    public private(set) var state: UInt16
    public var logicalRuleBytes: Int { rules.count * MemoryLayout<Rule>.stride }

    public init(version: Int, states: [UInt16], start: UInt16, rules: [Rule]) throws {
        guard version == 1 else { throw Failure.unsupportedVersion }
        guard (1...128).contains(states.count), (1...256).contains(rules.count) else { throw Failure.limit }
        var known = Set<UInt16>()
        for (i, id) in states.enumerated() {
            guard id > 0 else { throw Failure.invalidState(i) }
            guard known.insert(id).inserted else { throw Failure.duplicateState(i) }
        }
        guard known.contains(start) else { throw Failure.invalidStart }
        var keys = Set<UInt32>()
        var providers = Set<UInt16>()
        for (i, rule) in rules.enumerated() {
            guard known.contains(rule.from), known.contains(rule.to), rule.action > 0,
                  rule.input > 0, rule.provider != 0 else { throw Failure.invalidReference(i) }
            if let id = rule.provider { providers.insert(id) }
            guard providers.count <= 32 else { throw Failure.limit }
            let key = UInt32(rule.from) << 16 | UInt32(rule.input)
            guard keys.insert(key).inserted else { throw Failure.duplicateTransition(i) }
        }
        state = start
        self.rules = rules
        knownStates = known
    }

    public mutating func setProvider(_ id: UInt16, available: Bool) throws {
        guard !closed else { throw Failure.closed }
        guard rules.contains(where: { $0.provider == id }) else { throw Failure.invalidProvider }
        if available { installed.insert(id) } else { installed.remove(id) }
    }

    public mutating func advance(input: UInt16) throws -> UInt16 {
        guard !closed else { throw Failure.closed }
        guard let rule = rules.first(where: { $0.from == state && $0.input == input })
        else { throw Failure.unsupportedInput }
        if let id = rule.provider, !installed.contains(id) { throw Failure.providerUnavailable(id) }
        state = rule.to
        return rule.action
    }

    // Restore state only through the composition's validated checkpoint admission.
    mutating func restoreCheckpointState(_ state: UInt16) throws {
        guard !closed else { throw Failure.closed }
        guard knownStates.contains(state) else { throw Failure.invalidStart }
        self.state = state
    }

    public mutating func close() {
        installed.removeAll()
        closed = true
    }
}
