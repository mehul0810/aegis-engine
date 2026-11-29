import AegisCore
import AegisMetal
import Foundation
import Metal

private enum InstancedReferenceError: Error, CustomStringConvertible {
    case resource, command, invalid(String)
    var description: String {
        switch self {
        case .resource: "Could not allocate the bounded instanced reference resources."
        case .command: "The instanced reference GPU command failed."
        case let .invalid(reason): "Instanced reference failed: \(reason)"
        }
    }
}

/// Fixed synthetic street scene: unchanged geometry, camera, colors and lighting across cases.
/// This is an offscreen engineering comparison, not display cadence or production-art proof.
func runInstancedReference() throws {
    let width = 640, height = 360
    let scene = StreetSimulation(layout: .testStreet).snapshot
    guard let road = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.9),
          let wall = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.65),
          let vehicle = SceneMesh.MetallicRoughness(metallic: 0.65, roughness: 0.35),
          let roughVehicle = SceneMesh.MetallicRoughness(metallic: 0.65, roughness: 0.95),
          let dielectricVehicle = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.35) else {
        throw InstancedReferenceError.invalid("reference factors")
    }
    let roadOnly = StreetInstancedMaterials(road: road)
    let wallOnly = StreetInstancedMaterials(structures: wall)
    let vehicleOnly = StreetInstancedMaterials(vehicleBody: vehicle)
    let mixed = StreetInstancedMaterials(road: road, structures: wall, vehicleBody: vehicle)

    func capture(_ options: StreetInstancedMaterials?, hdr: Bool = false, resolve: Bool = false,
                 decoration: SceneMesh? = nil) throws -> Data {
        precondition(!resolve || hdr)
        let format: MTLPixelFormat = hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb
        let renderer = try StreetRenderer(color: format, layout: .testStreet, decoration: decoration,
                                          instancedMaterials: options)
        let device = renderer.device
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                    height: height, mipmapped: false)
        descriptor.usage = resolve ? [.renderTarget, .shaderRead] : .renderTarget
        descriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                         width: width, height: height, mipmapped: false)
        depthDescriptor.usage = .renderTarget
        depthDescriptor.storageMode = .private
        let bytesPerPixel = hdr && !resolve ? 8 : 4
        let stride = width * bytesPerPixel
        guard let color = device.makeTexture(descriptor: descriptor),
              let depth = device.makeTexture(descriptor: depthDescriptor),
              let readback = device.makeBuffer(length: stride * height, options: .storageModeShared),
              let command = renderer.queue.makeCommandBuffer() else { throw InstancedReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command)
        else { throw InstancedReferenceError.resource }
        let output: any MTLTexture
        if resolve {
            let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                              width: width, height: height, mipmapped: false)
            outputDescriptor.usage = .renderTarget
            outputDescriptor.storageMode = .private
            guard let target = device.makeTexture(descriptor: outputDescriptor) else { throw InstancedReferenceError.resource }
            let toneMap = try ToneMapPass(device: device)
            guard toneMap.encode(source: color, output: target, command: command) else { throw InstancedReferenceError.resource }
            output = target
        } else {
            output = color
        }
        guard let blit = command.makeBlitCommandEncoder() else { throw InstancedReferenceError.resource }
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: width, height: height, depth: 1), to: readback, destinationOffset: 0,
                  destinationBytesPerRow: stride, destinationBytesPerImage: stride * height)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw InstancedReferenceError.command }
        return Data(bytes: readback.contents(), count: stride * height)
    }
    func delta(_ a: Data, _ b: Data, _ pixel: Int) -> Int {
        let i = pixel * 4
        return max(abs(Int(a[i]) - Int(b[i])), max(abs(Int(a[i + 1]) - Int(b[i + 1])),
                                                    abs(Int(a[i + 2]) - Int(b[i + 2]))))
    }
    func changed(_ a: Data, _ b: Data) -> Int {
        (0..<(width * height)).reduce(0) { $0 + (delta(a, b, $1) > 2 ? 1 : 0) }
    }

    let baseline = try capture(nil)
    let empty = try capture(StreetInstancedMaterials())
    let roads = try capture(roadOnly)
    let walls = try capture(wallOnly)
    let cars = try capture(vehicleOnly)
    let all = try capture(mixed)
    let rough = try capture(StreetInstancedMaterials(vehicleBody: roughVehicle))
    let dielectric = try capture(StreetInstancedMaterials(vehicleBody: dielectricVehicle))
    guard baseline == empty else { throw InstancedReferenceError.invalid("empty options changed legacy pixels") }
    let counts = [changed(baseline, roads), changed(baseline, walls), changed(baseline, cars)]
    let roughnessPixels = changed(cars, rough), metalnessPixels = changed(cars, dielectric)
    guard counts.allSatisfy({ $0 >= 30 }), roughnessPixels >= 30, metalnessPixels >= 30 else {
        throw InstancedReferenceError.invalid("missing road, structure, metalness or roughness response: \(counts)")
    }
    var isolated = [0, 0, 0]
    var carPixel: Int?
    let separate = [roads, walls, cars]
    for pixel in 0..<(width * height) {
        let groups = (0..<3).filter { delta(baseline, separate[$0], pixel) > 2 }
        guard groups.count <= 1 else { throw InstancedReferenceError.invalid("surface groups overlap at a pixel") }
        if let group = groups.first {
            guard delta(all, separate[group], pixel) <= 1 else {
                throw InstancedReferenceError.invalid("mixed materials did not preserve group \(group)")
            }
            isolated[group] += 1
            if group == 2 && carPixel == nil { carPixel = pixel }
        }
    }
    guard isolated.allSatisfy({ $0 >= 30 }), let samplePixel = carPixel else {
        throw InstancedReferenceError.invalid("insufficient isolated group samples")
    }
    // The instanced palette binding must not leak into decoration shading.
    // This synthetic quad covers the reference view.
    let vertices = [SceneMesh.Vertex(position: [-4, 0, 9], normal: [0, 0, 1]),
                    SceneMesh.Vertex(position: [6, 0, 9], normal: [0, 0, 1]),
                    SceneMesh.Vertex(position: [6, 5, 9], normal: [0, 0, 1]),
                    SceneMesh.Vertex(position: [-4, 5, 9], normal: [0, 0, 1])]
    guard let texture = SceneMesh.BaseColor(width: 1, height: 1, rgba: [255, 255, 255, 255]),
          let legacyProp = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: [0.4, 0.3, 0.2]),
          let texturedProp = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                                       linearColor: [0.4, 0.3, 0.2], baseColor: texture),
          let pbrProp = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: [0.4, 0.3, 0.2],
                                  baseColor: texture, metallicRoughness: vehicle),
          let dataMap = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 140, 180, 255]),
          let normalMap = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [160, 128, 250, 255]),
          let mappedProp = SceneMesh(vertices: vertices.map {
              SceneMesh.Vertex(position: $0.position, normal: $0.normal, uv: $0.uv, tangent: [1, 0, 0, 1])
          }, indices: [0, 1, 2, 0, 2, 3], linearColor: [0.4, 0.3, 0.2], baseColor: texture,
                                     metallicRoughness: vehicle, metallicRoughnessMap: dataMap, normalMap: normalMap) else {
        throw InstancedReferenceError.invalid("invalid synthetic decoration")
    }
    for prop in [legacyProp, texturedProp, pbrProp, mappedProp] {
        let control = try capture(nil, decoration: prop)
        let candidate = try capture(mixed, decoration: prop)
        guard changed(control, candidate) == 0 else {
            throw InstancedReferenceError.invalid("instanced palette changed decoration shading")
        }
    }
    let hdr = try capture(mixed, hdr: true)
    let resolved = try capture(mixed, hdr: true, resolve: true)
    func half(_ pixel: Int, _ channel: Int) -> Float {
        let offset = pixel * 8 + channel * 2
        let bits = UInt16(hdr[offset]) | (UInt16(hdr[offset + 1]) << 8)
        return Float(Float16(bitPattern: bits))
    }
    // Sample the vehicle and a regular grid. The raw attachment is RGBA16Float;
    // resolved output is BGRA8 sRGB after the existing Reinhard pass.
    let samplePixels = [samplePixel] + stride(from: 0, to: width * height, by: 397).map { $0 }
    for pixel in samplePixels {
        for channel in 0..<3 {
            let radiance = half(pixel, channel)
            guard radiance.isFinite && radiance >= 0 else { throw InstancedReferenceError.invalid("nonfinite HDR output") }
            let linear = radiance / (1 + radiance)
            let srgb = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
            let byte = Int(resolved[pixel * 4 + (2 - channel)])
            guard abs(Float(byte) - srgb * 255) <= 2 else { throw InstancedReferenceError.invalid("HDR resolve mismatch") }
        }
    }
    print("Instanced reference changed pixels (road / structure / vehicle): \(counts).")
    print("Mixed groups preserve isolated pixels: \(isolated); empty options match legacy; HDR resolve passed.")
    print("Legacy, textured, PBR and mapped decorations remain unchanged with the instanced palette.")
    print("Vehicle roughness changed \(roughnessPixels) pixels; metalness changed \(metalnessPixels) pixels.")

    func time(_ options: StreetInstancedMaterials?) throws -> (FrameStatistics, FrameStatistics) {
        let w = 1280, h = 720, measured = 120, warmup = 10
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: .testStreet, instancedMaterials: options)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                         width: w, height: h, mipmapped: false)
        depthDescriptor.usage = .renderTarget
        depthDescriptor.storageMode = .private
        guard OffscreenFramePlan(width: w, height: h, maximumBufferBytes: renderer.device.maxBufferLength,
                                 budgetBytes: 128 * 1024 * 1024, hdr: false) != nil,
              let color = renderer.device.makeTexture(descriptor: descriptor),
              let depth = renderer.device.makeTexture(descriptor: depthDescriptor) else { throw InstancedReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        var gpu: [Double] = [], wall: [Double] = []
        gpu.reserveCapacity(measured); wall.reserveCapacity(measured)
        for index in 0..<(warmup + measured) {
            let start = ProcessInfo.processInfo.systemUptime
            guard let command = renderer.queue.makeCommandBuffer(),
                  renderer.encode(scene: scene, aspect: Float(w) / Float(h), pass: pass, command: command)
            else { throw InstancedReferenceError.resource }
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed else { throw InstancedReferenceError.command }
            if index >= warmup {
                wall.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
            }
        }
        guard let gpuStats = FrameStatistics(milliseconds: gpu), let wallStats = FrameStatistics(milliseconds: wall),
              gpuStats.maxMilliseconds > 0 else { throw InstancedReferenceError.command }
        return (gpuStats, wallStats)
    }
    let old = try time(nil)
    let new = try time(mixed)
    func report(_ label: String, _ before: FrameStatistics, _ after: FrameStatistics) {
        print(String(format: "%@ p50/p95/p99/max ms: %.3f/%.3f/%.3f/%.3f → %.3f/%.3f/%.3f/%.3f", label,
                     before.medianMilliseconds, before.p95Milliseconds, before.p99Milliseconds, before.maxMilliseconds,
                     after.medianMilliseconds, after.p95Milliseconds, after.p99Milliseconds, after.maxMilliseconds))
    }
    print("Equal-workload synthetic offscreen comparison: 1280×720, 10 warmups + 120 samples each.")
    report("GPU", old.0, new.0)
    report("CPU submission + GPU wait", old.1, new.1)
    print("Instanced reference passed. No display cadence, thermal, production-art or 4K claim.")
}
