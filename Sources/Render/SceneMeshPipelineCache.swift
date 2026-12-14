import Metal

/// Counts registered mesh pipeline requests and calls to Metal's creation API.
public struct SceneMeshPipelineStatistics: Equatable, Sendable {
    public internal(set) var requests = 0
    public internal(set) var creations = 0
    public internal(set) var inventoryTruncated = false
    public internal(set) var variants: [String] = []
}

/// Setup-only cache for one renderer. Only fixed-function state and device are invariant.
/// A different attachment format must never hit an existing shader pair.
package struct SceneMeshPipelineCache {
    private struct Key: Hashable {
        let vertex: String
        let fragment: String
        let color: MTLPixelFormat
    }

    private let share: Bool
    private var states: [Key: any MTLRenderPipelineState] = [:]
    private(set) var statistics = SceneMeshPipelineStatistics()

    package init(share: Bool) {
        self.share = share
    }

    package mutating func pipeline(vertex: String, fragment: String, color: MTLPixelFormat,
                           create: () throws -> any MTLRenderPipelineState) rethrows -> any MTLRenderPipelineState {
        statistics.requests += 1
        let variant = "\(vertex)/\(fragment)/\(color.rawValue)"
        if !statistics.variants.contains(variant) {
            if statistics.variants.count < 32 { statistics.variants.append(variant) }
            else { statistics.inventoryTruncated = true }
        }
        let key = share ? Key(vertex: vertex, fragment: fragment, color: color) : nil
        if let key, let cached = states[key] { return cached }
        let state = try create()
        statistics.creations += 1
        if let key, states.count < 32 { states[key] = state }
        return state
    }
}
