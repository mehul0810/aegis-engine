import AegisCore

/// A startup error delivered by a native host after its partially created session is cleaned up.
/// Apps choose whether to present it, retry with different settings, or terminate.
public struct NativeHostStartupFailure: Error {
    public enum Stage: String, Equatable, Sendable {
        case configuration
        case subsystemStartup
        case rendererCreation
        case resourceRegistration
        case hostSetup
    }

    public let stage: Stage
    public let underlyingError: any Error

    public init(stage: Stage, underlyingError: any Error) {
        self.stage = stage
        self.underlyingError = underlyingError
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
