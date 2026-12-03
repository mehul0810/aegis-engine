import Foundation

/// Configuration shared by one running engine session.
///
/// Each game selects its fixed-step policy and bound on resources registered with the session.
/// Fixed-step accumulators remain value-owned by their systems; the runtime gates advancement
/// against the session state. The resource count is an ownership bound, not a byte-level budget.
public struct EngineConfiguration: Equatable, Sendable {
    public static let maximumResourceLimit = 65_536
    public static let maximumStepsPerAdvance = 256

    public let fixedStepClock: FixedStepClock.Configuration
    public let maximumOwnedResources: Int

    public init?(fixedStepClock: FixedStepClock.Configuration = .default60Hz,
                 maximumOwnedResources: Int) {
        guard (1...Self.maximumResourceLimit).contains(maximumOwnedResources),
              fixedStepClock.maximumStepsPerAdvance <= Self.maximumStepsPerAdvance
        else { return nil }
        self.fixedStepClock = fixedStepClock
        self.maximumOwnedResources = maximumOwnedResources
    }

    /// Configuration for the bounded native street laboratory, not a game-wide default.
    public static let nativeLab = EngineConfiguration(maximumOwnedResources: 64)!
}

public enum EngineRuntimeState: String, Equatable, Sendable {
    case created
    case starting
    case running
    case stopped
}

public enum EngineRuntimeOperation: String, Equatable, Sendable {
    case start
    case advanceClock
    case resetClock
    case retainResource
}

public enum EngineRuntimeError: Error, Equatable, Sendable {
    case invalidState(operation: EngineRuntimeOperation, currentState: EngineRuntimeState)
    case clockConfigurationMismatch
    case ownedResourceLimitReached(limit: Int)
    case resourceIdentifierExhausted
}

public struct EngineRuntimeShutdownReport: Equatable, Sendable {
    public let releasedResourceCount: Int

    fileprivate init(releasedResourceCount: Int) {
        self.releasedResourceCount = releasedResourceCount
    }
}

/// Owns one session's lifecycle, fixed-step policy and registered strong references.
///
/// Clock accumulators remain value-owned by their systems, so copying a simulation copies its
/// timing state too. Runtime-gated clock updates and the resource registry are synchronized.
/// Resources returned by a handle retain their own thread-safety requirements. Shutdown releases
/// every registered reference and is idempotent; create a new runtime to start another session.
public final class EngineRuntime: @unchecked Sendable {
    public let configuration: EngineConfiguration

    private let lock = NSLock()
    private let lifecycleLock = NSRecursiveLock()
    private let subsystemRuntime: EngineSubsystemRuntime?
    private var runtimeState = EngineRuntimeState.created
    private var nextResourceIdentifier: UInt64 = 1
    private var resources: [UInt64: AnyObject] = [:]

    public init(configuration: EngineConfiguration) {
        self.configuration = configuration
        subsystemRuntime = nil
    }

    /// Creates a session that owns a bounded dependency-ordered subsystem graph.
    ///
    /// Hooks run synchronously on the executor calling `start` or `shutdown`. A hook may retain
    /// resources while the runtime is `.starting`, but must not call lifecycle methods recursively.
    public init(configuration: EngineConfiguration, subsystems: [EngineSubsystem]) throws {
        self.configuration = configuration
        subsystemRuntime = subsystems.isEmpty ? nil : try EngineSubsystemRuntime(subsystems)
    }

    public var state: EngineRuntimeState {
        synchronized { runtimeState }
    }

    public var ownedResourceCount: Int {
        synchronized { resources.count }
    }

    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        try synchronized {
            guard runtimeState == .created else {
                throw EngineRuntimeError.invalidState(operation: .start, currentState: runtimeState)
            }
            runtimeState = .starting
        }

        do {
            try subsystemRuntime?.start()
        } catch {
            let releasedResources = synchronized { () -> [AnyObject] in
                runtimeState = .created
                let values = Array(resources.values)
                resources.removeAll(keepingCapacity: false)
                return values
            }
            withExtendedLifetime(releasedResources) {}
            throw error
        }

