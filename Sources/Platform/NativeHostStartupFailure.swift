import AegisCore

/// A startup error delivered by a native host after its partially created session is cleaned up.
/// Apps choose whether to present it, retry with different settings, or terminate.
public struct NativeHostStartupFailure: Error {
    public enum Stage: String, Encodable, Equatable, Sendable {
        case configuration
        case subsystemStartup
        case rendererCreation
        case resourceRegistration
        case hostSetup
    }

    public let stage: Stage
    public let underlyingError: any Error

    /// A bounded, redacted record suitable for local diagnostics.
    ///
    /// Only a typed subsystem-start failure contributes its rollback receipt, and only
    /// for the matching stage. The underlying error is never serialized. This receipt
    /// does not establish that asynchronous cleanup completed or that a retry succeeded.
    public var receipt: NativeHostStartupReceipt {
        let subsystemReceipt: EngineSubsystemStartupReceipt?
        if stage == .subsystemStartup, let failure = underlyingError as? EngineSubsystemStartFailure {
            subsystemReceipt = failure.receipt
        } else {
            subsystemReceipt = nil
        }
        return NativeHostStartupReceipt(stage: stage, subsystemStartup: subsystemReceipt)
    }

    public init(stage: Stage, underlyingError: any Error) {
        self.stage = stage
        self.underlyingError = underlyingError
    }
}

/// A small, redacted summary of a native host startup failure.
///
/// It contains only the failure stage and, for a matching subsystem-start failure,
/// the subsystem runtime's bounded synchronous rollback receipt. It excludes error
/// descriptions, paths, and stack traces. Subsystem identifiers are included verbatim
/// and must be public-safe, as required by `EngineSubsystemStartupReceipt`.
public struct NativeHostStartupReceipt: Encodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let stage: NativeHostStartupFailure.Stage
    public let subsystemStartup: EngineSubsystemStartupReceipt?

    fileprivate init(stage: NativeHostStartupFailure.Stage,
                     subsystemStartup: EngineSubsystemStartupReceipt?) {
        schemaVersion = 1
        self.stage = stage
        self.subsystemStartup = subsystemStartup
    }
}

func retainNativeHostResource<Resource: AnyObject>(
    _ resource: Resource,
    in runtime: EngineRuntime
) throws -> EngineResourceHandle<Resource> {
    do {
        return try runtime.retainResource(resource)
    } catch {
        throw NativeHostStartupFailure(stage: .resourceRegistration, underlyingError: error)
    }
}
