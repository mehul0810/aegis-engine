import AegisCore
import simd

/// Opt-in CPU comparison candidate for the existing snapshot forward local
/// emitters. Each tile stores one 32-bit mask into the stable view light list.
/// Reuses the renderer's range-sphere/frustum predicate; no light truncation.
/// This plan is not a GPU tile-shader implementation or a default selector.
public struct SceneTileLightPlan: Sendable {
    public enum Path: Equatable, Sendable { case tiled, forwardFallback }
    public struct Statistics: Equatable, Sendable {
        public let tileCount, maskBytes, sphereTests: Int
        /// Tile/emitter incidences, not measured shaded fragments or bandwidth.
        public let candidatePairs, forwardPairs: Int
    }

    public let path: Path
    public let width, height, tileEdge: Int
    public let columns, rows: Int
    public let lights: [SceneViewLocalLight]
    public let statistics: Statistics
    private let viewProjection: simd_float4x4
    private let masks: [UInt32]
    private let fullMask: UInt32

    /// Bound CPU work and mask bytes explicitly, including resize. A refused
    /// comparison budget chooses the same complete forward emitter list.
    /// Matrices, light order, view mask and interpolation come from the
    /// existing immutable render snapshot.
    public init?(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                 layerMask: UInt64 = .max, width: Int, height: Int, tileEdge: Int = 16,
                 maximumMaskBytes: Int, maximumSphereTests: Int) {
        guard (1...16_384).contains(width), (1...16_384).contains(height),
              [8, 16, 32, 64].contains(tileEdge), maximumMaskBytes >= 0, maximumSphereTests >= 0,
              let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }),
              let camera = SceneSnapshotCameraMath.uniform(for: view, alpha: snapshot.interpolationAlpha)
        else { return nil }
        let targetAspect = Float(width) / Float(height)
        guard abs(targetAspect - view.projection.aspectRatio) <= max(0.001, targetAspect * 0.001) else { return nil }
        let visible = layerMask & view.visibilityMask
        let selected = (snapshot.lightsByView[viewIdentifier] ?? []).filter { $0.light.visibilityMask & visible != 0 }
        guard selected.count <= SceneLocalLightSet.maximumLightsPerView,
              selected.allSatisfy({ selection in
                  selection.light.rangeMeters >= 1e-6 &&
                  (selection.light.spotCone.map { $0.innerCosine - $0.outerCosine >= 1e-6 } ?? true)
              }) else { return nil }
        self.width = width
        self.height = height
        self.tileEdge = tileEdge
        columns = (width + tileEdge - 1) / tileEdge
        rows = (height + tileEdge - 1) / tileEdge
        lights = selected
        viewProjection = camera.viewProjection
        let count = columns * rows
        let pairs = count * selected.count
        let all = selected.count == 32 ? UInt32.max : (UInt32(1) << selected.count) - 1
        fullMask = all
        let bytes = count * MemoryLayout<UInt32>.stride
        // At most 65,536 tiles and 2,097,152 sphere predicates on a candidate.
        guard count <= 65_536, bytes <= maximumMaskBytes, pairs <= maximumSphereTests else {
            path = .forwardFallback
            masks = []
            statistics = Statistics(tileCount: count, maskBytes: 0, sphereTests: 0,
                                    candidatePairs: pairs, forwardPairs: pairs)
            return
        }

        var built = [UInt32](repeating: 0, count: count)
        var incidences = 0
        var tests = 0
        for ty in 0..<rows {
            for tx in 0..<columns {
                // Crop the shared clip-space projection to the tile, with a
                // two-pixel guard band for raster jitter and boundary rounding.
                let left = 2 * Float(tx * tileEdge - 2) / Float(width) - 1
                let right = 2 * Float(min(width, (tx + 1) * tileEdge) + 2) / Float(width) - 1
                let top = 1 - 2 * Float(ty * tileEdge - 2) / Float(height)
                let bottom = 1 - 2 * Float(min(height, (ty + 1) * tileEdge) + 2) / Float(height)
                let crop = simd_float4x4(columns: (
                    [2 / (right - left), 0, 0, 0],
                    [0, 2 / (top - bottom), 0, 0],
                    [0, 0, 1, 0],
                    [-(right + left) / (right - left), -(top + bottom) / (top - bottom), 0, 1]
                ))
                let tileProjection = crop * camera.viewProjection
                var mask: UInt32 = 0
                let matrixFinite = (0..<4).allSatisfy { column in
                    (0..<4).allSatisfy { row in tileProjection[column][row].isFinite }
                }
                if matrixFinite {
                    let frustum = SceneSnapshotCameraFrustum(viewProjection: tileProjection)
                    for (index, light) in selected.enumerated() {
                        tests += 1
                        if frustum.intersectsSphere(center: light.localPosition,
                                                    radiusMeters: Double(light.light.rangeMeters)) {
                            mask |= UInt32(1) << index
                        }
                    }
                } else {
                    // A projection that cannot be represented never drops light.
                    mask = all
                }
                built[ty * columns + tx] = mask
                incidences += mask.nonzeroBitCount
            }
        }
        path = .tiled
        masks = built
        statistics = Statistics(tileCount: count, maskBytes: bytes, sphereTests: tests,
                                candidatePairs: incidences, forwardPairs: pairs)
    }

    /// Stable mask into lights[] for an actual in-viewport pixel. The
    /// fallback path always returns every selected emitter.
    public func candidateMask(pixelX: Int, pixelY: Int) -> UInt32? {
        guard (0..<width).contains(pixelX), (0..<height).contains(pixelY) else { return nil }
        return path == .tiled ? masks[(pixelY / tileEdge) * columns + pixelX / tileEdge] : fullMask
    }

    /// Direct unshadowed incident-light reference only. Use the complete
    /// forward list for panels, bounce illumination, transparency, or any
    /// untracked sample. This comparison does not evaluate the material BRDF.
    public func forwardRadiance(at localSample: SIMD3<Float>) -> SIMD3<Float>? {
        evaluate(at: localSample, mask: fullMask)
    }

    /// Project the SAME scene sample into its tile. Invalid/outside projection
    /// uses the complete forward list instead of accepting an unrelated pixel ID.
    public func candidateRadiance(at localSample: SIMD3<Float>) -> SIMD3<Float>? {
        guard localSample.indices.allSatisfy({ localSample[$0].isFinite }) else { return nil }
        let clip = viewProjection * SIMD4(localSample, 1)
        guard clip.indices.allSatisfy({ clip[$0].isFinite }), clip.w > 0,
              clip.z >= 0, clip.z <= clip.w else { return forwardRadiance(at: localSample) }
        let x = (Double(clip.x) / Double(clip.w) + 1) * 0.5 * Double(width)
        let y = (1 - Double(clip.y) / Double(clip.w)) * 0.5 * Double(height)
        guard x >= 0, x < Double(width), y >= 0, y < Double(height),
              let mask = candidateMask(pixelX: Int(x), pixelY: Int(y))
        else { return forwardRadiance(at: localSample) }
        return evaluate(at: localSample, mask: mask)
    }

    private func evaluate(at localSample: SIMD3<Float>, mask: UInt32) -> SIMD3<Float>? {
        guard localSample.indices.allSatisfy({ localSample[$0].isFinite }) else { return nil }
        var result = SIMD3<Float>.zero
        var remaining = mask
        while remaining != 0 {
            let index = remaining.trailingZeroBitCount
            remaining &= remaining - 1
            guard lights.indices.contains(index), let contribution = lights[index].radiance(at: localSample)
            else { return nil }
            result += contribution
        }
        return result
    }
}
