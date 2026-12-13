/// One engine subsystem and its synchronous lifecycle hooks.
///
/// Dependencies name other subsystem identifiers and are started first. Hooks run on the
/// caller's executor; subsystems that own platform resources must keep their own thread rules.
public struct EngineSubsystem: Sendable {
    public let identifier: String
    public let dependencies: [String]
    private let startOperation: @Sendable () throws -> Void
    private let stopOperation: @Sendable () -> Void

    public init(identifier: String, dependencies: [String] = [],
                start: @escaping @Sendable () throws -> Void,
                stop: @escaping @Sendable () -> Void) {
        self.identifier = identifier
        self.dependencies = dependencies
        startOperation = start
        stopOperation = stop
    }

    fileprivate func start() throws { try startOperation() }
    fileprivate func stop() { stopOperation() }
}

public enum EngineSubsystemRuntimeState: Equatable, Sendable {
    case created
    case running
    case stopped
}

public enum EngineSubsystemConfigurationError: Error, Equatable, Sendable {
    case invalidCapacity
    case tooManySubsystems(limit: Int)
    case invalidIdentifier(String)
    case duplicateIdentifier(String)
    case duplicateDependency(subsystem: String, dependency: String)
    case unknownDependency(subsystem: String, dependency: String)
    case dependencyCycle([String])
}

public enum EngineSubsystemLifecycleError: Error, Equatable, Sendable {
    case invalidState(operation: Operation, currentState: EngineSubsystemRuntimeState)

    public enum Operation: Equatable, Sendable { case start, shutdown }
}

/// A bounded local record of a failed graph start after all synchronous rollback
/// hooks returned. No error descriptions, paths, game data, or stack traces are
/// copied from the underlying error. Subsystem names are caller-supplied and
/// must themselves be public-safe. This is not a crash or GPU failure receipt.
public struct EngineSubsystemStartupReceipt: Encodable, Equatable, Sendable {
    public enum Outcome: String, Encodable, Sendable { case rollbackHooksReturned }
    public let schemaVersion: Int
    public let failedSubsystem: String
    public let rollbackOrder: [String]
    public let outcome: Outcome

    fileprivate init(subsystemIdentifier: String, rolledBackSubsystems: [String]) {
        schemaVersion = 1
        failedSubsystem = subsystemIdentifier
        rollbackOrder = rolledBackSubsystems
        outcome = .rollbackHooksReturned
    }
}

/// A start failure after the failing subsystem and previously started subsystems were stopped.
public struct EngineSubsystemStartFailure: Error {
    public let subsystemIdentifier: String
    public let underlyingError: any Error
    /// Stop order: the failing subsystem first, then prior subsystems in reverse start order.
    public let rolledBackSubsystems: [String]

    /// Structured, redacted evidence of the hooks that returned. Hooks still
    /// own their resource-specific cleanup and may have incomplete async work.
    public var receipt: EngineSubsystemStartupReceipt {
        EngineSubsystemStartupReceipt(subsystemIdentifier: subsystemIdentifier,
                                      rolledBackSubsystems: rolledBackSubsystems)
    }

    fileprivate init(subsystemIdentifier: String, underlyingError: any Error,
                     rolledBackSubsystems: [String]) {
        self.subsystemIdentifier = subsystemIdentifier
        self.underlyingError = underlyingError
        self.rolledBackSubsystems = rolledBackSubsystems
    }
}

/// Starts a bounded subsystem graph in dependency order and unwinds partial startup safely.
///
/// Use this object from one executor. Independent subsystems preserve their registration order.
/// A failed start calls `stop` on the failing subsystem (which must tolerate partial startup),
/// then unwinds prior subsystems. It returns to `.created`, allowing repair and retry. Successful
/// shutdown is terminal and idempotent. During a hook, a nested start throws and a nested
/// shutdown is ignored. Only the outer transition may change the started stack.
public final class EngineSubsystemRuntime {
    public static let maximumSubsystems = 64
    public static let maximumIdentifierLength = 64

