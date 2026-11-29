import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum ShadowReferenceError: Error, CustomStringConvertible {
    case resource, command, invalid(String)
    var description: String {
        switch self {
        case .resource: "Could not create the bounded shadow reference resources."
        case .command: "The shadow reference GPU command failed."
        case let .invalid(reason): "Shadow reference failed: \(reason)"
        }
    }
}

/// Synthetic offscreen tests of the renderer's actual directional depth and receiver paths.
func runShadowReference() throws {
    let size = 256
    let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                              playerStart: [0, 7], carStart: [1, 2], goal: [1, -32])
    let scene = StreetSimulation(layout: layout).snapshot
    let eye = SIMD3<Float>(0, 2.75, 11.7)
    let forward = simd_normalize(SIMD3<Float>(0, 1.53, 1) - eye)
    let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
    let up = simd_cross(right, forward)
    let pixelOffset = tan(Float.pi / 6) / Float(size)
    let ray = simd_normalize(forward + right * pixelOffset - up * pixelOffset)
    let target = eye + ray * ((9 - eye.z) / ray.z)
    let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
    enum Material { case legacy, textured, scalar, texturedScalar, mapped }
    func makeMesh(casterDistance: Float?, material: Material) throws -> SceneMesh {
        let normal: SIMD3<Float> = [0, 0, 1]
        let tangent: SIMD4<Float>? = material == .mapped ? [1, 0, 0, 1] : nil
        func vertex(_ position: SIMD3<Float>, _ uv: SIMD2<Float>) -> SceneMesh.Vertex {
            SceneMesh.Vertex(position: position, normal: normal, uv: uv, tangent: tangent)
        }
        var vertices = [vertex([-4, -1, 9], [0, 0]), vertex([4, -1, 9], [1, 0]),
                        vertex([4, 6, 9], [1, 1]), vertex([-4, 6, 9], [0, 1])]
        var indices: [UInt16] = [0, 1, 2, 0, 2, 3]
        if let casterDistance {
            let center = target + sun * casterDistance
            let half: Float = casterDistance < 1 ? 0.11 : 0.22
            vertices += [vertex([center.x-half, center.y-half, center.z], [0, 0]),
                         vertex([center.x+half, center.y-half, center.z], [1, 0]),
                         vertex([center.x+half, center.y+half, center.z], [1, 1]),
                         vertex([center.x-half, center.y+half, center.z], [0, 1])]
            indices += [4, 5, 6, 4, 6, 7]
        }
        let factors = (material == .legacy || material == .textured) ? nil : SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.75)
        let baseColor = (material == .textured || material == .texturedScalar)
            ? SceneMesh.BaseColor(width: 1, height: 1, rgba: [220, 190, 160, 255]) : nil
        let normalMap = material == .mapped ? SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 255, 255]) : nil
        guard let mesh = SceneMesh(vertices: vertices, indices: indices, linearColor: [0.5, 0.4, 0.3],
                                   baseColor: baseColor, metallicRoughness: factors, normalMap: normalMap) else {
            throw ShadowReferenceError.invalid("synthetic fixture was rejected")
        }
        return mesh
    }
    func options(_ bias: Float = 0.1, center: SIMD3<Float>? = nil) throws -> StreetDirectionalShadow {
        guard let options = StreetDirectionalShadow(center: center ?? target, radius: 8, biasMeters: bias)
        else { throw ShadowReferenceError.resource }
        return options
    }
    func capture(_ mesh: SceneMesh?, shadow: StreetDirectionalShadow?, palette: StreetInstancedMaterials? = nil,
                 hdr: Bool = false, light: ScenePointLight? = nil) throws -> Data {
        let format: MTLPixelFormat = hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb
        let renderer = try StreetRenderer(color: format, layout: layout, decoration: mesh, pointLight: light,
                                          instancedMaterials: palette, directionalShadow: shadow)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                                                                   width: size, height: size, mipmapped: false)
        descriptor.usage = hdr ? [.renderTarget, .shaderRead] : .renderTarget
        descriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                        width: size, height: size, mipmapped: false)
        depthDescriptor.usage = .renderTarget; depthDescriptor.storageMode = .private
        let stride = size * 4
        guard let color = renderer.device.makeTexture(descriptor: descriptor),
              let depth = renderer.device.makeTexture(descriptor: depthDescriptor),
              let readback = renderer.device.makeBuffer(length: stride * size, options: .storageModeShared),
              let command = renderer.queue.makeCommandBuffer() else { throw ShadowReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard renderer.encode(scene: scene, aspect: 1, pass: pass, command: command) else { throw ShadowReferenceError.resource }
        let output: any MTLTexture
        if hdr {
            let resolvedDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                width: size, height: size, mipmapped: false)
            resolvedDescriptor.usage = .renderTarget; resolvedDescriptor.storageMode = .private
            guard let resolved = renderer.device.makeTexture(descriptor: resolvedDescriptor) else { throw ShadowReferenceError.resource }
            let tone = try ToneMapPass(device: renderer.device)
            guard tone.encode(source: color, output: resolved, command: command) else { throw ShadowReferenceError.resource }
            output = resolved
        } else { output = color }
        guard let blit = command.makeBlitCommandEncoder() else { throw ShadowReferenceError.resource }
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: size, height: size, depth: 1), to: readback, destinationOffset: 0,
                  destinationBytesPerRow: stride, destinationBytesPerImage: stride * size)
        blit.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw ShadowReferenceError.command }
        return Data(bytes: readback.contents(), count: stride * size)
    }
    func rgb(_ data: Data, x: Int = size / 2, y: Int = size / 2) -> [Int] {
        let index = (y * size + x) * 4
        return [Int(data[index + 2]), Int(data[index + 1]), Int(data[index])]
    }
    func maxDelta(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).map { abs($0 - $1) }.max() ?? 0 }
    func darkening(_ lit: [Int], _ shadow: [Int]) -> Int { zip(lit, shadow).map { $0 - $1 }.max() ?? 0 }
    func changedPixels(_ a: Data, _ b: Data) -> Int {
        (0..<(size * size)).reduce(0) { total, pixel in
            let offset = pixel * 4
            return total + ((0..<3).contains { abs(Int(a[offset + $0]) - Int(b[offset + $0])) > 2 } ? 1 : 0)
        }
    }
    let regular = try options()
    let palette = StreetInstancedMaterials(road: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8),
                                           structures: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7),
                                           vehicleBody: SceneMesh.MetallicRoughness(metallic: 0.7, roughness: 0.3))
    for material in [Material.legacy, .textured, .scalar, .texturedScalar, .mapped] {
        let receiver = try makeMesh(casterDistance: nil, material: material)
        let caster = try makeMesh(casterDistance: 1.5, material: material)
        let off = try capture(receiver, shadow: nil)
        let clear = try capture(receiver, shadow: regular)
        let casterOff = try capture(caster, shadow: nil)
        let blocked = try capture(caster, shadow: regular)
        let flatDelta = maxDelta(rgb(off), rgb(clear))
        let flatChanged = changedPixels(off, clear)
        let disabledDelta = maxDelta(rgb(off), rgb(casterOff))
        let shadowDrop = darkening(rgb(casterOff), rgb(blocked))
        let outsideDelta = maxDelta(rgb(casterOff, x: 190), rgb(blocked, x: 190))
        print("\(material) receiver RGB: unshadowed \(rgb(casterOff)), occluded \(rgb(blocked)); flat/disabled/outside deltas \(flatDelta)/\(disabledDelta)/\(outsideDelta); flat changed pixels \(flatChanged).")
        guard flatDelta <= 3, flatChanged <= 16, disabledDelta <= 3, outsideDelta <= 3, shadowDrop >= 8 else {
            throw ShadowReferenceError.invalid("receiver/caster/disabled control did not match for \(material)")
        }
        let mixed = try capture(caster, shadow: regular, palette: palette)
        guard maxDelta(rgb(blocked), rgb(mixed)) <= 2 else {
            throw ShadowReferenceError.invalid("instanced material palette changed decoration shadowing")
        }
        let hdrOff = try capture(caster, shadow: nil, hdr: true)
        let hdrShadow = try capture(caster, shadow: regular, hdr: true)
        let hdrMixed = try capture(caster, shadow: regular, palette: palette, hdr: true)
        guard darkening(rgb(hdrOff), rgb(hdrShadow)) >= 8,
              maxDelta(rgb(hdrShadow), rgb(hdrMixed)) <= 2 else {
            throw ShadowReferenceError.invalid("shadow or palette isolation was lost in HDR resolve")
        }
    }
    let streetOff = try capture(nil, shadow: nil, palette: palette)
    let streetShadow = try capture(nil, shadow: regular, palette: palette)
    let changedStreet = changedPixels(streetOff, streetShadow)
    guard changedStreet >= 30 else { throw ShadowReferenceError.invalid("no instanced street pixels changed with shadows") }
    print("Instanced-material street: \(changedStreet) pixels changed under the shadow pass.")
    let contact = try makeMesh(casterDistance: 0.3, material: .scalar)
    let contactOff = try capture(contact, shadow: nil)
    let contactShadow = try capture(contact, shadow: regular)
    let biased = try capture(contact, shadow: options(0.5))
    print("Contact RGB: unshadowed \(rgb(contactOff)), biased 0.1 m \(rgb(contactShadow)), biased 0.5 m \(rgb(biased)).")
    guard darkening(rgb(contactOff), rgb(contactShadow)) >= 8,
          maxDelta(rgb(contactOff), rgb(biased)) <= 3 else {
        throw ShadowReferenceError.invalid("contact shadow or receiver bias did not match")
    }
    let outsideVolume = try capture(contact, shadow: options(center: [100, 2, 9]))
    guard maxDelta(rgb(contactOff), rgb(outsideVolume)) <= 3 else {
        throw ShadowReferenceError.invalid("outside-volume receiver must remain unshadowed")
    }
    print("Contact, excessive-bias, and outside-volume controls passed.")
    let local = ScenePointLight(position: [target.x, target.y, target.z + 1], linearColor: [1, 1, 1],
                                range: 4, intensity: 8, region: Bounds([-8, -8], [8, 12]))
    guard let local else { throw ShadowReferenceError.resource }
    let localLit = try capture(contact, shadow: regular, light: local)
    guard darkening(rgb(localLit), rgb(contactShadow)) >= 8 else {
        throw ShadowReferenceError.invalid("local point light was incorrectly shadowed by the sun map")
    }
    print("Local point-light contribution remains independent of directional shadowing.")

    // A tracked depth map is reused by multiple command buffers on one queue.
    // Compare three distinct scenes submitted without waits to the serial result.
    func sequence(queued: Bool) throws -> [Data] {
        let mesh = try makeMesh(casterDistance: nil, material: .scalar)
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: mesh,
                                          directionalShadow: regular)
        var commands: [any MTLCommandBuffer] = [], readbacks: [any MTLBuffer] = []
        for x: Float in [-1, 1, 3] {
            var movingScene = scene
            movingScene.car.position = [x, 9.8]
            let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                      width: size, height: size, mipmapped: false)
            colorDesc.usage = .renderTarget; colorDesc.storageMode = .private
            let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                      width: size, height: size, mipmapped: false)
            depthDesc.usage = .renderTarget; depthDesc.storageMode = .private
            guard let color = renderer.device.makeTexture(descriptor: colorDesc),
                  let depth = renderer.device.makeTexture(descriptor: depthDesc),
                  let readback = renderer.device.makeBuffer(length: size * size * 4, options: .storageModeShared),
                  let command = renderer.queue.makeCommandBuffer() else { throw ShadowReferenceError.resource }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = StreetRenderer.sky
            pass.depthAttachment.texture = depth
            pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
            pass.depthAttachment.clearDepth = 1
            guard renderer.encode(scene: movingScene, aspect: 1, pass: pass, command: command),
                  let blit = command.makeBlitCommandEncoder() else { throw ShadowReferenceError.resource }
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: size, height: size, depth: 1), to: readback, destinationOffset: 0,
                      destinationBytesPerRow: size * 4, destinationBytesPerImage: size * size * 4)
            blit.endEncoding(); command.commit()
            if !queued { command.waitUntilCompleted() }
            commands.append(command); readbacks.append(readback)
        }
        for command in commands {
            command.waitUntilCompleted()
            guard command.status == .completed else { throw ShadowReferenceError.command }
        }
        return readbacks.map { Data(bytes: $0.contents(), count: size * size * 4) }
    }
    let serial = try sequence(queued: false), queued = try sequence(queued: true)
    guard serial[0] != serial[1], serial[1] != serial[2], serial == queued else {
        throw ShadowReferenceError.invalid("queued shadow frames differ from distinct serial controls")
    }
    print("Three queued frames with moving casters match distinct serial controls.")

    func time(shadow: StreetDirectionalShadow?) throws -> (FrameStatistics, FrameStatistics) {
        let width = 1280, height = 720, warmup = 10, measured = 120
        let mesh = try makeMesh(casterDistance: 1.5, material: .mapped)
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: mesh,
                                          directionalShadow: shadow)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                            width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget; desc.storageMode = .private
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                  width: width, height: height, mipmapped: false)
        depthDesc.usage = .renderTarget; depthDesc.storageMode = .private
        guard OffscreenFramePlan(width: width, height: height, maximumBufferBytes: renderer.device.maxBufferLength,
                                 budgetBytes: 128 * 1024 * 1024) != nil,
              let color = renderer.device.makeTexture(descriptor: desc),
              let depth = renderer.device.makeTexture(descriptor: depthDesc) else { throw ShadowReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        if shadow != nil {
            guard let otherQueue = renderer.device.makeCommandQueue(), let other = otherQueue.makeCommandBuffer(),
                  !renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: other) else {
                throw ShadowReferenceError.invalid("foreign queue must be rejected for the reusable shadow map")
            }
        }
        var gpu: [Double] = [], wall: [Double] = []
        for index in 0..<(warmup + measured) {
            let start = ProcessInfo.processInfo.systemUptime
            guard let command = renderer.queue.makeCommandBuffer(),
                  renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command) else {
                throw ShadowReferenceError.resource
            }
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed else { throw ShadowReferenceError.command }
            if index >= warmup {
                gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
                wall.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
        }
        guard let gpuStats = FrameStatistics(milliseconds: gpu), let wallStats = FrameStatistics(milliseconds: wall),
              gpuStats.maxMilliseconds > 0 else { throw ShadowReferenceError.command }
        return (gpuStats, wallStats)
    }
    let off = try time(shadow: nil), on = try time(shadow: regular)
    func report(_ name: String, _ a: FrameStatistics, _ b: FrameStatistics) {
        print(String(format: "%@ p50/p95/p99/max ms: %.3f/%.3f/%.3f/%.3f → %.3f/%.3f/%.3f/%.3f", name,
                     a.medianMilliseconds, a.p95Milliseconds, a.p99Milliseconds, a.maxMilliseconds,
                     b.medianMilliseconds, b.p95Milliseconds, b.p99Milliseconds, b.maxMilliseconds))
    }
    print("Equal synthetic geometry, 1280×720; shadow off → one 512×512 depth map; 10 warmups + 120 samples each.")
    report("GPU", off.0, on.0)
    report("CPU submission + GPU wait", off.1, on.1)
    print("Shadow reference passed. Synthetic offscreen only; no cascades, display cadence or 4K claim.")
}
