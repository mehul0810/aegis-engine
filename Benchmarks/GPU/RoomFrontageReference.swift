import AegisCore
import AegisMetal
import Foundation
import simd

private enum RoomFrontageError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { if case let .failed(message) = self { return "Room frontage reference failed: \(message)" }; return "Room frontage reference failed" }
}

// Original procedural room and panels only. No application or production assets.
func runRoomFrontageReference(evidenceDirectory: URL? = nil) throws {
    let size = 256
    let names = ["east", "west"].flatMap { side in
        ["entry-far", "entry-near", "exit-far", "exit-near"].flatMap { pose in
            ["\(side)-\(pose)-baseline.ppm", "\(side)-\(pose)-mapped.ppm"]
        }
    }
    if let dir = evidenceDirectory {
        var isDirectory: ObjCBool = false
        guard dir.path.utf8.count <= 4096, FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              (names + ["manifest.json"]).allSatisfy({ !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) })
        else { throw RoomFrontageError.failed("evidence directory must exist and have no matching output names") }
    }
    func material(_ color: [UInt8]) throws -> StreetFrontageMaterial {
        guard let base = SceneMesh.BaseColor(width: 1, height: 1, rgba: color),
              let map = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 210, 0, 255]),
              let factors = SceneMesh.MetallicRoughness(metallic: 1, roughness: 1),
              let result = StreetFrontageMaterial(buildingIndex: 0, baseColor: base, metallicRoughnessMap: map,
                                                  factors: factors, metersPerTile: 2) else {
            throw RoomFrontageError.failed("invalid synthetic material")
        }
        return result
    }
    let primary = try material([200, 100, 45, 255]), contrast = try material([30, 195, 220, 255])
    func panel(side: Float, entry: Bool) throws -> SceneMesh {
        let x: Float = side * (entry ? 14 : 3)
        let normal: SIMD3<Float> = [side * (entry ? -1 : 1), 0, 0]
        let vertices = [SceneMesh.Vertex(position: [x, 0.4, -0.8], normal: normal),
                        SceneMesh.Vertex(position: [x, 0.4, 0.8], normal: normal),
                        SceneMesh.Vertex(position: [x, 2.5, 0.8], normal: normal),
                        SceneMesh.Vertex(position: [x, 2.5, -0.8], normal: normal)]
        guard let mesh = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: [0.05, 0.9, 0.12])
        else { throw RoomFrontageError.failed("invalid synthetic through-door panel") }
        return mesh
    }
    func changed(_ a: Data, _ b: Data, bytesPerPixel: Int = 4) -> Int {
        guard a.count == b.count else { return -1 }
        return stride(from: 0, to: a.count, by: bytesPerPixel).reduce(0) { count, i in
            count + (a[i..<(i + bytesPerPixel)] == b[i..<(i + bytesPerPixel)] ? 0 : 1)
        }
    }
    func project(eye: SIMD3<Float>, target: SIMD3<Float>, world: SIMD3<Float>) -> Int? {
        let forward = simd_normalize(target - eye)
        let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
        let up = simd_cross(right, forward)
        let point = world - eye
        let depth = simd_dot(point, forward)
        guard depth > 0 else { return nil }
        let scale = depth * tan(Float.pi / 6)
        let x = Int(((simd_dot(point, right) / scale) + 1) * Float(size) / 2)
        let y = Int((1 - (simd_dot(point, up) / scale)) * Float(size) / 2)
        guard (0..<size).contains(x), (0..<size).contains(y) else { return nil }
        return y * size + x
    }
    func projectedPixel(side: Float, z: Float, height: Float) -> Int? {
        // Independent projection of the known far-entry eye and target.
        project(eye: [side * (4 - 4.7), 2.75, 0], target: [side * (4 + 6), 1.53, 0],
                world: [side * 9, height, z])
    }
    var images: [String: Data] = [:]
    var report: [String: Any] = [:]
    for (name, side): (String, Float) in [("east", 1), ("west", -1)] {
        let bounds = side > 0 ? Bounds([9, -6], [16, 6]) : Bounds([-16, -6], [-9, 6])
        guard let room = StreetInterior(bounds: bounds, doorCenter: 0, doorWidth: 2.2) else {
            throw RoomFrontageError.failed("invalid room")
        }
        let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [bounds],
                                  playerStart: [side * 4, 0], carStart: [-20, 14], goal: [0, -32], interiors: [0: room])
        var initial = StreetSimulation(layout: layout).snapshot
        initial.car.position = [-20, 14]
        let light = ScenePointLight(position: [side * 11.5, 2, 0], linearColor: [1, 1, 1],
                                    range: 5, intensity: 8, region: bounds)!
        var sideReport: [String: Any] = [:]
        for entry in [true, false] {
            let label = entry ? "entry" : "exit"
            let marker = try panel(side: side, entry: entry)
            let base = try FrontageHarness(material: nil, layout: layout, width: size, height: size, decoration: marker, pointLight: light)
            let mapped = try FrontageHarness(material: primary, layout: layout, width: size, height: size, decoration: marker, pointLight: light)
            let alternate = try FrontageHarness(material: contrast, layout: layout, width: size, height: size, decoration: marker, pointLight: light)
            let noMarker = try FrontageHarness(material: nil, layout: layout, width: size, height: size, pointLight: light)
            let distances: [Float] = entry ? [4, 6, 8, 10, 12] : [12, 10, 8, 6, 4]
            var values: [[String: Int]] = []
            for distance in distances {
                var scene = initial
                scene.player.position = [side * distance, 0]
                scene.player.heading = side * (entry ? .pi / 2 : -.pi / 2)
                let baseline = try base.render(scene).0, textured = try mapped.render(scene).0
                let opposite = try alternate.render(scene).0, absent = try noMarker.render(scene).0
                let surfacePixels = changed(baseline, textured), objectPixels = changed(baseline, absent)
                var objectChanged = 0, unexplained = 0
                for i in stride(from: 0, to: baseline.count, by: 4) {
                    let r = i..<(i + 4)
                    if baseline[r] != absent[r] && baseline[r] != textured[r] { objectChanged += 1 }
                    if baseline[r] != textured[r] && textured[r] == opposite[r] { unexplained += 1 }
                }
                guard objectChanged == 0, unexplained == 0 else {
                    throw RoomFrontageError.failed("\(name) \(label) \(distance): object changed \(objectChanged), non-front changes \(unexplained)")
                }
                values.append(["playerXAbsMeters": Int(distance), "mappedPixels": surfacePixels, "throughDoorObjectPixels": objectPixels])
                let snapshotName: String?
                if entry && distance == 4 { snapshotName = "entry-far" }
                else if entry && distance == 8 { snapshotName = "entry-near" }
                else if !entry && distance == 12 { snapshotName = "exit-far" }
                else if !entry && distance == 8 { snapshotName = "exit-near" }
                else { snapshotName = nil }
                if let snapshotName {
                    guard objectPixels > 20 else { throw RoomFrontageError.failed("\(name) \(snapshotName): object not visible through opening (\(objectPixels))") }
                    images["\(name)-\(snapshotName)-baseline.ppm"] = baseline
                    images["\(name)-\(snapshotName)-mapped.ppm"] = textured
                }
                if entry && distance == 4 {
                    for (z, y, role): (Float, Float, String) in [(-3, 1.6, "lower wall"), (3, 1.6, "upper wall"), (0, 3.1, "lintel")] {
                        guard let p = projectedPixel(side: side, z: z, height: y),
                              baseline[(p*4)..<(p*4+4)] != textured[(p*4)..<(p*4+4)] else {
                            throw RoomFrontageError.failed("\(name) \(role) not mapped at projected sample")
                        }
                    }
                }
            }
            sideReport[label] = values
            print("\(name) \(label) [player |x| in metres, mapped pixels, through-door object pixels]: \(values)")
        }
        // Exercise real culling, shadow, local-light and HDR variants on the
        // same geometry. The through-door marker is an independent control.
        let marker = try panel(side: side, entry: true)
        let exitMarker = try panel(side: side, entry: false)
        var entryScene = initial
        entryScene.player.position = [side * 4, 0]; entryScene.player.heading = side * .pi / 2
        var exitScene = initial
        exitScene.player.position = [side * 12, 0]; exitScene.player.heading = -side * .pi / 2
        let noLight = try FrontageHarness(material: nil, layout: layout, width: size, height: size, decoration: marker)
        let withLight = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                            decoration: marker, pointLight: light)
        let noMarkerLit = try FrontageHarness(material: nil, layout: layout, width: size, height: size, pointLight: light)
        let darkImage = try noLight.render(entryScene).0, litImage = try withLight.render(entryScene).0
        let absentLitImage = try noMarkerLit.render(entryScene).0
        let lightResponse = changed(darkImage, litImage)
        var lightOnMarker = 0
        for i in stride(from: 0, to: litImage.count, by: 4) {
            let range = i..<(i + 4)
            if litImage[range] != absentLitImage[range] && litImage[range] != darkImage[range] { lightOnMarker += 1 }
        }
        guard lightResponse > 50, lightOnMarker > 20 else {
            throw RoomFrontageError.failed("\(name) local-light control absent: \(lightResponse) total, \(lightOnMarker) on marker")
        }
        var variantReport: [[String: Any]] = []
        for mode in 0..<3 {
            let shadow: StreetDirectionalShadow?
            if mode == 0 { shadow = nil }
            else {
                shadow = StreetDirectionalShadow(center: [side * 9, 2, 0], radius: 24,
                                                  filtering: mode == 1 ? .hard : .filtered)!
            }
            for hdr in [false, true] {
                let bpp = hdr ? 8 : 4
                let reference = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                    hdr: hdr, shadow: shadow, decoration: marker, pointLight: light)
                let mapped = try FrontageHarness(material: primary, layout: layout, width: size, height: size,
                                                 hdr: hdr, shadow: shadow, decoration: marker, pointLight: light)
                let alternate = try FrontageHarness(material: contrast, layout: layout, width: size, height: size,
                                                    hdr: hdr, shadow: shadow, decoration: marker, pointLight: light)
                let absent = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                 hdr: hdr, shadow: shadow, pointLight: light)
                let culled = try FrontageHarness(material: primary, layout: layout, width: size, height: size,
                                                 hdr: hdr, shadow: shadow, culling: true, decoration: marker, pointLight: light)
                let culledBase = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                     hdr: hdr, shadow: shadow, culling: true, decoration: marker, pointLight: light)
                let baseImage = try reference.render(entryScene).0, mappedImage = try mapped.render(entryScene).0
                let alternateImage = try alternate.render(entryScene).0, absentImage = try absent.render(entryScene).0
                guard try culled.render(entryScene).0 == mappedImage, try culledBase.render(entryScene).0 == baseImage,
                      let mappedStats = culled.renderer.visibilityStatistics,
                      let baseStats = culledBase.renderer.visibilityStatistics,
                      mappedStats.total == baseStats.total, mappedStats.submitted == baseStats.submitted,
                      (baseStats.drawCalls...(baseStats.drawCalls + 4)).contains(mappedStats.drawCalls) else {
                    throw RoomFrontageError.failed("\(name) mode \(mode) HDR \(hdr): culling pixels or draw statistics changed")
                }
                let mappedCount = changed(baseImage, mappedImage, bytesPerPixel: bpp)
                let markerCount = changed(baseImage, absentImage, bytesPerPixel: bpp)
                var objectChanges = 0, outsideChanges = 0
                for i in stride(from: 0, to: baseImage.count, by: bpp) {
                    let r = i..<(i + bpp)
                    if baseImage[r] != absentImage[r] && baseImage[r] != mappedImage[r] { objectChanges += 1 }
                    if baseImage[r] != mappedImage[r] && mappedImage[r] == alternateImage[r] { outsideChanges += 1 }
                }
                guard mappedCount > 100, markerCount > 20, objectChanges == 0, outsideChanges == 0 else {
                    throw RoomFrontageError.failed("\(name) mode \(mode) HDR \(hdr): mapped \(mappedCount), marker \(markerCount), marker changes \(objectChanges), other \(outsideChanges)")
                }
                if hdr {
                    let referenceSDR = try reference.resolveHDR(), mappedSDR = try mapped.resolveHDR()
                    for p in 0..<(size * size) {
                        let raw = (p * 8)..<(p * 8 + 8), rgb = (p * 4)..<(p * 4 + 4)
                        if baseImage[raw] != absentImage[raw] && referenceSDR[rgb] != mappedSDR[rgb] {
                            throw RoomFrontageError.failed("\(name) HDR resolve changed the through-door marker")
                        }
                    }
                }
                let exitBase = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                    hdr: hdr, shadow: shadow, decoration: exitMarker, pointLight: light)
                let exitMapped = try FrontageHarness(material: primary, layout: layout, width: size, height: size,
                                                    hdr: hdr, shadow: shadow, decoration: exitMarker, pointLight: light)
                let exitAbsent = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                     hdr: hdr, shadow: shadow, pointLight: light)
                let exitCulled = try FrontageHarness(material: primary, layout: layout, width: size, height: size,
                                                     hdr: hdr, shadow: shadow, culling: true,
                                                     decoration: exitMarker, pointLight: light)
                let exitBaseImage = try exitBase.render(exitScene).0, exitMappedImage = try exitMapped.render(exitScene).0
                let exitAbsentImage = try exitAbsent.render(exitScene).0
                let exitMarkerCount = changed(exitBaseImage, exitAbsentImage, bytesPerPixel: bpp)
                guard exitMarkerCount > 20, exitBaseImage == exitMappedImage,
                      try exitCulled.render(exitScene).0 == exitMappedImage else {
                    throw RoomFrontageError.failed("\(name) exit mode \(mode) HDR \(hdr): marker \(exitMarkerCount), changed interior or culling")
                }
                if hdr {
                    guard try exitBase.resolveHDR() == exitMapped.resolveHDR() else {
                        throw RoomFrontageError.failed("\(name) exit HDR resolve changed interior")
                    }
                }
                var variant: [String: Any] = ["shadowMode": mode, "hdr": hdr, "mappedPixels": mappedCount,
                                              "entryObjectPixels": markerCount, "exitObjectPixels": exitMarkerCount]
                if !hdr && mode != 0 {
                    let shadowResponse = changed(litImage, baseImage)
                    guard shadowResponse >= 20 else {
                        throw RoomFrontageError.failed("\(name) shadow mode \(mode) had no visible response")
                    }
                    variant["shadowChangedPixels"] = shadowResponse
                }
                variantReport.append(variant)
            }
        }
        // The regular material palette and analytic environment must coexist
        // with selected room parts; interior-facing pixels stay byte-identical.
        let wallFactors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
        let palette = StreetInstancedMaterials(structures: wallFactors)
        let environment = StreetEnvironment(upperRadiance: [0.6, 0.8, 1.2], lowerRadiance: [0.25, 0.18, 0.12])!
        for hdr in [false, true] {
            for shadows in [false, true] {
                let shadow = shadows ? StreetDirectionalShadow(center: [side * 9, 2, 0], radius: 24,
                                                                 filtering: .filtered) : nil
                let reference = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                    hdr: hdr, shadow: shadow, environment: environment, palette: palette,
                                                    decoration: marker, pointLight: light)
                let mapped = try FrontageHarness(material: primary, layout: layout, width: size, height: size,
                                                 hdr: hdr, shadow: shadow, environment: environment, palette: palette,
                                                 decoration: marker, pointLight: light)
                let contrastCase = try FrontageHarness(material: contrast, layout: layout, width: size, height: size,
                                                       hdr: hdr, shadow: shadow, environment: environment, palette: palette,
                                                       decoration: marker, pointLight: light)
                let a = try reference.render(entryScene).0, b = try mapped.render(entryScene).0
                let c = try contrastCase.render(entryScene).0
                let bpp = hdr ? 8 : 4
                let differences = changed(a, b, bytesPerPixel: bpp)
                var unexpected = 0
                for i in stride(from: 0, to: a.count, by: bpp) {
                    let range = i..<(i + bpp)
                    if a[range] != b[range] && b[range] == c[range] { unexpected += 1 }
                }
                guard differences > 100, unexpected == 0 else {
                    throw RoomFrontageError.failed("\(name) palette/environment entry differs outside frontage: \(unexpected)")
                }
                let exitReference = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                        hdr: hdr, shadow: shadow, environment: environment, palette: palette,
                                                        decoration: exitMarker, pointLight: light)
                let exitMapped = try FrontageHarness(material: primary, layout: layout, width: size, height: size,
                                                     hdr: hdr, shadow: shadow, environment: environment, palette: palette,
                                                     decoration: exitMarker, pointLight: light)
                guard try exitReference.render(exitScene).0 == exitMapped.render(exitScene).0 else {
                    throw RoomFrontageError.failed("\(name) palette/environment changed interior pixels")
                }
            }
        }
        // Look through the doorway from both oblique sides. Independently
        // project a point on the thin end face of each street wall and verify
        // that it remains legacy-shaded while the frontage changes.
        var revealChecks = 0
        for offset: Float in [-0.8, 0.8] {
            let heading = atan2(side * 5, offset)
            let forward = SIMD2<Float>(sin(heading), -cos(heading))
            var oblique = initial
            oblique.player.position = [side * 4, offset]; oblique.player.heading = heading
            let reference = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                decoration: marker, pointLight: light)
            let mapped = try FrontageHarness(material: primary, layout: layout, width: size, height: size,
                                             decoration: marker, pointLight: light)
            let alternate = try FrontageHarness(material: contrast, layout: layout, width: size, height: size,
                                                decoration: marker, pointLight: light)
            let structureControl = try FrontageHarness(material: nil, layout: layout, width: size, height: size,
                                                       palette: palette, decoration: marker, pointLight: light)
            let referenceImage = try reference.render(oblique).0, mappedImage = try mapped.render(oblique).0
            let alternateImage = try alternate.render(oblique).0, structureImage = try structureControl.render(oblique).0
            guard changed(referenceImage, mappedImage) > 100 else { throw RoomFrontageError.failed("\(name) oblique frontage absent") }
            for i in stride(from: 0, to: referenceImage.count, by: 4) {
                let range = i..<(i + 4)
                if referenceImage[range] != mappedImage[range] && mappedImage[range] == alternateImage[range] {
                    throw RoomFrontageError.failed("\(name) oblique view changed an unrelated face")
                }
            }
            let eye = SIMD3<Float>(side * 4 - forward.x * 4.7, 2.75, offset - forward.y * 4.7)
            let target = SIMD3<Float>(side * 4 + forward.x * 6, 1.53, offset + forward.y * 6)
            let revealZ: Float = offset > 0 ? -1.1 : 1.1
            guard let pixel = project(eye: eye, target: target, world: [side * 9.12, 1.5, revealZ]),
                  referenceImage[(pixel * 4)..<(pixel * 4 + 4)] != structureImage[(pixel * 4)..<(pixel * 4 + 4)],
                  referenceImage[(pixel * 4)..<(pixel * 4 + 4)] == mappedImage[(pixel * 4)..<(pixel * 4 + 4)] else {
                throw RoomFrontageError.failed("\(name) doorway reveal face changed at offset \(offset)")
            }
            revealChecks += 1
        }
        sideReport["obliqueRevealChecks"] = revealChecks
        sideReport["paletteEnvironmentVariants"] = 4
        sideReport["lightChangedPixels"] = lightResponse
        sideReport["lightOnMarkerPixels"] = lightOnMarker
        sideReport["variants"] = variantReport
        report[name] = sideReport
        print("\(name) variants: \(variantReport); local-light changed \(lightResponse) pixels (\(lightOnMarker) on marker); culling and marker controls match.")
    }
    // Equal-workload serial offscreen timing; texture upload and mip work are outside this loop.
    let perfBounds = Bounds([9, -6], [16, 6])
    let perfRoom = StreetInterior(bounds: perfBounds, doorCenter: 0, doorWidth: 2.2)!
    let perfLayout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [perfBounds],
                                  playerStart: [4, 0], carStart: [-20, 14], goal: [0, -32], interiors: [0: perfRoom])
    var perfScene = StreetSimulation(layout: perfLayout).snapshot
    perfScene.player.heading = .pi / 2
    let perfMarker = try panel(side: 1, entry: true)
    let perfBase = try FrontageHarness(material: nil, layout: perfLayout, width: 1280, height: 720, decoration: perfMarker)
    let perfMapped = try FrontageHarness(material: primary, layout: perfLayout, width: 1280, height: 720, decoration: perfMarker)
    var gpuA = [Double](), gpuB = [Double](), cpuA = [Double](), cpuB = [Double]()
    for i in 0..<130 {
        let pair = i.isMultiple(of: 2) ? [(perfBase, false), (perfMapped, true)] : [(perfMapped, true), (perfBase, false)]
        for (harness, enabled) in pair {
            let (_, gpu, cpu) = try harness.render(perfScene, copy: false)
            if i >= 10 { if enabled { gpuB.append(gpu); cpuB.append(cpu) } else { gpuA.append(gpu); cpuA.append(cpu) } }
        }
    }
    guard let ga = FrameStatistics(milliseconds: gpuA), let gb = FrameStatistics(milliseconds: gpuB),
          let ca = FrameStatistics(milliseconds: cpuA), let cb = FrameStatistics(milliseconds: cpuB) else {
        throw RoomFrontageError.failed("room timings")
    }
    print(String(format: "1280×720 room, 10 warmups + 120 alternating pairs: GPU p50/p95 %.4f/%.4f → %.4f/%.4f ms; CPU encode %.4f/%.4f → %.4f/%.4f ms.", ga.medianMilliseconds, ga.p95Milliseconds, gb.medianMilliseconds, gb.p95Milliseconds, ca.medianMilliseconds, ca.p95Milliseconds, cb.medianMilliseconds, cb.p95Milliseconds))
    report["timing"] = ["width": 1280, "height": 720, "warmupPairs": 10, "samplePairs": 120,
                         "gpuBaseP50ms": ga.medianMilliseconds, "gpuMappedP50ms": gb.medianMilliseconds,
                         "gpuBaseP95ms": ga.p95Milliseconds, "gpuMappedP95ms": gb.p95Milliseconds,
                         "cpuBaseP50ms": ca.medianMilliseconds, "cpuMappedP50ms": cb.medianMilliseconds,
                         "cpuBaseP95ms": ca.p95Milliseconds, "cpuMappedP95ms": cb.p95Milliseconds]
    if let directory = evidenceDirectory {
        for name in names {
            guard let pixels = images[name], pixels.count == size * size * 4 else { throw RoomFrontageError.failed("missing evidence \(name)") }
            var ppm = Data("P6\n\(size) \(size)\n255\n".utf8)
            for i in stride(from: 0, to: pixels.count, by: 4) { ppm.append(pixels[i+2]); ppm.append(pixels[i+1]); ppm.append(pixels[i]) }
            try ppm.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
    }
    print("Room frontage reference passed: both sides, projected wall/lintel samples, doorway markers and entry/exit views; no presentation claim.")
}