    public private(set) var state: EngineSubsystemRuntimeState = .created

    /// Most recent failed-start receipt, retained across a successful retry and
    /// shutdown. Single-executor access follows the graph's lifecycle contract.
    public private(set) var lastStartFailureReceipt: EngineSubsystemStartupReceipt?

    private let orderedSubsystems: [EngineSubsystem]
    private var startedSubsystems: [EngineSubsystem] = []
    private var transitioning = false

    public init(_ subsystems: [EngineSubsystem]) throws {
        guard !subsystems.isEmpty else { throw EngineSubsystemConfigurationError.invalidCapacity }
        guard subsystems.count <= Self.maximumSubsystems else {
            throw EngineSubsystemConfigurationError.tooManySubsystems(limit: Self.maximumSubsystems)
        }
        orderedSubsystems = try Self.order(subsystems)
    }

    public var startedIdentifiers: [String] { startedSubsystems.map(\.identifier) }

    public func start() throws {
        guard state == .created, !transitioning else {
            throw EngineSubsystemLifecycleError.invalidState(operation: .start, currentState: state)
        }
        transitioning = true
        defer { transitioning = false }
        for subsystem in orderedSubsystems {
            do {
                try subsystem.start()
                startedSubsystems.append(subsystem)
            } catch {
                let failedIdentifier = subsystem.identifier
                subsystem.stop()
                let rolledBack = [failedIdentifier] + stopStartedSubsystems()
                let failure = EngineSubsystemStartFailure(subsystemIdentifier: failedIdentifier,
                                                          underlyingError: error,
                                                          rolledBackSubsystems: rolledBack)
                lastStartFailureReceipt = failure.receipt
                throw failure
            }
        }
        state = .running
    }

    /// Stops every started subsystem in reverse dependency order. Repeated calls are harmless.
    public func shutdown() {
        guard state != .stopped, !transitioning else { return }
        transitioning = true
        defer { transitioning = false }
        _ = stopStartedSubsystems()
        state = .stopped
    }

    @discardableResult
    private func stopStartedSubsystems() -> [String] {
        var stopped: [String] = []
        while let subsystem = startedSubsystems.popLast() {
            subsystem.stop()
            stopped.append(subsystem.identifier)
        }
        return stopped
    }

    private static func order(_ subsystems: [EngineSubsystem]) throws -> [EngineSubsystem] {
        var indices: [String: Int] = [:]
        for (index, subsystem) in subsystems.enumerated() {
            guard validIdentifier(subsystem.identifier) else {
                throw EngineSubsystemConfigurationError.invalidIdentifier(subsystem.identifier)
            }
            guard indices.updateValue(index, forKey: subsystem.identifier) == nil else {
                throw EngineSubsystemConfigurationError.duplicateIdentifier(subsystem.identifier)
            }
        }

        for subsystem in subsystems {
            var seen = Set<String>()
            for dependency in subsystem.dependencies {
                guard seen.insert(dependency).inserted else {
                    throw EngineSubsystemConfigurationError.duplicateDependency(
                        subsystem: subsystem.identifier, dependency: dependency)
                }
                guard indices[dependency] != nil else {
                    throw EngineSubsystemConfigurationError.unknownDependency(
                        subsystem: subsystem.identifier, dependency: dependency)
                }
            }
        }

        var emitted = Set<String>()
        var ordered: [EngineSubsystem] = []
        ordered.reserveCapacity(subsystems.count)
        while ordered.count < subsystems.count {
            guard let next = subsystems.first(where: {
                !emitted.contains($0.identifier) && $0.dependencies.allSatisfy(emitted.contains)
            }) else {
                throw EngineSubsystemConfigurationError.dependencyCycle(
                    subsystems.map(\.identifier).filter { !emitted.contains($0) }.sorted())
            }
            emitted.insert(next.identifier)
            ordered.append(next)
        }
        return ordered
    }

    private static func validIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maximumIdentifierLength else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}
