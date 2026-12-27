import Dispatch
import Metal
import os

// One encoding executor owns a slot until the aggregate completion hands
// it back under the scheduler lock. Callbacks never mutate the resources.
fileprivate final class FrameStorage: @unchecked Sendable {
    // Keep the scheduler available to callers deploying before macOS 26.
    var allocators: [AnyObject] = []
    var depth: [any MTLBuffer] = []
    var color: [any MTLBuffer] = []
}

/// Encode on one serial executor. Each active frame owns an exclusive slot.
/// Admission never waits for the GPU. A failed submission retires this scheduler.
public final class Metal4FrameScheduler {
    public enum Failure: Error { case invalid, busy, retired, unavailable }
    private let state = OSAllocatedUnfairLock(initialState: (active: 0, failed: false, stopped: false, free: [FrameStorage]()))
    public struct Status: Sendable, Equatable {
        public let accepting: Bool
        public let failed: Bool
        public let inFlight: Int
        public let cachedSlots: Int
        public var isDrained: Bool { !accepting && inFlight == 0 }
    }
    private let queue: AnyObject
    private let limit: Int
    public var failed: Bool { state.withLock { $0.failed } }
    public var inFlight: Int { state.withLock { $0.active } }
    public var status: Status {
        state.withLock {
            Status(accepting: !$0.failed && !$0.stopped, failed: $0.failed,
                   inFlight: $0.active, cachedSlots: $0.free.count)
        }
    }

    /// Permanently stop new frames and discard idle storage. Active slots
    /// remain owned by completion callbacks until their submitted work ends.
    /// Inspect status.isDrained before replacing the scheduler's backend.
    public func stopAdmission() {
        state.withLock {
            $0.stopped = true
            $0.free.removeAll()
        }
    }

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
        let slot = try state.withLock {
            guard !$0.failed && !$0.stopped else { throw Failure.retired }
            guard $0.active < limit else { throw Failure.busy }
            $0.active += 1
            return $0.free.popLast() ?? FrameStorage()
        }
        let state = state
        return Metal4Frame(queue: queue, slot: slot, retire: {
            state.withLock { $0.failed = true; $0.free.removeAll() }
        }) { success in
            state.withLock {
                $0.active -= 1
                if success && !$0.failed && !$0.stopped { $0.free.append(slot) }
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
    private let slot: FrameStorage
    private var encoding = false
    private var allocatorCount = 0
    private var depthCount = 0
    private var colorCount = 0
    package private(set) var reusedAllocators = 0
    package private(set) var reusedConstants = 0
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
    fileprivate init(queue: any MTL4CommandQueue, slot: FrameStorage, retire: @escaping @Sendable () -> Void, release: @escaping @Sendable (Bool) -> Void) {
        self.queue = queue
        device = queue.device
        self.slot = slot
        completion = Completion(retire, release)
    }

    deinit { if !closed { completion.end(true) } }

    @available(macOS 26.0, *)
    public func scenePass() throws -> SerialMetal4ScenePass {
        guard !closed, let queue = queue as? any MTL4CommandQueue else { throw Failure.invalid }
        return SerialMetal4ScenePass(queue: queue, frame: self)
    }

    /// Pair every successful checkout with endPass, even on an encoding
    /// error. Reject stale pass references before touching recycled storage.
    @available(macOS 26.0, *)
    func beginPass(device: any MTLDevice) throws -> any MTL4CommandAllocator {
        guard !closed, !encoding, prepared == nil, self.device === device,
              count < 16, allocatorCount < 16 else { throw Failure.invalid }
        let allocator: any MTL4CommandAllocator
        if allocatorCount < slot.allocators.count {
            guard let existing = slot.allocators[allocatorCount] as? any MTL4CommandAllocator
            else { throw Failure.invalid }
            existing.reset()
            allocator = existing
            reusedAllocators += 1
        } else {
            guard let fresh = device.makeCommandAllocator() else { throw Failure.unavailable }
            allocator = fresh
            slot.allocators.append(fresh)
        }
        allocatorCount += 1
        encoding = true
        return allocator
    }

    func endPass() { encoding = false }

    // Cache the ordinary pair of depth passes and pair of HDR passes.
    // Additional passes can still render with transient storage.
    func constants(color: Bool) -> (any MTLBuffer)? {
        guard encoding else { return nil }
        let index = color ? colorCount : depthCount
        if color { colorCount += 1 } else { depthCount += 1 }
        let buffers = color ? slot.color : slot.depth
        if index < buffers.count {
            reusedConstants += 1
            return buffers[index]
        }
        guard let buffer = device.makeBuffer(length: (color ? 16 : 8) << 20, options: .storageModeShared)
        else { return nil }
        if index < 2 {
            if color { slot.color.append(buffer) } else { slot.depth.append(buffer) }
        }
        return buffer
    }

    /// Call before encoding a dependent ordinary Metal producer or final output.
    public func prepare(_ command: any MTLCommandBuffer) throws {
        guard !closed, !encoding, prepared == nil, command.device === device, command.retainedReferences,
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
        private var resources: [AnyObject]
        init(_ resources: [AnyObject]) { self.resources = resources }

        // The queue's one terminal feedback handler has exclusive ownership.
        func releaseAfterFeedback() { resources.removeAll() }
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

    /// A single Metal 4 command owns the complete graph. It uses the initial
    /// completion reference, with no legacy tail, events or intermediate work.
    @available(macOS 26.0, *)
    func finishGraph(_ command: any MTL4CommandBuffer, resources: [AnyObject],
                     feedback: Metal4SnapshotGraph.Feedback) throws {
        guard !closed, encoding, allocatorCount == 1, count == 0, prepared == nil,
              command.device === device, let queue = queue as? any MTL4CommandQueue else {
            throw Failure.invalid
        }
        let hold = Hold(resources + [queue, command])
        let options = MTL4CommitOptions()
        closed = true
        options.addFeedbackHandler { [completion] result in
            let ok = feedback.record(succeeded: result.error == nil,
                                     milliseconds: (result.gpuEndTime - result.gpuStartTime) * 1000)
            hold.releaseAfterFeedback()
            completion.end(ok)
        }
        queue.commit([command], options: options)
    }

    /// Wait only for retirement. The receipt reads the device verdict
    /// separately and never retains the slot, constants or release callback.
    func graphWaiter() -> (DispatchTime) -> Bool {
        let group = completion.group
        return { group.wait(timeout: $0) == .success }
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
