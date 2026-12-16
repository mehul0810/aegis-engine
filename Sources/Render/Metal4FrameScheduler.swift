import Dispatch
import Metal
import os

/// Encode on one serial executor. Each frame owns its transient storage.
/// Admission never waits for the GPU. A failed submission retires this scheduler.
public final class Metal4FrameScheduler {
    public enum Failure: Error { case invalid, busy, retired, unavailable }
    private let state = OSAllocatedUnfairLock(initialState: (active: 0, failed: false))
    private let queue: AnyObject
    private let limit: Int
    public var failed: Bool { state.withLock { $0.failed } }
    public var inFlight: Int { state.withLock { $0.active } }

    @available(macOS 26.0, *)
    public init(device: any MTLDevice, maximumFrames: Int = 2) throws {
        guard (1...2).contains(maximumFrames) else { throw Failure.invalid }
        guard device.supportsFamily(.metal4), let queue = device.makeMTL4CommandQueue()
        else { throw Failure.unavailable }
        self.queue = queue
        limit = maximumFrames
    }

    @available(macOS 26.0, *)
    public func begin() throws -> Metal4Frame {
        guard let queue = queue as? any MTL4CommandQueue else { throw Failure.unavailable }
        let limit = limit
        try state.withLock {
            guard !$0.failed else { throw Failure.retired }
            guard $0.active < limit else { throw Failure.busy }
            $0.active += 1
        }
        let state = state
        return Metal4Frame(queue: queue, retire: { state.withLock { $0.failed = true } }) { success in
            state.withLock {
                $0.active -= 1
                if !success { $0.failed = true }
            }
        }
    }
}

/// Each edge gets its own event. Failure can unblock a dependent command
/// without advancing an unrelated producer's signal. Discard failed frames.
public final class Metal4Frame {
    private typealias Failure = Metal4FrameScheduler.Failure
    private let queue: AnyObject
    private let device: any MTLDevice
    private var last: (any MTLSharedEvent)?
    private var prepared: (any MTLCommandBuffer)?
    private var closed = false
    private var count = 0
    private let completion: Completion

    private final class Completion: @unchecked Sendable {
        let group = DispatchGroup()
        let success = OSAllocatedUnfairLock(initialState: true)
        let retire: @Sendable () -> Void
        let release: @Sendable (Bool) -> Void
        private let remaining = OSAllocatedUnfairLock(initialState: 1)
        init(_ retire: @escaping @Sendable () -> Void, _ release: @escaping @Sendable (Bool) -> Void) {
            self.retire = retire
            self.release = release
            group.enter()
        }
        func add() { remaining.withLock { $0 += 1 } }
        func end(_ ok: Bool) {
            if !ok { retire(); success.withLock { $0 = false } }
            if remaining.withLock({ $0 -= 1; return $0 == 0 }) {
                release(success.withLock { $0 })
                group.leave()
            }
        }
    }

    @available(macOS 26.0, *)
    fileprivate init(queue: any MTL4CommandQueue, retire: @escaping @Sendable () -> Void, release: @escaping @Sendable (Bool) -> Void) {
        self.queue = queue
        device = queue.device
        completion = Completion(retire, release)
    }

    deinit { if !closed { completion.end(true) } }

    @available(macOS 26.0, *)
    public func scenePass() throws -> SerialMetal4ScenePass {
        guard !closed, let queue = queue as? any MTL4CommandQueue else { throw Failure.invalid }
        return SerialMetal4ScenePass(queue: queue, frame: self)
    }

    /// Call before encoding a dependent ordinary Metal producer or final output.
    public func prepare(_ command: any MTLCommandBuffer) throws {
        guard !closed, prepared == nil, command.device === device, command.retainedReferences,
              command.status == .notEnqueued else { throw Failure.invalid }
        if let last { command.encodeWaitForEvent(last, value: 1) }
        prepared = command
    }

    public func submit(_ producer: any MTLCommandBuffer) throws {
        guard prepared === producer, producer.status == .notEnqueued else { throw Failure.invalid }
        let event = try next()
        prepared = nil
        producer.encodeSignalEvent(event, value: 1)
        producer.addCompletedHandler { [completion] command in
            let ok = command.status == .completed
            if !ok { completion.retire(); event.signaledValue = 1 }
            completion.end(ok)
        }
        producer.commit()
    }

    private func next() throws -> any MTLSharedEvent {
        guard !closed, count < 16 else { throw Failure.invalid }
        guard let event = device.makeSharedEvent() else { throw Failure.unavailable }
        count += 1
        completion.add()
        last = event
        return event
    }

    private final class Hold: @unchecked Sendable {
        let resources: [AnyObject]
        init(_ resources: [AnyObject]) { self.resources = resources }
    }

    @available(macOS 26.0, *)
    func submit(_ command: any MTL4CommandBuffer, resources: [AnyObject]) throws {
        guard prepared == nil, command.device === device, let queue = queue as? any MTL4CommandQueue
        else { throw Failure.invalid }
        let prior = last
        let event = try next()
        let hold = Hold(resources + [queue, command, event] + [prior].compactMap { $0 })
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { [completion] feedback in
            withExtendedLifetime(hold) { completion.end(feedback.error == nil) }
        }
        if let prior { queue.waitForEvent(prior, value: 1) }
        queue.commit([command], options: options)
        queue.signalEvent(event, value: 1)
    }

    // An encoder can abandon the final command before commit. Return its slot
    // once the command releases its handler and earlier submissions have drained.
    private final class Output: @unchecked Sendable {
        private var completion: Completion?
        init(_ completion: Completion) { self.completion = completion }
        func complete(_ ok: Bool) {
            completion?.end(ok)
            completion = nil
        }
        deinit { completion?.end(false) }
    }

    /// Commit the prepared final command. Abandoning it retires this scheduler.
    public func finish(_ output: any MTLCommandBuffer) throws {
        guard prepared === output, output.status == .notEnqueued else { throw Failure.invalid }
        prepared = nil
        closed = true
        let token = Output(completion)
        output.addCompletedHandler { token.complete($0.status == .completed) }
    }

    /// Present only on aggregate success, even when the output command succeeds.
    public func notify(on queue: DispatchQueue, _ handler: @escaping @Sendable (Bool) -> Void) {
        guard closed else {
            queue.async { handler(false) }
            return
        }
        completion.group.notify(queue: queue) { [completion] in
            handler(completion.success.withLock { $0 })
        }
    }

    /// For drained capture and tests only. Interactive submission never waits here.
    public func waitForCompletion(timeout: DispatchTime) -> Bool {
        closed && completion.group.wait(timeout: timeout) == .success && completion.success.withLock { $0 }
    }
}