        synchronized { runtimeState = .running }
    }

    /// Advances a value-owned clock using this session's fixed-step policy.
    public func advance(clock: inout FixedStepClock, elapsedSeconds: Double) throws -> FixedStepClock.Advance {
        try synchronized {
            guard runtimeState == .running else {
                throw EngineRuntimeError.invalidState(operation: .advanceClock, currentState: runtimeState)
            }
            guard clock.configuration == configuration.fixedStepClock else {
                throw EngineRuntimeError.clockConfigurationMismatch
            }
            return clock.advance(elapsedSeconds: elapsedSeconds)
        }
    }

    /// Clears a value-owned clock's fractional time while the session is running.
    public func resetClock(_ clock: inout FixedStepClock) throws {
        try synchronized {
            guard runtimeState == .running else {
                throw EngineRuntimeError.invalidState(operation: .resetClock, currentState: runtimeState)
            }
            guard clock.configuration == configuration.fixedStepClock else {
                throw EngineRuntimeError.clockConfigurationMismatch
            }
            clock.reset()
        }
    }

    /// Registers a resource that remains strongly owned until its handle or the runtime releases it.
    public func retainResource<Resource: AnyObject>(_ resource: Resource) throws -> EngineResourceHandle<Resource> {
        let identifier = try synchronized { () throws -> UInt64 in
            guard runtimeState == .starting || runtimeState == .running else {
                throw EngineRuntimeError.invalidState(operation: .retainResource, currentState: runtimeState)
            }
            guard resources.count < configuration.maximumOwnedResources else {
                throw EngineRuntimeError.ownedResourceLimitReached(limit: configuration.maximumOwnedResources)
            }
            guard nextResourceIdentifier < UInt64.max else {
                throw EngineRuntimeError.resourceIdentifierExhausted
            }
            let identifier = nextResourceIdentifier
            nextResourceIdentifier += 1
            resources[identifier] = resource
            return identifier
        }
        return EngineResourceHandle(runtime: self, identifier: identifier)
    }

    /// Releases all registered resources. A runtime cannot be restarted after shutdown.
    @discardableResult
    public func shutdown() -> EngineRuntimeShutdownReport {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let shouldShutdown = synchronized { () -> Bool in
            guard runtimeState != .stopped, runtimeState != .starting else { return false }
            runtimeState = .stopped
            return true
        }
        guard shouldShutdown else {
            return EngineRuntimeShutdownReport(releasedResourceCount: 0)
        }

        subsystemRuntime?.shutdown()
        let releasedResources: [AnyObject] = synchronized {
            let values = Array(resources.values)
            resources.removeAll(keepingCapacity: false)
            return values
        }
        let report = EngineRuntimeShutdownReport(releasedResourceCount: releasedResources.count)
        withExtendedLifetime(releasedResources) {}
        return report
    }

    fileprivate func resource(for identifier: UInt64) -> AnyObject? {
        synchronized { resources[identifier] }
    }

    fileprivate func releaseResource(_ identifier: UInt64) {
        let releasedResource: AnyObject? = synchronized {
            resources.removeValue(forKey: identifier)
        }
        withExtendedLifetime(releasedResource) {}
    }

    deinit {
        _ = shutdown()
    }

    private func synchronized<Value>(_ operation: () throws -> Value) rethrows -> Value {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
}

/// A weak lookup into the runtime's bounded resource registry.
///
/// The handle does not keep the runtime alive. Releasing it removes the runtime's strong
/// reference; reading `resource` after release or shutdown returns `nil`.
public final class EngineResourceHandle<Resource: AnyObject> {
    private weak var runtime: EngineRuntime?
    private let identifier: UInt64

    fileprivate init(runtime: EngineRuntime, identifier: UInt64) {
        self.runtime = runtime
        self.identifier = identifier
    }

    public var resource: Resource? {
        runtime?.resource(for: identifier) as? Resource
    }

    public func release() {
        runtime?.releaseResource(identifier)
        runtime = nil
    }

    deinit {
        release()
    }
}
