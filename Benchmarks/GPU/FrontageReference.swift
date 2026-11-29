import AegisCore
import AegisMetal
import Foundation
import Metal

private enum FrontageReferenceError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { if case let .failed(s) = self { return "Frontage reference failed: \(s)" }; return "Frontage reference failed" }
}

final class FrontageHarness {
    let renderer: StreetRenderer
    let width: Int, height: Int, stride: Int
    let color: any MTLTexture, depth: any MTLTexture, readback: any MTLBuffer
    let pass: MTLRenderPassDescriptor
    init(material: StreetFrontageMaterial?, layout: StreetLayout = .testStreet,
         width: Int = 512, height: Int = 512, hdr: Bool = false,
         shadow: StreetDirectionalShadow? = nil, environment: StreetEnvironment? = nil,
         palette: StreetInstancedMaterials? = nil, culling: Bool = false,
         decoration: SceneMesh? = nil, pointLight: ScenePointLight? = nil) throws {
        self.width = width; self.height = height; stride = width * (hdr ? 8 : 4)
        renderer = try StreetRenderer(color: hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb, layout: layout,
                                      decoration: decoration, pointLight: pointLight, instancedMaterials: palette,
                                      frontageMaterial: material, directionalShadow: shadow, environment: environment, staticFrustumCulling: culling)
        let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb,
                                                          width: width, height: height, mipmapped: false)
        c.usage = [.renderTarget, .shaderRead]; c.storageMode = .private
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                          width: width, height: height, mipmapped: false)
        d.usage = .renderTarget; d.storageMode = .private
        guard let color = renderer.device.makeTexture(descriptor: c), let depth = renderer.device.makeTexture(descriptor: d),
              let readback = renderer.device.makeBuffer(length: stride * height, options: .storageModeShared) else {
            throw FrontageReferenceError.failed("allocation")
        }
        self.color = color; self.depth = depth; self.readback = readback
        pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth; pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare; pass.depthAttachment.clearDepth = 1
    }
    func resolveHDR() throws -> Data {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget; descriptor.storageMode = .private
        let row = width * 4
        guard let output = renderer.device.makeTexture(descriptor: descriptor),
              let buffer = renderer.device.makeBuffer(length: row * height, options: .storageModeShared),
              let command = renderer.queue.makeCommandBuffer(),
              try ToneMapPass(device: renderer.device).encode(source: color, output: output, command: command),
              let blit = command.makeBlitCommandEncoder() else { throw FrontageReferenceError.failed("HDR resolve") }
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: width, height: height, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: row, destinationBytesPerImage: row * height)
        blit.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw FrontageReferenceError.failed("HDR resolve completion") }
        return Data(bytes: buffer.contents(), count: row * height)
    }
    // Three commands in flight, each with its own readback. The shared color/depth
    // targets and immutable textures use tracked hazards on one command queue.
    func queued(_ scene: SceneSnapshot, queue: any MTLCommandQueue) throws -> [Data] {
        var commands = [any MTLCommandBuffer](), outputs = [any MTLBuffer]()
        for _ in 0..<3 {
            guard let command = queue.makeCommandBuffer(),
                  let buffer = renderer.device.makeBuffer(length: stride * height, options: .storageModeShared),
                  renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command),
                  let blit = command.makeBlitCommandEncoder() else { throw FrontageReferenceError.failed("queued encode") }
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: width, height: height, depth: 1), to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: stride, destinationBytesPerImage: stride * height)
            blit.endEncoding(); command.commit(); commands.append(command); outputs.append(buffer)
        }
        for command in commands {
            command.waitUntilCompleted()
            guard command.status == .completed else { throw FrontageReferenceError.failed("queued completion") }
        }
        return outputs.map { Data(bytes: $0.contents(), count: stride * height) }
    }
    func render(_ scene: SceneSnapshot, copy: Bool = true) throws -> (Data, Double, Double) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let command = renderer.queue.makeCommandBuffer(),
              renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command)
        else { throw FrontageReferenceError.failed("encode") }
        let encoded = ProcessInfo.processInfo.systemUptime
        if copy {
            guard let blit = command.makeBlitCommandEncoder() else { throw FrontageReferenceError.failed("blit") }
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: width, height: height, depth: 1), to: readback, destinationOffset: 0,
                      destinationBytesPerRow: stride, destinationBytesPerImage: stride * height)
            blit.endEncoding()
        }
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw FrontageReferenceError.failed("GPU completion \(String(describing: command.error))") }
        return (copy ? Data(bytes: readback.contents(), count: stride * height) : Data(),
                (command.gpuEndTime - command.gpuStartTime) * 1000, (encoded - start) * 1000)
    }
}

