/// Owns one runtime resource and guards synchronous startup and teardown.
/// Use from one executor. The caller owns thread confinement and resource-specific cleanup.
public final class RuntimeSession<Resource: AnyObject> {
    public enum Phase: Equatable, Sendable {
        case idle, starting, running, stopping
    }

    public enum StartError: Error, Equatable, Sendable {
        case busy(Phase)
    }

    private var state: State = .idle

    private enum State {
        case idle, starting, running(Resource), stopping
    }

    public init() {}

    public var phase: Phase {
        switch state {
        case .idle: .idle
        case .starting: .starting
        case .running: .running
        case .stopping: .stopping
        }
    }

    public var resource: Resource? {
        if case let .running(resource) = state { return resource }
        return nil
    }

    /// Retains the resource only after setup succeeds. A throwing factory must roll back
    /// any side effects it created before returning a resource.
    @discardableResult
    public func start(_ makeResource: () throws -> Resource) throws -> Resource {
        guard case .idle = state else { throw StartError.busy(phase) }
        state = .starting
        do {
            let resource = try makeResource()
            state = .running(resource)
            return resource
        } catch {
            state = .idle
            throw error
        }
    }

    /// Makes the resource unavailable before calling teardown. Repeated or reentrant
    /// stops have no effect. The session relinquishes ownership when this call returns.
    public func stop(_ tearDown: (Resource) -> Void = { _ in }) {
        guard case let .running(resource) = state else { return }
        state = .stopping
        tearDown(resource)
        state = .idle
    }
}
