import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

extension HomeScene {
    /// Reduced-house contribution-signal preflight. This is not a photographic
    /// or independently authored reference and does not judge visibility or quality.
    func verifyLocalLightReference() throws {
        let width = 320, height = 180, rowBytes = 320 * 8
        guard let device = MTLCreateSystemDefaultDevice() else { throw HomeCheckError.failed("reference device") }
        let limits = try Self.limits()
        let id = SnapshotLabScene.viewID
        let zeroSun = SceneRenderDirectionalLight(directionTowardLight: [0,1,0], linearColor: .zero, intensity: 0)!
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 64, maximumLogicalBytes: 65536)!
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .rgba16Float,
            width: width, height: height, allocationBudgetBytes: 4 * 1024 * 1024)
        guard let buffer = device.makeBuffer(length: rowBytes * height, options: .storageModeShared) else {
            throw HomeCheckError.failed("reference readback")
        }
        let saved = walk.state
        let oldLocal = localLightShadows
        defer { walk.state = saved; localLightShadows = oldLocal }
        walk.state = HomeState()
        walk.state.weather = 2
        localLightShadows = true
        var reports: [[String: Any]] = []
        for (label, position, yaw, pitch, lampID, lampPosition) in [
            ("ground-same-floor", HomePoint(0,0,0), Float(0), Float(-1.1), UInt64(602), SIMD3<Double>(0,2.55,3)),
            ("upper-other-floor", HomePoint(-2.13,3.4,-3.76), Float(-2.46), Float(-0.21), UInt64(600), SIMD3<Double>(-4.4,2.15,-1.8)),
            ("upper-same-floor", HomePoint(-2.13,3.4,-3.76), Float(-2.46), Float(-0.21), UInt64(603), SIMD3<Double>(0,5.9,0))
        ] {
            walk.state.player = position
            walk.state.yaw = yaw
            walk.state.pitch = pitch
            guard let original = snapshot(16/9, 1, windows: false, skyLighting: false,
                    indirect: false, floorReturns: false, deckSky: false, backdrop: false),
                  let sourceView = original.views.first,
                  let sourceLight = original.lightsByView[id]?.first(where: { $0.light.identifier.rawValue == lampID })?.light,
                  sourceLight.position.meters == lampPosition,
                  sourceLight.spotCone == nil, case nil = sourceLight.reflectionPanel,
                  let lightSet = SceneLocalLightSet([sourceLight]),
                  let zeroLight = SceneLocalLight(identifier: sourceLight.identifier, position: sourceLight.position,
                    linearColor: sourceLight.linearColor, intensity: 0, rangeMeters: sourceLight.rangeMeters,
                    visibilityMask: sourceLight.visibilityMask, spotCone: sourceLight.spotCone,
                    reflectionPanel: sourceLight.reflectionPanel),
                  let zeroLightSet = SceneLocalLightSet([zeroLight]),
                  let view = SceneRenderView(identifier: id, previousCameraPose: sourceView.previousCameraPose,
                    currentCameraPose: sourceView.currentCameraPose, projection: sourceView.projection,
                    worldOrigin: sourceView.worldOrigin, maximumAxisOffsetMeters: sourceView.maximumAxisOffsetMeters,
                    visibilityMask: sourceView.visibilityMask, directionalLight: zeroSun) else {
                throw HomeCheckError.failed("reference source \(label)")
            }
            let selectedIDs = Set(original.instances.map(\.meshIdentifier))
            let inputs = meshes.filter { selectedIDs.contains($0.identifier) }
            guard !inputs.isEmpty, inputs.count <= 64 else { throw HomeCheckError.failed("reference mesh budget") }
            let raster = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
                meshes: inputs, budget: limits.rendererBudget)
            let trace = try SceneTraceRenderer(device: device, meshes: inputs, width: width, height: height,
                                               extendedGeometry: true)
            func scene(lit: Bool, shadow: Bool, frame: UInt64) throws -> RenderSceneSnapshot {
                let boxes = original.sunBlockers.map { box in
                    SceneSunBlocker(minimum: box.minimum, maximum: box.maximum, visibilityMask: box.visibilityMask,
                                    occludesLocalLights: shadow && box.occludesLocalLights)!
                }
                guard let value = RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1, views: [view],
                    instances: original.instances, budget: budget, localLights: lit ? lightSet : zeroLightSet,
                    atmospheres: [id: .neutral], rain: nil, glazing: nil, bouncePanels: [], sunBlockers: boxes)
                else { throw HomeCheckError.failed("reference snapshot") }
                return value
            }
            func rasterPixels(_ scene: RenderSceneSnapshot) throws -> [SIMD3<Float>] {
                let frame = try raster.beginFrame()
                defer { frame.abandon() }
                _ = try raster.encode(snapshot: scene, viewIdentifier: id, renderTargets: targets,
                                      pass: targets.makeRenderPassDescriptor(), frame: frame)
                try frame.withBlitCommandEncoder { blit in
                    blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                        sourceSize: MTLSize(width: width, height: height, depth: 1),
                        to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                        destinationBytesPerImage: rowBytes * height)
                }
                try frame.submit()
                try frame.waitUntilCompleted()
                guard frame.status == .completed else { throw HomeCheckError.failed("reference raster") }
                let data = buffer.contents().assumingMemoryBound(to: UInt16.self)
                return (0..<(width * height)).map { index in
                    let p = index * 4
                    return SIMD3(Float(Float16(bitPattern: data[p])), Float(Float16(bitPattern: data[p+1])),
                                 Float(Float16(bitPattern: data[p+2])))
                }
            }
            let darkScene = try scene(lit: false, shadow: false, frame: 1)
            let openScene = try scene(lit: true, shadow: false, frame: 2)
            let proxyScene = try scene(lit: true, shadow: true, frame: 3)
            let dark = try rasterPixels(darkScene)
            let unshadowed = try rasterPixels(openScene)
            let shadowed = try rasterPixels(proxyScene)
            let referenceDark = try trace.render(darkScene, viewID: id, cameraCutEpoch: 1, seed: 0,
                                                  diffuse: false, reflections: false)
            let referenceLit = try trace.render(openScene, viewID: id, cameraCutEpoch: 2, seed: 0,
                                                 diffuse: false, reflections: false)
            let referenceRecovery = try trace.render(darkScene, viewID: id, cameraCutEpoch: 3, seed: 0,
                                                      diffuse: false, reflections: false)
            guard referenceDark.triangles == referenceLit.triangles,
                  referenceDark.pixels.count == width * height, referenceLit.pixels.count == width * height,
                  referenceDark.history == .currentFrameOnly(.initial),
                  referenceLit.history == .currentFrameOnly(.cameraCut),
                  referenceRecovery.history == .currentFrameOnly(.cameraCut),
                  referenceRecovery.pixels == referenceDark.pixels,
                  try rasterPixels(openScene) == unshadowed else {
                throw HomeCheckError.failed("reference geometry")
            }
            var counts = ["referenceHighProxyRetained": 0, "referenceHighProxySuppressed": 0,
                          "referenceLowProxyRetained": 0, "referenceLowProxySuppressed": 0,
                          "ambiguous": 0, "anomalous": 0]
            var excluded = 0, excludedNegative = 0
            for i in 0..<(width * height) {
                guard dark[i].x.isFinite, unshadowed[i].x.isFinite, shadowed[i].x.isFinite,
                      referenceDark.pixels[i].x.isFinite, referenceLit.pixels[i].x.isFinite else {
                    throw HomeCheckError.failed("nonfinite reference pixel")
                }
                let base = unshadowed[i].x - dark[i].x
                guard base >= 0.002 else {
                    excluded += 1
                    if base < -0.00025 { excludedNegative += 1 }
                    continue
                }
                let proxyDelta = shadowed[i].x - dark[i].x
                let traceDelta = Float(referenceLit.pixels[i].x) - Float(referenceDark.pixels[i].x)
                let proxy = proxyDelta / base
                if proxyDelta < -0.00025 || traceDelta < -0.00025 || proxy > 1.05 {
                    counts["anomalous", default: 0] += 1
                    continue
                }
                let traced = max(0, traceDelta)
                let traceClass = traced >= 0.002 ? "referenceHigh" : (traced <= 0.00025 ? "referenceLow" : nil)
                let proxyClass = proxy >= 0.8 ? "ProxyRetained" : (proxy <= 0.2 ? "ProxySuppressed" : nil)
                if let traceClass, let proxyClass { counts[traceClass + proxyClass, default: 0] += 1 }
                else { counts["ambiguous", default: 0] += 1 }
            }
            let eligible = width * height - excluded
            guard eligible > 0 else { throw HomeCheckError.failed("reference has no eligible pixels: \(label)") }
            let high = counts["referenceHighProxyRetained", default: 0] + counts["referenceHighProxySuppressed", default: 0]
            let low = counts["referenceLowProxyRetained", default: 0] + counts["referenceLowProxySuppressed", default: 0]
            reports.append(["view": label, "lampID": lampID, "lampPositionMeters": [lampPosition.x, lampPosition.y, lampPosition.z],
                            "lampColorLinear": [sourceLight.linearColor.x, sourceLight.linearColor.y, sourceLight.linearColor.z],
                            "lampIntensity": sourceLight.intensity, "lampRangeMeters": sourceLight.rangeMeters,
                            "triangles": referenceLit.triangles,
                            "eligiblePixels": eligible, "excludedPixels": excluded, "excludedNegative": excludedNegative,
                            "signalBands": high > 0 && low > 0 ? "both" : (high > 0 ? "high-only" : (low > 0 ? "low-only" : "none")),
                            "counts": counts])
        }
        let report: [String: Any] = ["schemaVersion": 1, "scope": "reduced-house-contribution-signal-preflight",
            "device": device.name, "width": width, "height": height, "linearLitThreshold": 0.002,
            "linearDarkThreshold": 0.00025, "proxyLitFraction": 0.8, "proxyDarkFraction": 0.2,
            "negativeDeltaTolerance": 0.00025, "maximumProxyFraction": 1.05,
            "interpretation": "Red-channel contribution signals on raster-selected pixels; renderers differ in materials and filtering. Primary surfaces are not matched. This is not a visibility or quality verdict.",
            "views": reports]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([10]))
    }
}
