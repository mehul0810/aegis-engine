import AegisCore
import Foundation

/// One serialized game owner per private checkpoint directory. Keep this writer
/// and its scheduler alive until the last handle reports an outcome. Do not use
/// the store directly or create another writer while work is outstanding.
public final class CheckpointWriter {
    public enum Failure: Error { case busy }
    public static let minimumReservation = 1_048_576
    private let publication: CheckpointPublication
    private let validate: @Sendable (Data) throws -> Void

    /// Include the validator's captures and temporary allocations in the estimate.
    /// Validation runs on a worker for both the new and the prior payload.
    public init(store: CheckpointStore, jobs: EngineJobSystem,
                estimatedMemoryBytes: Int, validate: @escaping @Sendable (Data) throws -> Void) throws {
        publication = try CheckpointPublication(store: store, jobs: jobs,
            estimatedMemoryBytes: estimatedMemoryBytes, minimum: Self.minimumReservation)
        self.validate = validate
    }

    /// Admit through the runtime's existing job budget and shutdown boundary.
    public init(store: CheckpointStore, runtime: EngineRuntime,
                estimatedMemoryBytes: Int, validate: @escaping @Sendable (Data) throws -> Void) throws {
        publication = try CheckpointPublication(store: store, jobs: runtime,
            estimatedMemoryBytes: estimatedMemoryBytes, minimum: Self.minimumReservation)
        self.validate = validate
    }

    /// Copies at most 64 KiB. Never waits for storage or queues a second save.
    /// Retain the handle and check its outcome before acknowledging the save.
    public func submit(_ payload: Data) throws -> EngineJobHandle<Void> {
        try publication.submit {
            guard (1...CheckpointStore.maximumPayload).contains(payload.count) else {
                throw CheckpointStore.Failure.invalid
            }
            let snapshot = payload.withUnsafeBytes { Data($0) }
            return { [validate] store in
                try store.save(snapshot, validate: validate, beforePublish: { try Task.checkCancellation() })
            }
        }
    }

    /// Submit a versioned replacement against an exact loaded snapshot. The
    /// writer's current validator checks the new payload; the caller supplies
    /// the old-schema validator. Admission, cancellation, and stale comparison
    /// run under the same existing one-operation scheduler. A successful handle
    /// means publication committed; reload with loadSnapshot to acknowledge the
    /// new generation on the serialized storage owner.
    public func submitReplacement(_ payload: Data, replacing expected: CheckpointStore.Snapshot?,
                                  validatePrevious: @escaping @Sendable (Data) throws -> Void)
        throws -> EngineJobHandle<Void> {
        try publication.submit {
            guard (1...CheckpointStore.maximumPayload).contains(payload.count) else {
                throw CheckpointStore.Failure.invalid
            }
            let snapshot = payload.withUnsafeBytes { Data($0) }
            return { [validate] store in
                _ = try store.replace(snapshot, replacing: expected, validatePrevious: validatePrevious,
                                  validateReplacement: validate, beforePublish: { try Task.checkCancellation() })
            }
        }
    }
}

/// Shared admission for raw and regional saves. Build the snapshot only after
/// checking the previous operation, without exposing a generic writer to games.
final class CheckpointPublication {
    private let store: CheckpointStore
    private let jobs: any EnginePublicationScheduler
    private let estimatedMemoryBytes: Int
    private var last: EngineJobHandle<Void>?

    init(store: CheckpointStore, jobs: any EnginePublicationScheduler, estimatedMemoryBytes: Int, minimum: Int) throws {
        guard estimatedMemoryBytes >= minimum else { throw EngineJobSystemError.invalidMemoryEstimate }
        self.store = store
        self.jobs = jobs
        self.estimatedMemoryBytes = estimatedMemoryBytes
    }

    func submit(_ prepare: () throws -> @Sendable (CheckpointStore) throws -> Void) throws -> EngineJobHandle<Void> {
        guard last == nil || last?.outcome != nil else { throw CheckpointWriter.Failure.busy }
        let operation = try prepare()
        let handle = try jobs.submitPublication(estimatedMemoryBytes: estimatedMemoryBytes) { [store] in
            try operation(store)
        }
        last = handle
        return handle
    }
}
