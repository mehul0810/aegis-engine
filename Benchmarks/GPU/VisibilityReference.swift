import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum VisibilityReferenceError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self { case .failed(let reason): "Visibility reference failed: \(reason)" }
    }
}

// Fixed-size, serial offscreen readback. Every harness owns its own renderer and queue.
final class VisibilityHarness {
    let renderer: StreetRenderer
    let width: Int, height: Int, stride: Int
    let color: any MTLTexture
    let depth: any MTLTexture
    let readback: (any MTLBuffer)?
    let pass: MTLRenderPassDescriptor
    let allocatedBeforeRenderer: Int
    let allocatedAfterRenderer: Int
    let allocatedAfterTargets: Int

    init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
         layout: StreetLayout, culling: Bool, shadow: StreetDirectionalShadow? = nil,
         width: Int = 256, height: Int = 256, hdr: Bool = false,
         palette: StreetInstancedMaterials? = nil, environment: StreetEnvironment? = nil,
         readbackEnabled: Bool = true, motionDiagnostics: Bool = false, filterStreetGrain: Bool = false) throws {
        guard (1...(readbackEnabled ? 1280 : 3840)).contains(width),
              (1...(readbackEnabled ? 720 : 2160)).contains(height),
              let device
        else { throw VisibilityReferenceError.failed("offscreen dimensions or device") }
        let colorBytes = hdr ? 8 : 4
        let logicalBytes = width * height * (colorBytes + 4 + (readbackEnabled ? colorBytes : 0))
        guard logicalBytes <= 128 * 1024 * 1024,
              !readbackEnabled || width * height * colorBytes <= device.maxBufferLength
        else { throw VisibilityReferenceError.failed("offscreen resource budget") }
        self.width = width; self.height = height
        allocatedBeforeRenderer = device.currentAllocatedSize
        renderer = try StreetRenderer(device: device, color: hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb,
                                      layout: layout, instancedMaterials: palette, directionalShadow: shadow,
                                      environment: environment, staticFrustumCulling: culling,
                                      filterStreetGrain: filterStreetGrain, enableMotionDiagnostics: motionDiagnostics)
        allocatedAfterRenderer = device.currentAllocatedSize
        stride = width * colorBytes
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb,
                                                                  width: width, height: height, mipmapped: false)
        colorDesc.usage = .renderTarget; colorDesc.storageMode = .private
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                  width: width, height: height, mipmapped: false)
        depthDesc.usage = .renderTarget; depthDesc.storageMode = .private
        guard let color = device.makeTexture(descriptor: colorDesc),
              let depth = device.makeTexture(descriptor: depthDesc)
        else { throw VisibilityReferenceError.failed("offscreen targets") }
        self.color = color; self.depth = depth
        if readbackEnabled {
            guard let buffer = device.makeBuffer(length: stride * height, options: .storageModeShared)
            else { throw VisibilityReferenceError.failed("offscreen readback") }
            readback = buffer
        } else {
            readback = nil
        }
        allocatedAfterTargets = device.currentAllocatedSize
        pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
    }

    func render(_ scene: SceneSnapshot, copy: Bool, motion: StreetMotionDiagnostic? = nil) throws
        -> (gpu: Double, cpu: Double, wall: Double, encode: Double) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let command = renderer.queue.makeCommandBuffer()
        else { throw VisibilityReferenceError.failed("command buffer") }
        let encodeStart = ProcessInfo.processInfo.systemUptime
        guard renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command,
                              motionDiagnostic: motion)
        else { throw VisibilityReferenceError.failed("encode") }
        let encoded = ProcessInfo.processInfo.systemUptime
        if copy {
            guard let readback, let blit = command.makeBlitCommandEncoder()
            else { throw VisibilityReferenceError.failed("readback") }
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: width, height: height, depth: 1), to: readback, destinationOffset: 0,
                      destinationBytesPerRow: stride, destinationBytesPerImage: stride * height)
            blit.endEncoding()
        }
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw VisibilityReferenceError.failed("command completion") }
        if let motion, !motion.finishPending() {
            throw VisibilityReferenceError.failed("motion diagnostic completion")
        }
        return ((command.gpuEndTime - command.gpuStartTime) * 1000, (encoded - start) * 1000,
                (ProcessInfo.processInfo.systemUptime - start) * 1000, (encoded - encodeStart) * 1000)
    }

    func pixels() throws -> Data {
        guard let readback else { throw VisibilityReferenceError.failed("readback disabled") }
        return Data(bytes: readback.contents(), count: stride * height)
    }
}

