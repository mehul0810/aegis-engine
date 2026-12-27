import AegisCore
import Metal
import simd

/// Fragment slot 2, snapshot ABI 22. Two header vectors, four per emitter and two per panel,
/// two per sun blocker, two optional sky endpoints, nine diffuse SH coefficients
/// and 30 optional specular vectors. Up to 3,632 bytes copied per binding.
struct SceneSnapshotEnvironment {
    private static let empty: [SIMD4<Float>] = [.zero, .zero]
    private let vectors: [SIMD4<Float>]
    var lightCount: Int { Int(vectors[0].x) }
    var byteCount: Int { vectors.count * MemoryLayout<SIMD4<Float>>.stride }

    init(snapshot: RenderSceneSnapshot, view: SceneRenderView, layerMask: UInt64,
         frustum: SceneSnapshotCameraFrustum?) throws {
        let atmosphere = snapshot.atmospheres[view.identifier]
        let lights = snapshot.lightsByView[view.identifier] ?? []
        if lights.isEmpty && atmosphere == nil && snapshot.bouncePanels.isEmpty && snapshot.sunBlockers.isEmpty &&
            view.diffuseIrradianceProbe == nil && view.specularResponse == nil {
            vectors = Self.empty
            return
        }
        guard lights.count <= SceneLocalLightSet.maximumLightsPerView else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        let visible = layerMask & view.visibilityMask
        let haze = atmosphere ?? .neutral
        var packed: [SIMD4<Float>] = []
        let skyRows = haze.skylight == nil ? 0 : 2
        let diffuseRows = view.diffuseIrradianceProbe == nil ? 0 : 9
        let glossyRows = view.specularResponse?.vectors.count ?? 0
        let count = 2 + lights.count * 4 + snapshot.bouncePanels.count * 2 + snapshot.sunBlockers.count * 2
        let capacity = count + skyRows + diffuseRows + glossyRows
        guard capacity * MemoryLayout<SIMD4<Float>>.stride < 4096 else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        packed.reserveCapacity(capacity)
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
        // Evaluate the Lambertian source once per view, before shading receivers.
        // Include off-camera lights that can reach a visible reflecting surface.
        for panel in snapshot.bouncePanels where panel.visibilityMask & visible != 0 {
            guard let center = panel.center.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters)
            else { throw SceneSnapshotRendererError.invalidView }
            var irradiance = SIMD3<Float>.zero
            // Panel normal is +Z. Author visibility is independent of the camera
            // and of the raster direct-shadow proxies. No additional GPU rows.
            if panel.directionalExposure > 0, let sun = view.directionalLight {
                let incidence = max(0, sun.directionTowardLight.z)
                irradiance = sun.linearColor * (sun.intensity * incidence * panel.directionalExposure)
            }
            for light in lights where light.light.visibilityMask & visible != 0 {
                let delta = SIMD3<Double>(light.localPosition) - SIMD3<Double>(center)
                guard delta.z > 0, let incident = light.radiance(at: center) else { continue }
                irradiance += incident * Float(delta.z / simd_length(delta))
            }
            let outgoing = irradiance * panel.albedo / Float.pi
            packed.append(SIMD4(center, panel.halfSizeMeters.x))
            packed.append(SIMD4(outgoing, panel.halfSizeMeters.y))
            // Low two bits retain the atmosphere mode. The upper bits count panels.
            packed[0].y += 4
        }
        // Bits 2...5 contain the panel count. Bits 6...10 contain the blocker count.
        let blockerStart = packed.count
        var localOccluderMask: UInt32 = 0
        var blockerIndex: UInt32 = 0
        for box in snapshot.sunBlockers where box.visibilityMask & visible != 0 {
            guard let low = box.minimum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                  let high = box.maximum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                  (0..<3).allSatisfy({ low[$0] < high[$0] && max(abs(low[$0]),abs(high[$0])) <= 65536 })
            else { throw SceneSnapshotRendererError.invalidView }
            packed.append(SIMD4(low, box.occludesLocalLights ? 1 : 0))
            packed.append(SIMD4(high,0))
            packed[0].y += 64
            if box.occludesLocalLights { localOccluderMask |= 1 << blockerIndex }
            blockerIndex += 1
        }
        if localOccluderMask != 0 {
            // This lane was reserved in ABI 17. Keep blocker order and xyz
            // unchanged for sun, sky and glass. A 16-bit mask is exact in Float.
            packed[blockerStart + 1].w = Float(localOccluderMask)
            packed[0].y += 4096 // Bit 12: at least one local-light proxy.
        }
        if let sky = haze.skylight {
            packed[0].y += 2048 // Bit 11. Append after the filtered panel and blocker lists.
            packed.append(SIMD4(sky.zenith, 0))
            packed.append(SIMD4(sky.ground, 0))
        }
        if let probe = view.diffuseIrradianceProbe {
            packed[0].y += 8192 // Bit 13: one view-wide diffuse E/pi probe follows optional sky rows.
            packed.append(contentsOf: probe.coefficients)
        }
        if let response = view.specularResponse {
            packed[0].y += 16384 // Bit 14. Optional metal response follows the diffuse rows.
            packed.append(contentsOf: response.vectors)
        }
        vectors = packed
    }

    func bind(to encoder: any MTLRenderCommandEncoder) {
        vectors.withUnsafeBytes { bytes in
            encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 2)
        }
    }
}

package func sceneBackground(_ atmosphere: SceneAtmosphere?, fallback: MTLClearColor) -> MTLClearColor {
    guard let atmosphere, atmosphere.usesHazeBackground else { return fallback }
    let rgb = atmosphere.linearHazeColor
    return MTLClearColorMake(Double(rgb.x), Double(rgb.y), Double(rgb.z), 1)
}

extension SceneSnapshotRenderTargetSet {
    /// Use a view's explicit horizon color only when requested by its author.
    public func makeRenderPassDescriptor(atmosphere: SceneAtmosphere?,
                                         fallback: MTLClearColor) -> MTLRenderPassDescriptor {
        makeRenderPassDescriptor(clearColor: sceneBackground(atmosphere, fallback: fallback))
    }
}
