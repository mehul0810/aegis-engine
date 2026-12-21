import AegisCore
import Foundation

/// One serialized game owner per private checkpoint directory. Keep this writer
/// and its scheduler alive until the last handle reports an outcome. Do not use
/// the store directly or create another writer while work is outstanding.
public final class CheckpointWriter {
    public enum Failure: Error { case busy }
    public static let minimumReservation = 1_048_576
    private let store: CheckpointStore
    private let jobs: EngineJobSystem
    private let estimatedMemoryBytes: Int
    private let validate: @Sendable (Data) throws -> Void
    private var last: EngineJobHandle<Void>?

    /// Include the validator's captures and temporary allocations in the estimate.
    /// Validation runs on a worker for both the new and the prior payload.
    public init(store: CheckpointStore, jobs: EngineJobSystem,
                estimatedMemoryBytes: Int, validate: @escaping @Sendable (Data) throws -> Void) throws {
        guard estimatedMemoryBytes >= Self.minimumReservation else {
            throw EngineJobSystemError.invalidMemoryEstimate
        }
        self.store = store
        self.jobs = jobs
        self.estimatedMemoryBytes = estimatedMemoryBytes
        self.validate = validate
    }

    /// Copies at most 64 KiB. Never waits for storage or queues a second save.
    /// Retain the handle and check its outcome before acknowledging the save.
    public func submit(_ payload: Data) throws -> EngineJobHandle<Void> {
        guard last == nil || last?.outcome != nil else { throw Failure.busy }
        guard (1...CheckpointStore.maximumPayload).contains(payload.count) else {
            throw CheckpointStore.Failure.invalid
        }
        let snapshot = payload.withUnsafeBytes { Data($0) }
        let handle = try jobs.submitPublication(estimatedMemoryBytes: estimatedMemoryBytes) { [store, validate] in
            try store.save(snapshot, validate: validate, beforePublish: { try Task.checkCancellation() })
        }
        last = handle
        return handle
    }
}
