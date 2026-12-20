import AegisCore
import Metal

/// Fragment slot 2, snapshot ABI 10. Two header vectors plus four per emitter,
/// at most 2,080 bytes copied once per view. No references survive encoding.
struct SceneSnapshotEnvironment {
    private static let empty: [SIMD4<Float>] = [.zero, .zero]
    private let vectors: [SIMD4<Float>]
    var lightCount: Int { (vectors.count - 2) / 4 }

    init(snapshot: RenderSceneSnapshot, view: SceneRenderView, layerMask: UInt64,
         frustum: SceneSnapshotCameraFrustum?) throws {
        let atmosphere = snapshot.atmospheres[view.identifier]
        let lights = snapshot.lightsByView[view.identifier] ?? []
        if lights.isEmpty && atmosphere == nil {
            vectors = Self.empty
            return
        }
        guard lights.count <= SceneLocalLightSet.maximumLightsPerView else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        let visible = layerMask & view.visibilityMask
        let haze = atmosphere ?? .neutral
        var packed: [SIMD4<Float>] = []
        packed.reserveCapacity(2 + lights.count * 4)
        // Header y carries the atmosphere mode without growing the per-view payload.
        let mode: Float = atmosphere == nil ? 0 : (haze.usesWetnessMask ? 2 : 1)
        packed.append([0, mode, haze.wetness, haze.reflectsWetSurfaces ? 1 : 0])
        packed.append(SIMD4(haze.linearHazeColor, haze.extinctionPerMeter))
        for selection in lights where selection.light.visibilityMask & visible != 0 {
            let light = selection.light
            let cone = light.spotCone
            // CPU evaluation widens to Double. Reject widths and radii that could
            // disappear under single-precision division or squared falloff on Metal.
            guard light.rangeMeters >= 1e-6,
                  cone.map({ $0.innerCosine - $0.outerCosine >= 1e-6 }) ?? true else {
                throw SceneSnapshotRendererError.invalidView
            }
            // A center outside the view may still light a visible surface. The range
            // sphere encloses the complete point or spot contribution. Cull only
            // after validation so moving the camera cannot hide an invalid emitter.
            if let frustum, !frustum.intersectsSphere(center: selection.localPosition,
                                                       radiusMeters: Double(light.rangeMeters)) {
                continue
            }
            packed.append(SIMD4(selection.localPosition, light.rangeMeters))
            packed.append(SIMD4(light.linearColor, light.intensity))
            packed.append(SIMD4(cone?.direction ?? .zero, cone?.outerCosine ?? -1))
            let panel = light.reflectionPanel
            let size = panel?.halfSizeMeters ?? .zero
            packed.append([cone?.innerCosine ?? 0, size.x, size.y, panel?.plane == .xz ? 1 : 0])
        }
        packed[0].x = Float((packed.count - 2) / 4)
        vectors = packed
    }

    func bind(to encoder: any MTLRenderCommandEncoder) {
        vectors.withUnsafeBytes { bytes in
            encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 2)
        }
    }
}

extension SceneSnapshotRenderTargetSet {
    /// Use a view's explicit horizon color only when requested by its author.
    public func makeRenderPassDescriptor(atmosphere: SceneAtmosphere?,
                                         fallback: MTLClearColor) -> MTLRenderPassDescriptor {
        guard let atmosphere, atmosphere.usesHazeBackground else {
            return makeRenderPassDescriptor(clearColor: fallback)
        }
        let rgb = atmosphere.linearHazeColor
        return makeRenderPassDescriptor(clearColor: MTLClearColorMake(Double(rgb.x), Double(rgb.y), Double(rgb.z), 1))
    }
}