func runFrontageReference(evidenceDirectory: URL? = nil) throws {
    let names = ["front-baseline.ppm", "front-mapped.ppm", "grazing-baseline.ppm", "grazing-mapped.ppm"]
    if let dir = evidenceDirectory {
        var directory: ObjCBool = false
        guard dir.path.utf8.count <= 4096, FileManager.default.fileExists(atPath: dir.path, isDirectory: &directory),
              directory.boolValue, names.allSatisfy({ !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) })
        else { throw FrontageReferenceError.failed("evidence directory must exist and output names must be unused") }
    }
    // Original synthetic mottled plaster-like tile. No imported imagery or scene data.
    var base = [UInt8](), rough = [UInt8]()
    for y in 0..<32 { for x in 0..<32 {
        let wave = ((x * 3 + y * 5) % 13) - 6
        let seam = x == 0 || y == 0
        base += [UInt8(180 + wave - (seam ? 14 : 0)), UInt8(145 + wave), UInt8(115 + wave), 255]
        rough += [0, UInt8(160 + ((x + y) % 4) * 15), 0, 255]
    }}
    func material(index: Int = 5, basePixels: [UInt8] = base, dataPixels: [UInt8] = rough,
                  width: Int = 32, height: Int = 32, tile: StreetFrontageMaterial.Tile? = nil,
                  scale: Float = 2, metal: Float = 1, roughness: Float = 1) throws -> StreetFrontageMaterial {
        guard let color = SceneMesh.BaseColor(width: width, height: height, rgba: basePixels),
              let data = SceneMesh.LinearTexture(width: width, height: height, rgba: dataPixels),
              let factors = SceneMesh.MetallicRoughness(metallic: metal, roughness: roughness),
              let result = StreetFrontageMaterial(buildingIndex: index, baseColor: color, metallicRoughnessMap: data,
                                                   factors: factors, metersPerTile: scale, tile: tile) else {
            throw FrontageReferenceError.failed("fixture validation")
        }
        return result
    }
    let mapped = try material()
    var front = StreetSimulation(layout: .testStreet).snapshot
    front.player.heading = .pi / 2
    var grazing = front; grazing.player.heading = 0
    let baseline = try FrontageHarness(material: nil), candidate = try FrontageHarness(material: mapped)
    let front0 = try baseline.render(front).0, front1 = try candidate.render(front).0
    let grazingCandidate = try FrontageHarness(material: material(index: 4))
    let graze0 = try baseline.render(grazing).0, graze1 = try grazingCandidate.render(grazing).0
    func changed(_ a: Data, _ b: Data) -> Int {
        guard a.count == b.count else { return -1 }
        return stride(from: 0, to: a.count, by: 4).reduce(0) { n, i in n + (a[i..<(i+4)] == b[i..<(i+4)] ? 0 : 1) }
    }
    let frontChanged = changed(front0, front1), grazingChanged = changed(graze0, graze1)
    guard frontChanged > 100, grazingChanged > 20 else {
        throw FrontageReferenceError.failed("selected frontage not visible: front \(frontChanged), grazing \(grazingChanged)")
    }
    // A selected building behind the camera must leave the entire view unchanged.
    let hidden = try FrontageHarness(material: material(index: 0))
    guard try hidden.render(front).0 == front0 else { throw FrontageReferenceError.failed("unselected view changed") }
    var backside = front
    backside.player.position = [24, 7]; backside.player.heading = -.pi / 2
    guard try baseline.render(backside).0 == candidate.render(backside).0 else {
        throw FrontageReferenceError.failed("selected shell back face changed")
    }
    let culled = try FrontageHarness(material: mapped, culling: true)
    let culledControl = try FrontageHarness(material: nil, culling: true)
    guard try culled.render(front).0 == front1, try culledControl.render(front).0 == front0,
          let stats = culled.renderer.visibilityStatistics, let plainStats = culledControl.renderer.visibilityStatistics,
          stats.total == plainStats.total, stats.submitted == plainStats.submitted,
          (plainStats.drawCalls...(plainStats.drawCalls + 2)).contains(stats.drawCalls) else {
        throw FrontageReferenceError.failed("culling pixels or draw statistics")
    }
    // A cropped atlas tile must equal the identical standalone image at all mip levels.
    var atlasColor = [UInt8](), atlasData = [UInt8]()
    for y in 0..<32 {
        for x in 0..<64 {
            if x < 32 { atlasColor += [0, 255, 0, 255]; atlasData += [255, 0, 255, 255] }
            else { let i = (y * 32 + x - 32) * 4; atlasColor += base[i..<i+4]; atlasData += rough[i..<i+4] }
        }
    }
    let region = StreetFrontageMaterial.Tile(x: 32, y: 0, width: 32, height: 32)!
    let atlas = try FrontageHarness(material: material(basePixels: atlasColor, dataPixels: atlasData, width: 64, height: 32, tile: region))
    let atlasGrazing = try FrontageHarness(material: material(index: 4, basePixels: atlasColor, dataPixels: atlasData, width: 64, height: 32, tile: region))
    guard try atlas.render(front).0 == front1, try atlasGrazing.render(grazing).0 == graze1 else {
        throw FrontageReferenceError.failed("atlas isolation or mip mismatch")
    }
    let red = Array(repeating: [UInt8]([230, 30, 20, 255]), count: 32 * 32).flatMap { $0 }
    let redHarness = try FrontageHarness(material: material(basePixels: red))
    let changedBase = try redHarness.render(front).0
    var translated = front; translated.player.position.y += 2
    let movedMapped = try candidate.render(translated).0, movedRed = try redHarness.render(translated).0
    var anchored = 0, mismatch = 0
    for i in stride(from: 0, to: front1.count, by: 4) {
        let r = i..<(i + 4)
        if front1[r] != changedBase[r] && movedMapped[r] != movedRed[r] {
            anchored += 1
            if (0..<3).contains(where: { abs(Int(front1[i + $0]) - Int(movedMapped[i + $0])) > 1 }) { mismatch += 1 }
        }
    }
    guard anchored > 100, mismatch * 100 < anchored else {
        throw FrontageReferenceError.failed("world-anchored repeat after camera shift: \(mismatch)/\(anchored)")
    }
    let smoothData = Array(repeating: [UInt8]([0, 25, 255, 255]), count: 32 * 32).flatMap { $0 }
    let roughData = Array(repeating: [UInt8]([0, 245, 255, 255]), count: 32 * 32).flatMap { $0 }
    let smooth = try FrontageHarness(material: material(dataPixels: smoothData)).render(front).0
    let roughMetal = try FrontageHarness(material: material(dataPixels: roughData)).render(front).0
    let dielectric = try FrontageHarness(material: material(dataPixels: roughData, metal: 0)).render(front).0
    let counts = [changed(front1, changedBase), changed(smooth, roughMetal), changed(roughMetal, dielectric)]
    var unexpected = 0
    for i in stride(from: 0, to: front0.count, by: 4) {
        let r = i..<(i + 4)
        if front0[r] != front1[r] && front1[r] == changedBase[r] && front1[r] == smooth[r]
            && front1[r] == roughMetal[r] && front1[r] == dielectric[r] { unexpected += 1 }
    }
    guard unexpected == 0 else { throw FrontageReferenceError.failed("unselected pixels changed: \(unexpected)") }
    // A separate synthetic room opposite the selected shell must remain unchanged.
    let source = StreetLayout.testStreet
    let room = StreetInterior(bounds: source.buildings[1], doorCenter: -11, doorWidth: 2)!
    let roomLayout = StreetLayout(footprint: source.footprint, buildings: source.buildings,
                                  playerStart: source.playerStart, carStart: source.carStart, goal: source.goal,
                                  interiors: [1: room])
    let roomControl = try FrontageHarness(material: nil, layout: roomLayout).render(grazing).0
    let roomMapped = try FrontageHarness(material: material(index: 4), layout: roomLayout).render(grazing).0
    var roomPixels = 0
    for i in stride(from: 0, to: roomControl.count, by: 4) {
        let r = i..<(i + 4)
        if roomControl[r] != graze0[r] {
            roomPixels += 1
            guard roomControl[r] == roomMapped[r] else { throw FrontageReferenceError.failed("room pixel changed") }
        }
    }
    guard roomPixels > 100 else { throw FrontageReferenceError.failed("room control was not visible") }
    guard let foreign = candidate.renderer.device.makeCommandQueue(),
          try candidate.queued(front, queue: candidate.renderer.queue).allSatisfy({ $0 == front1 }),
          try candidate.queued(front, queue: foreign).allSatisfy({ $0 == front1 }) else {
        throw FrontageReferenceError.failed("queued texture ownership or cross-queue output")
    }
    // A one-texel black/white checker is deliberately subpixel at this distance.
    // Its mip must average sRGB color in linear light, near sRGB 188, not 128.
    var checker = [UInt8](), checkerData = [UInt8]()
    for y in 0..<256 { for x in 0..<256 {
        let value: UInt8 = (x + y).isMultiple(of: 2) ? 0 : 255
        checker += [value, value, value, 255]; checkerData += [0, 200, 0, 255]
    }}
    func gray(_ value: UInt8) throws -> StreetFrontageMaterial {
        try material(index: 4, basePixels: [value, value, value, 255], dataPixels: [0, 200, 0, 255],
                     width: 1, height: 1, scale: 0.25)
    }
    let minified = try FrontageHarness(material: material(index: 4, basePixels: checker, dataPixels: checkerData,
                                                         width: 256, height: 256, scale: 0.25)).render(grazing).0
    let correctGray = try FrontageHarness(material: gray(188)).render(grazing).0
    let wrongGray = try FrontageHarness(material: gray(128)).render(grazing).0
    func colorError(_ a: Data, _ b: Data) -> Int {
        var total = 0
        for pixel in stride(from: 0, to: a.count, by: 4) {
            let red: Int = Int(a[pixel]) - Int(b[pixel])
            let green: Int = Int(a[pixel + 1]) - Int(b[pixel + 1])
            let blue: Int = Int(a[pixel + 2]) - Int(b[pixel + 2])
            total += abs(red) + abs(green) + abs(blue)
        }
        return total
    }
    let mipError = colorError(minified, correctGray), wrongError = colorError(minified, wrongGray)
    guard wrongError > 1000, mipError * 10 < wrongError else {
        throw FrontageReferenceError.failed("minified linear-light mip reference \(mipError)/\(wrongError)")
    }
    let largerTile = try FrontageHarness(material: material(scale: 4)).render(front).0
    guard changed(front1, largerTile) > 100 else { throw FrontageReferenceError.failed("world tile scale") }
    guard counts.allSatisfy({ $0 > 25 }) else { throw FrontageReferenceError.failed("base/roughness/metalness response \(counts)") }
    // All lighting/HDR combinations must compile and render a selected surface.
    let shadow = StreetDirectionalShadow(center: [0, 2, 0], radius: 32)!
    let environment = StreetEnvironment(upperRadiance: [0.5, 0.6, 0.8], lowerRadiance: [0.2, 0.2, 0.2])!
    let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
    for hdr in [false, true] { for shadows in [false, true] { for env in [false, true] {
        let harness = try FrontageHarness(material: mapped, hdr: hdr, shadow: shadows ? shadow : nil,
                                          environment: env ? environment : nil,
                                          palette: StreetInstancedMaterials(structures: factors))
        let result = try harness.render(front).0
        let reference = try FrontageHarness(material: nil, hdr: hdr, shadow: shadows ? shadow : nil,
                                            environment: env ? environment : nil,
                                            palette: StreetInstancedMaterials(structures: factors)).render(front).0
        let hiddenControl = try FrontageHarness(material: material(index: 0), hdr: hdr, shadow: shadows ? shadow : nil,
                                                environment: env ? environment : nil,
                                                palette: StreetInstancedMaterials(structures: factors)).render(front).0
        guard reference == hiddenControl else { throw FrontageReferenceError.failed("unselected lighting variant changed") }
        guard result != reference else { throw FrontageReferenceError.failed("lighting combination had no mapped response") }
        if shadows {
            guard let other = harness.renderer.device.makeCommandQueue(), let command = other.makeCommandBuffer(),
                  !harness.renderer.encode(scene: front, aspect: 1, pass: harness.pass, command: command) else {
                throw FrontageReferenceError.failed("shadow queue rejection")
            }
            guard try harness.queued(front, queue: harness.renderer.queue).allSatisfy({ $0 == result }) else {
                throw FrontageReferenceError.failed("queued shadow output")
            }
        }
    } } }
    let hdrHarness = try FrontageHarness(material: mapped, hdr: true)
    let hdrPixels = try hdrHarness.render(front).0
    let hdrBase = try FrontageHarness(material: nil, hdr: true).render(front).0
    let resolved = try hdrHarness.resolveHDR()
    guard let pixel = (0..<(512 * 512)).first(where: { p in
        hdrPixels[(p * 8)..<(p * 8 + 8)] != hdrBase[(p * 8)..<(p * 8 + 8)]
    }) else { throw FrontageReferenceError.failed("HDR mapped sample") }
    for channel in 0..<3 {
        let offset = pixel * 8 + channel * 2
        let value = Float(Float16(bitPattern: UInt16(hdrPixels[offset]) | (UInt16(hdrPixels[offset + 1]) << 8)))
        guard value.isFinite, value >= 0 else { throw FrontageReferenceError.failed("non-finite HDR sample") }
        let mappedValue = value / (1 + value)
        let srgb = mappedValue <= 0.0031308 ? 12.92 * mappedValue : 1.055 * pow(mappedValue, 1 / 2.4) - 0.055
        let expected = Int((srgb * 255).rounded())
        guard abs(Int(resolved[pixel * 4 + 2 - channel]) - expected) <= 2 else {
            throw FrontageReferenceError.failed("HDR to sRGB resolve")
        }
    }
    if let dir = evidenceDirectory {
        func write(_ name: String, _ pixels: Data) throws {
            var result = Data("P6\n512 512\n255\n".utf8)
            for i in stride(from: 0, to: pixels.count, by: 4) { result.append(pixels[i+2]); result.append(pixels[i+1]); result.append(pixels[i]) }
            try result.write(to: dir.appendingPathComponent(name), options: .withoutOverwriting)
        }
        for (name, pixels) in zip(names, [front0, front1, graze0, graze1]) { try write(name, pixels) }
    }
    print("Frontage pixels changed front/grazing: \(frontChanged)/\(grazingChanged); base/roughness/metalness: \(counts).")
    print("Atlas isolation, tile scaling and world anchor (\(mismatch)/\(anchored) mismatches), \(roomPixels) room pixels, backside, unselected view, culling, queues and eight lighting/HDR variants passed.")
    print("Minified checker error against linear-light/sRGB averages: \(mipError)/\(wrongError); HDR-to-sRGB resolve passed.")
    let control = try FrontageHarness(material: nil, width: 1280, height: 720)
    let treatment = try FrontageHarness(material: mapped, width: 1280, height: 720)
    var gpuA = [Double](), gpuB = [Double](), cpuA = [Double](), cpuB = [Double]()
    for i in 0..<130 {
        let pair = i.isMultiple(of: 2) ? [(control, false), (treatment, true)] : [(treatment, true), (control, false)]
        for (h, enabled) in pair {
            let (_, gpu, cpu) = try h.render(front, copy: false)
            if i >= 10 { if enabled { gpuB.append(gpu); cpuB.append(cpu) } else { gpuA.append(gpu); cpuA.append(cpu) } }
        }
    }
    guard let ga = FrameStatistics(milliseconds: gpuA), let gb = FrameStatistics(milliseconds: gpuB),
          let ca = FrameStatistics(milliseconds: cpuA), let cb = FrameStatistics(milliseconds: cpuB) else {
        throw FrontageReferenceError.failed("timings")
    }
    print(String(format: "1280×720, 10 warmups + 120 alternating pairs: GPU p50/p95 %.4f/%.4f → %.4f/%.4f ms; CPU encode %.4f/%.4f → %.4f/%.4f ms.", ga.medianMilliseconds, ga.p95Milliseconds, gb.medianMilliseconds, gb.p95Milliseconds, ca.medianMilliseconds, ca.p95Milliseconds, cb.medianMilliseconds, cb.p95Milliseconds))
    print("32×32 two-map mip chains: 10,920 logical texture bytes, excluding alignment and transient upload memory. No presentation claim.")
}