/// A bounded CPU visibility reference; no GPU culling or production-scene claim.
func runVisibilityReference(evidenceDirectory: URL? = nil) throws {
    let names = ["partial-full.ppm", "partial-culled.ppm", "partial-empty.ppm", "caster-full.ppm", "caster-culled.ppm",
                 "caster-absent.ppm", "caster-no-shadow.ppm",
                 "offscreen-full.ppm", "offscreen-culled.ppm", "visible-full.ppm", "visible-culled.ppm"]
    if let dir = evidenceDirectory {
        var isDirectory: ObjCBool = false
        guard dir.path.utf8.count <= 4096, FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory),
              isDirectory.boolValue, names.allSatisfy({ !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) })
        else { throw VisibilityReferenceError.failed("evidence directory must exist and contain none of the output names") }
    }
    func layout(_ buildings: [Bounds], footprint: Bounds = Bounds([-100, -100], [100, 100])) -> StreetLayout {
        StreetLayout(footprint: footprint, buildings: buildings, playerStart: [0, 0], carStart: [2, 0], goal: [0, -50])
    }
    let behind = (0..<8).flatMap { row in (0..<8).map { col in
        let x = Float(-72 + col * 20), z = Float(18 + row * 10)
        return Bounds([x, z], [x + 6, z + 5])
    }}
    let ahead = (0..<8).flatMap { row in (0..<8).map { col in
        let x = Float(-7 + col * 2), z = Float(-20 - row * 10)
        return Bounds([x, z], [x + 1.5, z + 5])
    }}
    let mostlyOffscreen = layout(behind), mostlyVisible = layout(ahead, footprint: Bounds([-100, -100], [100, 20]))
    var scene = StreetSimulation(layout: mostlyOffscreen).snapshot
    func pair(_ scene: SceneSnapshot, full: VisibilityHarness, culled: VisibilityHarness) throws -> (Data, Data, StreetVisibilityStatistics) {
        _ = try full.render(scene, copy: true); let expected = try full.pixels()
        _ = try culled.render(scene, copy: true); let actual = try culled.pixels()
        guard expected == actual, full.renderer.visibilityStatistics == nil,
              let stats = culled.renderer.visibilityStatistics, stats.frustumUsable,
              stats.total >= stats.submitted else { throw VisibilityReferenceError.failed("matched frame or statistics") }
        return (expected, actual, stats)
    }
    let offFull = try VisibilityHarness(layout: mostlyOffscreen, culling: false)
    let offCull = try VisibilityHarness(layout: mostlyOffscreen, culling: true)
    let (offImage, offCulledImage, offStats) = try pair(scene, full: offFull, culled: offCull)
    guard offStats.culled > offStats.total / 2 else { throw VisibilityReferenceError.failed("mostly-offscreen fixture") }
    print("Mostly offscreen static instances: \(offStats.submitted)/\(offStats.total) submitted, \(offStats.drawCalls) camera draws.")
    for heading: Float in [-0.8, -0.4, 0, 0.4, 0.8, 1.6, 2.4, 3.1] {
        scene.player.heading = heading
        scene.player.position = [sin(heading) * 2, -cos(heading) * 2]
        _ = try pair(scene, full: offFull, culled: offCull)
    }
    print("Eight moved/rotated camera frames match byte-for-byte.")
    let hdrFull = try VisibilityHarness(layout: mostlyOffscreen, culling: false, hdr: true)
    let hdrCull = try VisibilityHarness(layout: mostlyOffscreen, culling: true, hdr: true)
    _ = try pair(scene, full: hdrFull, culled: hdrCull)
    print("Raw HDR camera frame matches byte-for-byte.")
    let palette = StreetInstancedMaterials(road: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.9)!,
                                            structures: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7)!,
                                            vehicleBody: SceneMesh.MetallicRoughness(metallic: 0.6, roughness: 0.3)!)
    let environment = StreetEnvironment(upperRadiance: [0.6, 0.8, 1.2], lowerRadiance: [0.25, 0.18, 0.12])!
    let filteredShadow = StreetDirectionalShadow(center: [0, 2, 0], radius: 24, filtering: .filtered)!
    let effectsFull = try VisibilityHarness(layout: mostlyOffscreen, culling: false, shadow: filteredShadow,
                                            hdr: true, palette: palette, environment: environment)
    let effectsCull = try VisibilityHarness(layout: mostlyOffscreen, culling: true, shadow: filteredShadow,
                                            hdr: true, palette: palette, environment: environment)
    scene.driving = true
    scene.car.heading = 1.2
    _ = try pair(scene, full: effectsFull, culled: effectsCull)
    print("Driving, instanced materials, analytic environment and filtered-shadow HDR control matches byte-for-byte.")

    scene = StreetSimulation(layout: mostlyVisible).snapshot
    let visibleFull = try VisibilityHarness(layout: mostlyVisible, culling: false)
    let visibleCull = try VisibilityHarness(layout: mostlyVisible, culling: true)
    let (visibleImage, visibleCulledImage, visibleStats) = try pair(scene, full: visibleFull, culled: visibleCull)
    guard visibleStats.submitted * 4 >= visibleStats.total * 3 else {
        throw VisibilityReferenceError.failed("mostly-visible control")
    }
    print("Mostly visible static instances: \(visibleStats.submitted)/\(visibleStats.total) submitted, \(visibleStats.drawCalls) camera draws.")

    let smallFootprint = Bounds([-25, -44], [25, 16])
    let empty = layout([], footprint: smallFootprint)
    let partial = layout([Bounds([5, -10], [8, -7])], footprint: smallFootprint)
    let partialScene = StreetSimulation(layout: partial).snapshot
    let partialFull = try VisibilityHarness(layout: partial, culling: false)
    let partialCull = try VisibilityHarness(layout: partial, culling: true)
    let emptyFull = try VisibilityHarness(layout: empty, culling: false)
    let (partialImage, partialCulledImage, _) = try pair(partialScene, full: partialFull, culled: partialCull)
    _ = try emptyFull.render(partialScene, copy: true); let emptyImage = try emptyFull.pixels()
    var edgeChanges = 0, interiorChanges = 0
    for y in 0..<256 { for x in 0..<256 {
        let i = (y * 256 + x) * 4
        if partialImage[i..<i+4] != emptyImage[i..<i+4] {
            if x >= 248 { edgeChanges += 1 } else { interiorChanges += 1 }
        }
    }}
    guard edgeChanges >= 4, interiorChanges >= 4 else {
        throw VisibilityReferenceError.failed("partial fixture did not cross frame edge: \(edgeChanges)/\(interiorChanges)")
    }
    print("Partly visible building: \(edgeChanges) changed edge pixels and \(interiorChanges) interior pixels; matched output.")

    // This building is entirely outside the camera, yet casts onto its visible receiver.
    let caster = layout([Bounds([-12, -5], [-9, -1])], footprint: smallFootprint)
    let shadow = StreetDirectionalShadow(center: [0, 2, -5], radius: 24)!
    let casterScene = StreetSimulation(layout: caster).snapshot
    let casterNoShadow = try VisibilityHarness(layout: caster, culling: false)
    let emptyNoShadow = try VisibilityHarness(layout: empty, culling: false)
    _ = try casterNoShadow.render(casterScene, copy: true); let noShadow = try casterNoShadow.pixels()
    _ = try emptyNoShadow.render(casterScene, copy: true)
    guard try noShadow == emptyNoShadow.pixels() else { throw VisibilityReferenceError.failed("caster is not wholly offscreen") }
    let casterFull = try VisibilityHarness(layout: caster, culling: false, shadow: shadow)
    let casterCull = try VisibilityHarness(layout: caster, culling: true, shadow: shadow)
    let emptyShadow = try VisibilityHarness(layout: empty, culling: true, shadow: shadow)
    let (casterImage, casterCulledImage, casterStats) = try pair(casterScene, full: casterFull, culled: casterCull)
    _ = try emptyShadow.render(casterScene, copy: true)
    let noCasterShadow = try emptyShadow.pixels()
    let changed = stride(from: 0, to: casterImage.count, by: 4).filter {
        casterImage[$0..<$0+4] != noCasterShadow[$0..<$0+4]
    }.count
    guard let emptyStats = emptyShadow.renderer.visibilityStatistics, changed >= 4,
          casterStats.submitted == emptyStats.submitted, casterStats.total > emptyStats.total else {
        throw VisibilityReferenceError.failed("offscreen caster did not affect visible shadow or was not culled: \(changed)")
    }
    print("Wholly offscreen static caster: \(changed) visible shadow pixels; camera-cull output matches full shadow pass.")

    func timed(_ layout: StreetLayout, label: String) throws {
        let full = try VisibilityHarness(layout: layout, culling: false, width: 1280, height: 720)
        let culled = try VisibilityHarness(layout: layout, culling: true, width: 1280, height: 720)
        let scene = StreetSimulation(layout: layout).snapshot
        var fullGPU: [Double] = [], culledGPU: [Double] = [], fullCPU: [Double] = [], culledCPU: [Double] = []
        var fullWall: [Double] = [], culledWall: [Double] = []
        for i in 0..<130 {
            let pair: [(VisibilityHarness, Bool)] = i.isMultiple(of: 2) ? [(full, false), (culled, true)] : [(culled, true), (full, false)]
            for (harness, isCulled) in pair {
                let sample = try harness.render(scene, copy: false)
                if i >= 10 {
                    if isCulled { culledGPU.append(sample.gpu); culledCPU.append(sample.cpu); culledWall.append(sample.wall) }
                    else { fullGPU.append(sample.gpu); fullCPU.append(sample.cpu); fullWall.append(sample.wall) }
                }
            }
        }
        guard let fg = FrameStatistics(milliseconds: fullGPU), let cg = FrameStatistics(milliseconds: culledGPU),
              let fc = FrameStatistics(milliseconds: fullCPU), let cc = FrameStatistics(milliseconds: culledCPU),
              let fw = FrameStatistics(milliseconds: fullWall), let cw = FrameStatistics(milliseconds: culledWall),
              let stats = culled.renderer.visibilityStatistics else { throw VisibilityReferenceError.failed("timing") }
        print("\(label), 1280×720: submitted \(stats.submitted)/\(stats.total), camera draws 1 → \(stats.drawCalls).")
        func report(_ metric: String, _ a: FrameStatistics, _ b: FrameStatistics) {
            print(String(format: "%@ p50/p95 ms full → culled: %.4f/%.4f → %.4f/%.4f", metric,
                         a.medianMilliseconds, a.p95Milliseconds, b.medianMilliseconds, b.p95Milliseconds))
        }
        report("GPU", fg, cg); report("CPU command + encode", fc, cc); report("CPU submission + GPU wait", fw, cw)
    }
    print("Alternating order, 10 warmup pairs + 120 measured pairs; serial offscreen only.")
    try timed(mostlyOffscreen, label: "Mostly offscreen")
    try timed(mostlyVisible, label: "Mostly visible")
    if let directory = evidenceDirectory {
        func write(_ name: String, _ pixels: Data) throws {
            guard pixels.count == 256 * 256 * 4 else { throw VisibilityReferenceError.failed("evidence size") }
            var data = Data("P6\n256 256\n255\n".utf8)
            data.reserveCapacity(data.count + 256 * 256 * 3)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                data.append(pixels[i + 2]); data.append(pixels[i + 1]); data.append(pixels[i])
            }
            try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        for (prefix, fullImage, culledImage) in [("partial", partialImage, partialCulledImage),
                                                 ("caster", casterImage, casterCulledImage),
                                                 ("offscreen", offImage, offCulledImage),
                                                 ("visible", visibleImage, visibleCulledImage)] {
            try write("\(prefix)-full.ppm", fullImage)
            try write("\(prefix)-culled.ppm", culledImage)
        }
        try write("partial-empty.ppm", emptyImage)
        try write("caster-absent.ppm", noCasterShadow)
        try write("caster-no-shadow.ppm", noShadow)
        print("Saved matched synthetic images to \(directory.path).")
    }
    print("Visibility reference passed. CPU frustum tests only; no GPU culling or presentation claim.")
}
