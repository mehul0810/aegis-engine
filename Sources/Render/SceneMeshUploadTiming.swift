import Dispatch

/// Synchronous CPU time spent setting up registered mesh resources.
/// These values are not GPU execution time or heap residency.
public struct SceneMeshUploadTiming: Encodable, Sendable {
    public internal(set) var geometryBuffersMS: Double = 0
    public internal(set) var texturesMS: Double = 0
    public internal(set) var materialPipelinesMS: Double = 0
}

final class SceneMeshUploadTimer {
    private(set) var result = SceneMeshUploadTiming()

    func measure<Value>(_ stage: WritableKeyPath<SceneMeshUploadTiming, Double>,
                        _ operation: () throws -> Value) rethrows -> Value {
        let start = DispatchTime.now().uptimeNanoseconds
        let value = try operation()
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        result[keyPath: stage] += Double(elapsed) / 1_000_000
        return value
    }
}
