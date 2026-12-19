/// One scalar state observation for a subsystem at a fixed simulation tick.
///
/// The caller owns the meaning of the value. This bounded comparator is suitable for
/// deterministic diagnostics; it is not a game-state serializer or persistent format.
public struct ReplayStateCheckpoint: Codable, Equatable, Sendable {
    public let tick: UInt32
    public let subsystem: String
    public let value: Int64

    public init(tick: UInt32, subsystem: String, value: Int64) {
        self.tick = tick
        self.subsystem = subsystem
        self.value = value
    }
}

public struct ReplayCheckpointDivergence: Encodable, Equatable, Sendable {
    public enum Kind: String, Encodable, Equatable, Sendable {
        case stateChanged
        case missingFromActual
        case unexpectedInActual
    }

    public let tick: UInt32
    public let subsystem: String
    public let kind: Kind

    fileprivate init(tick: UInt32, subsystem: String, kind: Kind) {
        self.tick = tick
        self.subsystem = subsystem
        self.kind = kind
    }
}

public enum ReplayCheckpointComparison: Equatable, Sendable {
    case matched(checkpointCount: Int)
    case diverged(first: ReplayCheckpointDivergence)
}

public enum ReplayCheckpointComparisonError: Error, Equatable, Sendable {
    case tooManyCheckpoints(limit: Int)
    case invalidTick
    case invalidSubsystem
    case duplicate(tick: UInt32, subsystem: String)
    case outOfOrder
}

/// Compares already captured scalar subsystem values without running a game or renderer.
public enum ReplayCheckpointComparator {
    public static let maximumCheckpoints = 8_192

    /// Inputs must be strictly ordered by tick, then ASCII subsystem identifier.
    /// On valid inputs the result is either an exact match or the first divergence in
    /// that order. Raw state values are never copied into the diagnostic result.
    public static func compare(expected: [ReplayStateCheckpoint],
                               actual: [ReplayStateCheckpoint]) throws -> ReplayCheckpointComparison {
        try validate(expected)
        try validate(actual)

        var expectedIndex = 0
        var actualIndex = 0
        while expectedIndex < expected.count && actualIndex < actual.count {
            let lhs = expected[expectedIndex]
            let rhs = actual[actualIndex]
            if lhs.tick == rhs.tick && lhs.subsystem == rhs.subsystem {
                guard lhs.value == rhs.value else {
                    return .diverged(first: ReplayCheckpointDivergence(
                        tick: lhs.tick, subsystem: lhs.subsystem, kind: .stateChanged))
                }
                expectedIndex += 1
                actualIndex += 1
            } else if precedes(lhs, rhs) {
                return .diverged(first: ReplayCheckpointDivergence(
                    tick: lhs.tick, subsystem: lhs.subsystem, kind: .missingFromActual))
            } else {
                return .diverged(first: ReplayCheckpointDivergence(
                    tick: rhs.tick, subsystem: rhs.subsystem, kind: .unexpectedInActual))
            }
        }

        if expectedIndex < expected.count {
            let missing = expected[expectedIndex]
            return .diverged(first: ReplayCheckpointDivergence(
                tick: missing.tick, subsystem: missing.subsystem, kind: .missingFromActual))
        }
        if actualIndex < actual.count {
            let unexpected = actual[actualIndex]
            return .diverged(first: ReplayCheckpointDivergence(
                tick: unexpected.tick, subsystem: unexpected.subsystem, kind: .unexpectedInActual))
        }
        return .matched(checkpointCount: expected.count)
    }

    static func validate(_ checkpoints: [ReplayStateCheckpoint]) throws {
        guard checkpoints.count <= Self.maximumCheckpoints else {
            throw ReplayCheckpointComparisonError.tooManyCheckpoints(limit: Self.maximumCheckpoints)
        }
        var previous: ReplayStateCheckpoint?
        for checkpoint in checkpoints {
            guard checkpoint.tick > 0 else { throw ReplayCheckpointComparisonError.invalidTick }
            guard validSubsystem(checkpoint.subsystem) else {
                throw ReplayCheckpointComparisonError.invalidSubsystem
            }
            if let previous {
                if previous.tick == checkpoint.tick && previous.subsystem == checkpoint.subsystem {
                    throw ReplayCheckpointComparisonError.duplicate(
                        tick: checkpoint.tick, subsystem: checkpoint.subsystem)
                }
                guard precedes(previous, checkpoint) else {
                    throw ReplayCheckpointComparisonError.outOfOrder
                }
            }
            previous = checkpoint
        }
    }

    private static func precedes(_ lhs: ReplayStateCheckpoint, _ rhs: ReplayStateCheckpoint) -> Bool {
        lhs.tick == rhs.tick ? lhs.subsystem < rhs.subsystem : lhs.tick < rhs.tick
    }

    private static func validSubsystem(_ identifier: String) -> Bool {
        let allowedLength = EngineSubsystemRuntime.maximumIdentifierLength
        var length = 0
        for byte in identifier.utf8.prefix(allowedLength + 1) {
            guard (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                    || (byte >= 97 && byte <= 122) || byte == 45 || byte == 46 || byte == 95 else {
                return false
            }
            length += 1
        }
        return (1...allowedLength).contains(length)
    }
}
