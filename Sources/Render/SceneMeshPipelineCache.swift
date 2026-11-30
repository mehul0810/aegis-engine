import Metal

/// Counts registered mesh pipeline requests and calls to Metal's creation API.
public struct SceneMeshPipelineStatistics: Equatable, Sendable {
    public internal(set) var requests = 0
    public internal(set) var creations = 0
}

/// Setup-only cache for one renderer. Registered mesh pipelines use the same
/// attachment formats and fixed-function state, so the shader pair identifies a variant.
struct SceneMeshPipelineCache {
    private struct Key: Hashable {
        let vertex: String
        let fragment: String
    }

    private let share: Bool
    private var states: [Key: any MTLRenderPipelineState] = [:]
    private(set) var statistics = SceneMeshPipelineStatistics()

    init(share: Bool) {
        self.share = share
    }

    mutating func pipeline(vertex: String, fragment: String,
                           create: () throws -> any MTLRenderPipelineState) rethrows -> any MTLRenderPipelineState {
        statistics.requests += 1
        let key = share ? Key(vertex: vertex, fragment: fragment) : nil
        if let key, let cached = states[key] { return cached }
        let state = try create()
        statistics.creations += 1
        if let key { states[key] = state }
        return state
    }
}
