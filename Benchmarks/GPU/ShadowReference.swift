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
func runShadowReference(evidenceDirectory: URL? = nil, qualityOnly: Bool = false) throws {
    let size = 256
    let motionNames = (0...16).flatMap { index in
        [String(format: "motion-%02d-hard.ppm", index), String(format: "motion-%02d-filtered.ppm", index)]
    }
    let evidenceNames = ["edge-off.ppm", "edge-hard.ppm", "edge-filtered.ppm",
                         "tire-off.ppm", "tire-hard.ppm", "tire-filtered.ppm",
                         "doorway-off.ppm", "doorway-hard.ppm", "doorway-filtered.ppm", "manifest.json"] + motionNames
    if let directory = evidenceDirectory {
        var isDirectory: ObjCBool = false
        guard directory.path.utf8.count <= 4096,
              FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              evidenceNames.allSatisfy({ !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }) else {
            throw ShadowReferenceError.invalid("evidence directory must exist and contain none of the output names")
        }
    }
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
    func makeMesh(casterDistance: Float?, material: Material, casterShift: SIMD2<Float> = .zero,
                  casterHalf: SIMD2<Float>? = nil, translation: SIMD3<Float> = .zero) throws -> SceneMesh {
        let normal: SIMD3<Float> = [0, 0, 1]
        let tangent: SIMD4<Float>? = material == .mapped ? [1, 0, 0, 1] : nil
        func vertex(_ position: SIMD3<Float>, _ uv: SIMD2<Float>) -> SceneMesh.Vertex {
            SceneMesh.Vertex(position: position + translation, normal: normal, uv: uv, tangent: tangent)
        }
        var vertices = [vertex([-4, -1, 9], [0, 0]), vertex([4, -1, 9], [1, 0]),
                        vertex([4, 6, 9], [1, 1]), vertex([-4, 6, 9], [0, 1])]
        var indices: [UInt16] = [0, 1, 2, 0, 2, 3]
        if let casterDistance {
            let center = target + sun * casterDistance + SIMD3(casterShift.x, casterShift.y, 0)
            let half = casterHalf ?? SIMD2<Float>(repeating: casterDistance < 1 ? 0.11 : 0.22)
            vertices += [vertex([center.x-half.x, center.y-half.y, center.z], [0, 0]),
                         vertex([center.x+half.x, center.y-half.y, center.z], [1, 0]),
                         vertex([center.x+half.x, center.y+half.y, center.z], [1, 1]),
                         vertex([center.x-half.x, center.y+half.y, center.z], [0, 1])]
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
    func options(_ bias: Float = 0.1, center: SIMD3<Float>? = nil, radius: Float = 8,
                 filtering: StreetDirectionalShadow.Filtering = .hard) throws -> StreetDirectionalShadow {
        guard let options = StreetDirectionalShadow(center: center ?? target, radius: radius, biasMeters: bias,
                                                     filtering: filtering)
        else { throw ShadowReferenceError.resource }
        return options
    }
    func capture(_ mesh: SceneMesh?, shadow: StreetDirectionalShadow?, palette: StreetInstancedMaterials? = nil,
                 hdr: Bool = false, light: ScenePointLight? = nil, rawHDR: Bool = false,
                 environment: StreetEnvironment? = nil,
                 snapshot: SceneSnapshot? = nil, boxes: BoxSceneSnapshot? = nil, street: StreetLayout? = nil,
                 resolution: Int = 256, cameraCulling: Bool = false) throws -> Data {
        let size = resolution
        let format: MTLPixelFormat = hdr || rawHDR ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb
        let renderer = try StreetRenderer(color: format, layout: street ?? layout, decoration: mesh, pointLight: light,
                                          instancedMaterials: palette, directionalShadow: shadow, environment: environment,
                                          staticFrustumCulling: cameraCulling)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                                                                   width: size, height: size, mipmapped: false)
        descriptor.usage = hdr ? [.renderTarget, .shaderRead] : .renderTarget
        descriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                        width: size, height: size, mipmapped: false)
        depthDescriptor.usage = .renderTarget; depthDescriptor.storageMode = .private
        let stride = size * (rawHDR ? 8 : 4)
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
        let encoded: Bool
        if let boxes {
            encoded = renderer.encode(snapshot: boxes, aspect: 1, pass: pass, command: command)
        } else {
            encoded = renderer.encode(scene: snapshot ?? scene, aspect: 1, pass: pass, command: command)
        }
        guard encoded else { throw ShadowReferenceError.resource }
        let output: any MTLTexture
        if hdr && !rawHDR {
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
    func hdrRed(_ data: Data, _ x: Int, _ y: Int) -> Float {
        let i = (y * size + x) * 8
        return Float(Float16(bitPattern: UInt16(data[i]) | UInt16(data[i + 1]) << 8))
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
    guard let following = StreetDirectionalShadow(center: target, radius: regular.radius, anchor: .viewTarget) else {
        throw ShadowReferenceError.resource
    }
    let lightRight = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), sun))
    var trackedAtStart: Data?
    for distance: Float in [0, 24, -24, 0] {
        let offset = lightRight * distance
        guard let view = BoxSceneSnapshot(eye: eye + offset, target: target + offset, boxes: []) else {
            throw ShadowReferenceError.resource
        }
        let receiver = try makeMesh(casterDistance: nil, material: .scalar, translation: offset)
        let caster = try makeMesh(casterDistance: 10, material: .scalar, casterHalf: [0.5, 0.5],
                                  translation: offset)
        let lit = try capture(caster, shadow: nil, boxes: view)
        let noCaster = try capture(receiver, shadow: nil, boxes: view)
        let fixed = try capture(caster, shadow: regular, boxes: view)
        let tracked = try capture(caster, shadow: following, boxes: view)
        let trackedWithoutCaster = try capture(receiver, shadow: following, boxes: view)
        let fixedDrop = darkening(rgb(lit), rgb(fixed))
        let trackedDrop = darkening(rgb(lit), rgb(tracked))
        print("View-target shadow offset \(distance) m: fixed/follow center darkening \(fixedDrop)/\(trackedDrop), follow changed \(changedPixels(lit, tracked)) pixels.")
        guard lit == noCaster, trackedWithoutCaster == noCaster, trackedDrop > 20,
              distance == 0 ? fixedDrop > 20 : fixed == lit else {
            throw ShadowReferenceError.invalid("view-target coverage or matched caster controls failed")
        }
        if distance == 0 {
            if let trackedAtStart, tracked != trackedAtStart {
                throw ShadowReferenceError.invalid("return to the initial target changed shadow pixels")
            }
            trackedAtStart = tracked
        }
    }
    guard let cascades = StreetDirectionalShadow(center: target, radius: regular.radius, biasMeters: regular.biasMeters,
                                                  anchor: .viewTarget, farRadius: 32),
          let filteredCascades = StreetDirectionalShadow(center: target, radius: regular.radius, biasMeters: regular.biasMeters,
                                                          filtering: .filtered, anchor: .viewTarget, farRadius: 32)
    else { throw ShadowReferenceError.resource }
    let cascadeReceiver = try makeMesh(casterDistance: nil, material: .mapped)
    // This caster is behind the camera, and must be submitted independently of camera visibility.
    let cascadeCaster = try makeMesh(casterDistance: 11, material: .mapped, casterHalf: [0.6, 0.6])
    var nearReference: Data?
    for distance: Float in [0, 5, 6, 7, 8, 9, 10, 16, 26, 50, 0] {
        // Keep the same view ray while sliding the map anchor across the fixed receiver.
        guard let view = BoxSceneSnapshot(eye: eye, target: target + distance * ray, boxes: [])
        else { throw ShadowReferenceError.resource }
        let lit = try capture(cascadeCaster, shadow: nil, boxes: view)
        let noCaster = try capture(cascadeReceiver, shadow: nil, boxes: view)
        let single = try capture(cascadeCaster, shadow: following, boxes: view)
        let layered = try capture(cascadeCaster, shadow: cascades, boxes: view)
        let filtered = try capture(cascadeCaster, shadow: filteredCascades, boxes: view)
        let cleared = try capture(cascadeReceiver, shadow: filteredCascades, boxes: view)
        let singleDrop = darkening(rgb(lit), rgb(single))
        let cascadeDrop = darkening(rgb(lit), rgb(layered))
        let filteredDrop = darkening(rgb(lit), rgb(filtered))
        print("Nested shadows, anchor +\(distance) m: single/hard nested/filtered nested contrast \(singleDrop)/\(cascadeDrop)/\(filteredDrop).")
        guard lit == noCaster, maxDelta(rgb(lit), rgb(cleared)) <= 2,
              distance == 50 ? cascadeDrop <= 2 && filteredDrop <= 2 : cascadeDrop > 20 && filteredDrop > 20,
              distance < 16 || singleDrop <= 2 else {
            throw ShadowReferenceError.invalid("nested coverage or absent-caster control at \(distance) m")
        }
        if distance == 16 {
            let hdrLit = try capture(cascadeCaster, shadow: nil, rawHDR: true, boxes: view)
            let hdrShadow = try capture(cascadeCaster, shadow: filteredCascades, rawHDR: true, boxes: view)
            let hdrClear = try capture(cascadeReceiver, shadow: filteredCascades, rawHDR: true, boxes: view)
            let litRed = hdrRed(hdrLit, size / 2, size / 2)
            let shadowRed = hdrRed(hdrShadow, size / 2, size / 2)
            let clearRed = hdrRed(hdrClear, size / 2, size / 2)
            guard litRed - shadowRed > 0.01, abs(litRed - clearRed) < 0.001 else {
                throw ShadowReferenceError.invalid("wide filtered HDR shadow or absent-caster control")
            }
        }
        if distance == 0 {
            if let nearReference, nearReference != layered {
                throw ShadowReferenceError.invalid("nested return repeated a different image")
            }
            nearReference = layered
        }
    }

    guard let slices = StreetDirectionalShadow.DepthSlices(splitMeters: 8, farMeters: 28),
          let depthCascades = StreetDirectionalShadow(center: target, radius: regular.radius, biasMeters: regular.biasMeters,
                                                       filtering: .filtered, anchor: .cameraDepth(slices))
    else { throw ShadowReferenceError.resource }
    var initialDepthPixels: Data?
    var previousFullContrast: Int?
    for depth: Float in [3, 6, 7.2, 8, 8.8, 12, 20, 24, 27.2, 30, 3] {
        let camera = target - ray * depth
        guard let view = BoxSceneSnapshot(eye: camera, target: target, boxes: []) else {
            throw ShadowReferenceError.resource
        }
        let lit = try capture(cascadeCaster, shadow: nil, boxes: view)
        let cleared = try capture(cascadeReceiver, shadow: depthCascades, boxes: view)
        let shadowed = try capture(cascadeCaster, shadow: depthCascades, boxes: view)
        let contrast = darkening(rgb(lit), rgb(shadowed))
        print("Camera-depth shadows at \(depth) m: center contrast \(contrast).")
        guard maxDelta(rgb(lit), rgb(cleared)) <= 2 else {
            throw ShadowReferenceError.invalid("depth cascade absent-caster control at \(depth) m")
        }
        if depth < 26 {
            guard contrast > 20 else { throw ShadowReferenceError.invalid("lost depth cascade at \(depth) m") }
            previousFullContrast = contrast
        } else if depth < 28 {
            guard let previousFullContrast, contrast > 2, contrast < previousFullContrast else {
                throw ShadowReferenceError.invalid("depth cascade far fade")
            }
        } else if contrast > 2 {
            throw ShadowReferenceError.invalid("shadow persisted beyond camera-depth range")
        }
        if depth == 3 {
            if let initialDepthPixels, initialDepthPixels != shadowed {
                throw ShadowReferenceError.invalid("depth cascade return repeated a different image")
            }
            initialDepthPixels = shadowed
        }
    }

    guard let culledDepth = StreetDirectionalShadow(center: target, radius: regular.radius, biasMeters: regular.biasMeters,
                                                    filtering: .filtered, anchor: .cameraDepth(slices),
                                                    cullStaticCasters: true) else { throw ShadowReferenceError.resource }
    let blocker = target + sun * 7
    let blockerCenter = SIMD2(blocker.x, blocker.z)
    let offCamera = Bounds(blockerCenter - 0.7, blockerCenter + 0.7)
    let occluderStreet = StreetLayout(footprint: layout.footprint, buildings: [offCamera],
                                     playerStart: layout.playerStart, carStart: layout.carStart, goal: layout.goal)
    guard let closeView = BoxSceneSnapshot(eye: eye, target: target, boxes: []) else { throw ShadowReferenceError.resource }
    let emptyView = try capture(cascadeReceiver, shadow: nil, boxes: closeView)
    let noShadow = try capture(cascadeReceiver, shadow: nil, boxes: closeView, street: occluderStreet)
    let complete = try capture(cascadeReceiver, shadow: depthCascades, boxes: closeView, street: occluderStreet)
    let culled = try capture(cascadeReceiver, shadow: culledDepth, boxes: closeView, street: occluderStreet, cameraCulling: true)
    let offCameraDrop = darkening(rgb(noShadow), rgb(culled))
    guard emptyView == noShadow, complete == culled, offCameraDrop > 20 else {
        throw ShadowReferenceError.invalid("off-camera static caster was visible or failed shadow selection (contrast \(offCameraDrop))")
    }
    print("Off-camera static building retained \(offCameraDrop) sRGB codes of center contrast with both cullers enabled.")

    let denseBuildings = (0..<64).map { index in
        let column = index % 8
        let row = index / 8
        let x = Float(column * 7 - 26)
        let z = row < 2 ? Float(5 - row * 12) : Float(-56 - (row - 2) * 8)
        return Bounds([x - 2, z - 2], [x + 2, z + 2])
    }
    let denseStreet = StreetLayout(footprint: Bounds([-35, -102], [35, 24]), buildings: denseBuildings,
                                  playerStart: [0, 0], carStart: [2, -4], goal: [0, -96])
    for shift: Float in [-5, 0, 6] {
        let offset = SIMD3<Float>(shift, 0, -12)
        guard let view = BoxSceneSnapshot(eye: eye + offset, target: target + offset, boxes: []) else {
            throw ShadowReferenceError.resource
        }
        let control = try capture(nil, shadow: depthCascades, boxes: view, street: denseStreet)
        let selected = try capture(nil, shadow: culledDepth, boxes: view, street: denseStreet)
        guard control == selected else { throw ShadowReferenceError.invalid("static casters changed dense-scene output") }
    }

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

    let filtered = try options(filtering: .filtered)
    let flatFiltered = try capture(makeMesh(casterDistance: nil, material: .scalar), shadow: filtered)
    let flatOff = try capture(makeMesh(casterDistance: nil, material: .scalar), shadow: nil)
    guard changedPixels(flatFiltered, flatOff) <= 16 else {
        throw ShadowReferenceError.invalid("filter introduced self-shadow on the clear receiver")
    }
    let edgeMesh = try makeMesh(casterDistance: 1.5, material: .scalar)
    let edgeOff = try capture(edgeMesh, shadow: nil)
    let edgeHard = try capture(edgeMesh, shadow: regular)
    let edgeFiltered = try capture(edgeMesh, shadow: filtered)
    var partial = 0
    var edgePoint: (x: Int, y: Int)?
    for y in 70..<186 {
        for x in 70..<186 {
            let lit = rgb(edgeOff, x: x, y: y)[0]
            let hardDrop = lit - rgb(edgeHard, x: x, y: y)[0]
            let softDrop = lit - rgb(edgeFiltered, x: x, y: y)[0]
            if hardDrop >= 12 && softDrop >= 3 && softDrop <= hardDrop - 3 {
                partial += 1
                if edgePoint == nil { edgePoint = (x, y) }
            }
        }
    }
    guard partial >= 20, let edgePoint else {
        throw ShadowReferenceError.invalid("filtered occluder did not produce partial edge coverage")
    }
    let hdrOff = try capture(edgeMesh, shadow: nil, hdr: true)
    let hdrHard = try capture(edgeMesh, shadow: regular, hdr: true)
    let hdrFiltered = try capture(edgeMesh, shadow: filtered, hdr: true)
    let hdrLit = rgb(hdrOff, x: edgePoint.x, y: edgePoint.y)[0]
    let hdrDark = rgb(hdrHard, x: edgePoint.x, y: edgePoint.y)[0]
    let hdrMiddle = rgb(hdrFiltered, x: edgePoint.x, y: edgePoint.y)[0]
    guard hdrDark + 1 < hdrMiddle && hdrMiddle + 1 < hdrLit else {
        throw ShadowReferenceError.invalid("filtered edge did not survive HDR resolve")
    }
    let edgeWithRoomLight = try capture(edgeMesh, shadow: filtered, light: local)
    guard darkening(rgb(edgeWithRoomLight, x: edgePoint.x, y: edgePoint.y),
                    rgb(edgeFiltered, x: edgePoint.x, y: edgePoint.y)) >= 8 else {
        throw ShadowReferenceError.invalid("filter suppressed the independent local light")
    }
    guard let environment = StreetEnvironment(upperRadiance: [0.6, 0.8, 1.2], lowerRadiance: [0.25, 0.18, 0.12]) else {
        throw ShadowReferenceError.resource
    }
    let hardRaw = try capture(edgeMesh, shadow: regular, rawHDR: true)
    let filteredRaw = try capture(edgeMesh, shadow: filtered, rawHDR: true)
    let litRaw = try capture(edgeMesh, shadow: nil, rawHDR: true)
    let hardEnvironment = try capture(edgeMesh, shadow: regular, rawHDR: true, environment: environment)
    let filteredEnvironment = try capture(edgeMesh, shadow: filtered, rawHDR: true, environment: environment)
    let hardIndirect = hdrRed(hardEnvironment, edgePoint.x, edgePoint.y) - hdrRed(hardRaw, edgePoint.x, edgePoint.y)
    let filteredIndirect = hdrRed(filteredEnvironment, edgePoint.x, edgePoint.y) - hdrRed(filteredRaw, edgePoint.x, edgePoint.y)
    guard hardIndirect > 0.02, abs(hardIndirect - filteredIndirect) <= 0.01 else {
        throw ShadowReferenceError.invalid("filter changed the independent environment contribution")
    }
    var boundedSamples = 0, boundViolations = 0
    for y in 0..<size {
        for x in 0..<size {
            let lit = hdrRed(litRaw, x, y), hard = hdrRed(hardRaw, x, y), soft = hdrRed(filteredRaw, x, y)
            guard lit - hard > 0.02 else { continue }
            boundedSamples += 1
            if soft < hard - 0.01 || soft > hard + (lit - hard) * 0.5 + 0.01 { boundViolations += 1 }
        }
    }
    print("Filtered HDR direct-light bound: \(boundViolations) violations across \(boundedSamples) shadowed samples.")
    guard boundedSamples >= 100, boundViolations == 0 else {
        throw ShadowReferenceError.invalid("filtered direct-light contribution escaped its bound")
    }
    print("Filtered edge: \(partial) partially covered pixels; HDR resolved dark/filtered/lit \(hdrDark)/\(hdrMiddle)/\(hdrLit).")
    let contactFiltered = try capture(contact, shadow: filtered)
    let contactHardDrop = darkening(rgb(contactOff), rgb(contactShadow))
    let contactFilteredDrop = darkening(rgb(contactOff), rgb(contactFiltered))
    let biasFiltered = try capture(contact, shadow: options(0.5, filtering: .filtered))
    print("Near-contact radius 8 hard/filtered drops: \(contactHardDrop)/\(contactFilteredDrop).")
    guard contactFilteredDrop * 4 >= contactHardDrop * 3,
          maxDelta(rgb(contactOff), rgb(biasFiltered)) <= 3 else {
        throw ShadowReferenceError.invalid("filter lost too much near-contact shadow or changed the bias control")
    }
    let wideContact = try makeMesh(casterDistance: 0.5, material: .scalar, casterHalf: [0.22, 0.22])
    let wideContactOff = try capture(wideContact, shadow: nil)
    let largeHard = try capture(wideContact, shadow: options(radius: 24))
    let largeFiltered = try capture(wideContact, shadow: options(radius: 24, filtering: .filtered))
    let largeHardDrop = darkening(rgb(wideContactOff), rgb(largeHard))
    let largeFilteredDrop = darkening(rgb(wideContactOff), rgb(largeFiltered))
    print("Near-contact radius 24 hard/filtered drops: \(largeHardDrop)/\(largeFilteredDrop).")
    guard largeHardDrop >= 8, largeFilteredDrop * 4 >= largeHardDrop * 3 else {
        throw ShadowReferenceError.invalid("filter materially weakened near contact in the wider shadow volume")
    }
    let doorway = try makeMesh(casterDistance: 1.5, material: .scalar, casterHalf: [0.055, 0.55])
    let doorwayOff = try capture(doorway, shadow: nil)
    let doorwayHard = try capture(doorway, shadow: regular)
    let doorwayFiltered = try capture(doorway, shadow: filtered)
    let doorwayHardDrop = darkening(rgb(doorwayOff), rgb(doorwayHard))
    let doorwaySoftDrop = darkening(rgb(doorwayOff), rgb(doorwayFiltered))
    print("Narrow doorway hard/filtered drops: \(doorwayHardDrop)/\(doorwaySoftDrop); clear-side delta \(maxDelta(rgb(doorwayOff, x: 180), rgb(doorwayFiltered, x: 180))).")
    guard doorwayHardDrop >= 8, doorwaySoftDrop * 4 >= doorwayHardDrop * 3,
          maxDelta(rgb(doorwayOff, x: 180), rgb(doorwayFiltered, x: 180)) <= 3 else {
        throw ShadowReferenceError.invalid("narrow doorway-edge occlusion or clear-side control failed")
    }
    let outsideFiltered = try capture(contact, shadow: options(center: [100, 2, 9], filtering: .filtered))
    guard maxDelta(rgb(contactOff), rgb(outsideFiltered)) <= 3 else {
        throw ShadowReferenceError.invalid("filter shadowed an outside-volume receiver")
    }
    print("Near-contact hard/filtered drops: radius 8 \(contactHardDrop)/\(contactFilteredDrop), radius 24 \(largeHardDrop)/\(largeFilteredDrop); narrow doorway \(doorwayHardDrop)/\(doorwaySoftDrop).")

    let shifts = (0...16).map { Float($0) * 0.01 + 0.14 }
    var hardFrames: [Data] = [], filteredFrames: [Data] = [], reverseFrames: [Data] = []
    for shift in shifts {
        let movingCaster = try makeMesh(casterDistance: 1.5, material: .scalar, casterShift: [shift, 0])
        hardFrames.append(try capture(movingCaster, shadow: regular))
        filteredFrames.append(try capture(movingCaster, shadow: filtered))
    }
    for shift in shifts.reversed() {
        let movingCaster = try makeMesh(casterDistance: 1.5, material: .scalar, casterShift: [shift, 0])
        reverseFrames.append(try capture(movingCaster, shadow: filtered))
    }
    func maxStep(_ values: [Int]) -> Int {
        zip(values, values.dropFirst()).map { abs($0 - $1) }.max() ?? 0
    }
    var hardSteps: [Int] = [], filteredSteps: [Int] = []
    for y in 108..<148 {
        for x in 108..<148 {
            let hard = hardFrames.map { rgb($0, x: x, y: y)[0] }
            let soft = filteredFrames.map { rgb($0, x: x, y: y)[0] }
            guard (hard.max() ?? 0) - (hard.min() ?? 0) >= 30 else { continue }
            hardSteps.append(maxStep(hard)); filteredSteps.append(maxStep(soft))
        }
    }
    let improved = zip(hardSteps, filteredSteps).filter { $0.1 * 4 <= $0.0 * 3 }.count
    let worsened = zip(hardSteps, filteredSteps).filter { $0.1 > $0.0 + 3 }.count
    let hardMedian = hardSteps.sorted().dropFirst(hardSteps.count / 2).first ?? 0
    let filteredMedian = filteredSteps.sorted().dropFirst(filteredSteps.count / 2).first ?? 0
    let hardHeldSteps = zip(hardFrames, hardFrames.dropFirst()).filter { $0.0 == $0.1 }.count
    let filteredHeldSteps = zip(filteredFrames, filteredFrames.dropFirst()).filter { $0.0 == $0.1 }.count
    print("Moving caster: \(hardSteps.count) changed receiver pixels; median maximum step \(hardMedian) → \(filteredMedian); improved \(improved), worsened \(worsened); reverse match \(reverseFrames == Array(filteredFrames.reversed())).")
    print("Moving caster identical successive full frames, hard/filtered: \(hardHeldSteps)/\(filteredHeldSteps) of \(shifts.count - 1) steps.")
    guard hardSteps.count >= 30, improved * 5 >= hardSteps.count,
          worsened * 20 <= hardSteps.count, reverseFrames == Array(filteredFrames.reversed()) else {
        throw ShadowReferenceError.invalid("filtered moving edge did not reduce adjacent-sample jumps or reverse deterministically")
    }

    // Inspect the existing synthetic vehicle's wheel contact area, excluding
    // pixels covered by its geometry using a matched no-car control.
    var noCarScene = scene
    noCarScene.car.position = [20, -35]
    guard let carHardOptions = StreetDirectionalShadow(center: [0, 2, 7], radius: 24),
          let carFilteredOptions = StreetDirectionalShadow(center: [0, 2, 7], radius: 24, filtering: .filtered) else {
        throw ShadowReferenceError.resource
    }
    let carSize = 512
    let noCar = try capture(nil, shadow: nil, snapshot: noCarScene, resolution: carSize)
    let carOff = try capture(nil, shadow: nil, snapshot: scene, resolution: carSize)
    let carHard = try capture(nil, shadow: carHardOptions, snapshot: scene, resolution: carSize)
    let carFiltered = try capture(nil, shadow: carFilteredOptions, snapshot: scene, resolution: carSize)
    func red(_ data: Data, x: Int, y: Int, side: Int) -> Int { Int(data[(y * side + x) * 4 + 2]) }
    var tirePixels = 0, tireRetained = 0, tireMaxHardDrop = 0
    for y in 336..<366 {
        for x in 337..<365 {
            let base = red(carOff, x: x, y: y, side: carSize)
            guard abs(base - red(noCar, x: x, y: y, side: carSize)) <= 2 else { continue }
            let hardDrop = base - red(carHard, x: x, y: y, side: carSize)
            let filteredDrop = base - red(carFiltered, x: x, y: y, side: carSize)
            tireMaxHardDrop = max(tireMaxHardDrop, hardDrop)
            if hardDrop >= 5 {
                tirePixels += 1
                if filteredDrop * 4 >= hardDrop * 3 { tireRetained += 1 }
            }
        }
    }
    print("Synthetic vehicle tire vicinity: \(tireRetained)/\(tirePixels) hard-shadow pixels retained ≥75% darkness; max hard drop \(tireMaxHardDrop).")
    guard tirePixels >= 4, tireRetained * 10 >= tirePixels * 9 else {
        throw ShadowReferenceError.invalid("filtered tire-contact region lacked or materially weakened baseline ground shadow")
    }

    // A public synthetic room and doorway exercise real built-in geometry.
    let roomBounds = Bounds([9, -6], [16, 6])
    guard let room = StreetInterior(bounds: roomBounds, doorCenter: 0, doorWidth: 2.2),
          let roomLight = ScenePointLight(position: [11, 2, 0], linearColor: [1, 1, 1], range: 5,
                                         intensity: 8, region: roomBounds),
          let doorHardOptions = StreetDirectionalShadow(center: [7, 2, 5], radius: 24),
          let doorFilteredOptions = StreetDirectionalShadow(center: [7, 2, 5], radius: 24, filtering: .filtered) else {
        throw ShadowReferenceError.resource
    }
    let doorLayout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [roomBounds],
                                  playerStart: [7, 5], carStart: [0, 2], goal: [0, -32], interiors: [0: room])
    let doorScene = StreetSimulation(layout: doorLayout).snapshot
    let doorOff = try capture(nil, shadow: nil, palette: palette, snapshot: doorScene, street: doorLayout)
    let doorHard = try capture(nil, shadow: doorHardOptions, palette: palette, snapshot: doorScene, street: doorLayout)
    let doorSoft = try capture(nil, shadow: doorFilteredOptions, palette: palette, snapshot: doorScene, street: doorLayout)
    func doorDrop(_ image: Data, _ x: Int, _ y: Int) -> Int {
        red(doorOff, x: x, y: y, side: size) - red(image, x: x, y: y, side: size)
    }
    var bounds = [size, size, 0, 0], totalDoorDark = 0
    for y in 0..<size {
        for x in 0..<size where doorDrop(doorHard, x, y) >= 6 {
            totalDoorDark += 1
            bounds = [min(bounds[0], x), min(bounds[1], y), max(bounds[2], x), max(bounds[3], y)]
        }
    }
    var interiorShadow = 0, interiorRetained = 0, doorMaxDrop = 0
    var doorHardTotal = 0, doorSoftTotal = 0, maxLightening = 0, newDarkPixels = 0
    for y in 0..<size {
        for x in 0..<size {
            let hardDrop = doorDrop(doorHard, x, y), softDrop = doorDrop(doorSoft, x, y)
            if hardDrop <= 2 && softDrop >= 5 { newDarkPixels += 1 }
        }
    }
    for y in 100..<190 {
        for x in 145..<210 {
            let hardDrop = doorDrop(doorHard, x, y)
            doorMaxDrop = max(doorMaxDrop, hardDrop)
            guard hardDrop >= 6 else { continue }
            interiorShadow += 1
            let softDrop = doorDrop(doorSoft, x, y)
            doorHardTotal += hardDrop; doorSoftTotal += softDrop
            maxLightening = max(maxLightening, hardDrop - softDrop)
            if softDrop * 4 >= hardDrop * 3 { interiorRetained += 1 }
        }
    }
    print("Synthetic room doorway: \(interiorRetained)/\(interiorShadow) hard-shadow pixels retained ≥75% darkness; max drop \(doorMaxDrop); full-image \(totalDoorDark), bounds \(bounds).")
    print("Doorway ROI summed hard/filtered red-channel darkening \(doorHardTotal)/\(doorSoftTotal); max pixel lightening \(maxLightening); newly dark pixels \(newDarkPixels).")
    guard interiorShadow >= 50, interiorRetained * 10 >= interiorShadow * 9,
          doorSoftTotal * 10 >= doorHardTotal * 9, newDarkPixels == 0 else {
        throw ShadowReferenceError.invalid("doorway interior shadow lost too much coverage")
    }
    let hardDark = try capture(nil, shadow: doorHardOptions, palette: palette, rawHDR: true,
                               snapshot: doorScene, street: doorLayout)
    let hardLit = try capture(nil, shadow: doorHardOptions, palette: palette, light: roomLight, rawHDR: true,
                              snapshot: doorScene, street: doorLayout)
    let softDark = try capture(nil, shadow: doorFilteredOptions, palette: palette, rawHDR: true,
                               snapshot: doorScene, street: doorLayout)
    let softLit = try capture(nil, shadow: doorFilteredOptions, palette: palette, light: roomLight, rawHDR: true,
                              snapshot: doorScene, street: doorLayout)
    var litSamples = 0, maximumLightError: Float = 0
    for y in 100..<190 {
        for x in 145..<210 {
            let hardContribution = hdrRed(hardLit, x, y) - hdrRed(hardDark, x, y)
            let softContribution = hdrRed(softLit, x, y) - hdrRed(softDark, x, y)
            guard hardContribution > 0.02 || softContribution > 0.02 else { continue }
            litSamples += 1
            maximumLightError = max(maximumLightError, abs(hardContribution - softContribution))
        }
    }
    print("Independent synthetic room light: \(litSamples) HDR samples, maximum hard/filtered contribution difference \(maximumLightError).")
    guard litSamples >= 10, maximumLightError <= 0.01 else {
        throw ShadowReferenceError.invalid("room point-light contribution changed with shadow filtering")
    }

    // A tracked depth map is reused by multiple command buffers on one queue.
    // Compare three distinct scenes submitted without waits to the serial result.
    func sequence(shadow: StreetDirectionalShadow, queued: Bool) throws -> [Data] {
        let mesh = try makeMesh(casterDistance: nil, material: .scalar)
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: mesh,
                                          directionalShadow: shadow)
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
    for (name, shadow) in [("single", regular), ("nested", cascades), ("camera-depth", depthCascades)] {
        let serial = try sequence(shadow: shadow, queued: false)
        let queued = try sequence(shadow: shadow, queued: true)
        guard serial[0] != serial[1], serial[1] != serial[2], serial == queued else {
            throw ShadowReferenceError.invalid("queued \(name) shadow frames differ from distinct serial controls")
        }
        print("Three queued \(name) shadow frames with moving casters match distinct serial controls.")
    }

    func writeEvidence() throws {
        guard let directory = evidenceDirectory else { return }
        func writePPM(_ name: String, _ pixels: Data, side: Int) throws {
            guard side == 256 || side == 512, pixels.count == side * side * 4 else { throw ShadowReferenceError.resource }
            var output = Data("P6\n\(side) \(side)\n255\n".utf8)
            output.reserveCapacity(output.count + side * side * 3)
            for index in stride(from: 0, to: pixels.count, by: 4) {
                output.append(pixels[index + 2]); output.append(pixels[index + 1]); output.append(pixels[index])
            }
            try output.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        for (name, pixels, side) in [("edge-off.ppm", edgeOff, size), ("edge-hard.ppm", edgeHard, size),
                                      ("edge-filtered.ppm", edgeFiltered, size),
                                      ("tire-off.ppm", carOff, carSize), ("tire-hard.ppm", carHard, carSize),
                                      ("tire-filtered.ppm", carFiltered, carSize),
                                      ("doorway-off.ppm", doorOff, size), ("doorway-hard.ppm", doorHard, size),
                                      ("doorway-filtered.ppm", doorSoft, size)] {
            try writePPM(name, pixels, side: side)
        }
        for index in shifts.indices {
            try writePPM(String(format: "motion-%02d-hard.ppm", index), hardFrames[index], side: size)
            try writePPM(String(format: "motion-%02d-filtered.ppm", index), filteredFrames[index], side: size)
        }
        let manifest: [String: Any] = ["version": 1, "content": "original synthetic offscreen fixtures",
            "pixelEncoding": "RGB8 sRGB PPM", "edgePixels": [size, size], "tirePixels": [carSize, carSize],
            "doorwayPixels": [size, size], "shadowMap": [512, 512], "filteredMaximumRadiusTexels": 1,
            "motionFrames": shifts.count, "motionPixels": [size, size], "motionStepMeters": 0.01,
            "edgeRadiusMeters": 8, "edgeBiasMeters": 0.1, "tireRadiusMeters": 24,
            "tireBiasMeters": carHardOptions.biasMeters, "doorwayRadiusMeters": 24,
            "doorwayBiasMeters": doorHardOptions.biasMeters]
        let json = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: directory.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
        print("Saved matched synthetic PPM evidence to \(directory.path).")
    }
    if qualityOnly {
        try writeEvidence()
        print("Shadow image quality checks passed. Synthetic offscreen only; timing sweeps were skipped.")
        return
    }

    func time(shadow: StreetDirectionalShadow?, width: Int = 1280, height: Int = 720) throws -> (FrameStatistics, FrameStatistics) {
        let warmup = 10, measured = 120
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
    let off = try time(shadow: nil), on = try time(shadow: regular), filteredOn = try time(shadow: filtered)
    let followingOn = try time(shadow: following)
    let cascades720 = try time(shadow: cascades)
    let following4K = try time(shadow: following, width: 3840, height: 2160)
    let cascades4K = try time(shadow: cascades, width: 3840, height: 2160)
    let nestedFiltered720 = try time(shadow: filteredCascades)
    let nestedFiltered4K = try time(shadow: filteredCascades, width: 3840, height: 2160)
    let depth720 = try time(shadow: depthCascades)
    let depth4K = try time(shadow: depthCascades, width: 3840, height: 2160)
    // Alternate order within each pair to reduce time-dependent GPU clock/load bias.
    // Both paths use the same geometry, pass and output; each renderer keeps its
    // own bounded shadow map, and each submission completes before the next.
    func timeAlternating(first: StreetDirectionalShadow, second: StreetDirectionalShadow,
                         street: StreetLayout, width: Int = 1280, height: Int = 720) throws
        -> (gpu: [FrameStatistics], wall: [FrameStatistics], encode: [FrameStatistics]) {
        let warmup = 10, measured = 120
        let snapshot = StreetSimulation(layout: street).snapshot
        let mesh = try makeMesh(casterDistance: 1.5, material: .mapped)
        let baseline = try StreetRenderer(color: .bgra8Unorm_srgb, layout: street, decoration: mesh, directionalShadow: first)
        let candidate = try StreetRenderer(color: .bgra8Unorm_srgb, layout: street, decoration: mesh, directionalShadow: second)
        let device = baseline.device
        guard device.registryID == candidate.device.registryID,
              OffscreenFramePlan(width: width, height: height, maximumBufferBytes: device.maxBufferLength,
                                 budgetBytes: 128 * 1024 * 1024) != nil else { throw ShadowReferenceError.resource }
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                width: width, height: height, mipmapped: false)
        colorDesc.usage = .renderTarget; colorDesc.storageMode = .private
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                width: width, height: height, mipmapped: false)
        depthDesc.usage = .renderTarget; depthDesc.storageMode = .private
        guard let color = device.makeTexture(descriptor: colorDesc), let depth = device.makeTexture(descriptor: depthDesc)
        else { throw ShadowReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        var gpu = [[Double](), [Double]()]
        var wall = [[Double](), [Double]()]
        var encode = [[Double](), [Double]()]
        for index in 0..<(warmup + measured) {
            let pair = [baseline, candidate]
            for lane in index.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                let renderer = pair[lane]
                let start = ProcessInfo.processInfo.systemUptime
                guard let command = renderer.queue.makeCommandBuffer(),
                      renderer.encode(scene: snapshot, aspect: Float(width) / Float(height), pass: pass, command: command)
                else { throw ShadowReferenceError.resource }
                let encoded = ProcessInfo.processInfo.systemUptime
                command.commit(); command.waitUntilCompleted()
                guard command.status == .completed else { throw ShadowReferenceError.command }
                if index >= warmup {
                    gpu[lane].append((command.gpuEndTime - command.gpuStartTime) * 1000)
                    wall[lane].append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    encode[lane].append((encoded - start) * 1000)
                }
            }
        }
        if second.cullStaticCasters {
            guard let near = candidate.nearShadowCasters, let far = candidate.farShadowCasters,
                  near.usedSelection, far.usedSelection,
                  near.submitted < near.total || far.submitted < far.total else {
                throw ShadowReferenceError.invalid("dense reference removed no static shadow work")
            }
            print("Static casters at \(width)×\(height): near \(near.submitted)/\(near.total) in \(near.drawCalls) draws; far \(far.submitted)/\(far.total) in \(far.drawCalls) draws.")
        }
        func statistics(_ lanes: [[Double]]) throws -> [FrameStatistics] {
            try lanes.map {
                guard let stats = FrameStatistics(milliseconds: $0), stats.maxMilliseconds > 0
                else { throw ShadowReferenceError.command }
                return stats
            }
        }
        return try (statistics(gpu), statistics(wall), statistics(encode))
    }
    let alternating = try timeAlternating(first: regular, second: filtered, street: layout)
    let dense720 = try timeAlternating(first: depthCascades, second: culledDepth, street: denseStreet)
    let dense4K = try timeAlternating(first: depthCascades, second: culledDepth, street: denseStreet, width: 3840, height: 2160)
    func report(_ name: String, _ a: FrameStatistics, _ b: FrameStatistics) {
        print(String(format: "%@ p50/p95/p99/max ms: %.3f/%.3f/%.3f/%.3f → %.3f/%.3f/%.3f/%.3f", name,
                     a.medianMilliseconds, a.p95Milliseconds, a.p99Milliseconds, a.maxMilliseconds,
                     b.medianMilliseconds, b.p95Milliseconds, b.p99Milliseconds, b.maxMilliseconds))
    }
    print("Equal synthetic geometry, 1280×720; shadow off → one 512×512 depth map; 10 warmups + 120 samples each.")
    report("GPU", off.0, on.0)
    report("CPU submission + GPU wait", off.1, on.1)
    print("Same scene and depth map, hard → filtered shadow:")
    report("GPU", on.0, filteredOn.0)
    report("CPU submission + GPU wait", on.1, filteredOn.1)
    print("Same scene and texture size, fixed hard → view-target hard:")
    report("GPU", on.0, followingOn.0)
    report("CPU submission + GPU wait", on.1, followingOn.1)
    print("Same scene, one → two hard maps at 1280×720:")
    report("GPU", followingOn.0, cascades720.0)
    report("CPU submission + GPU wait", followingOn.1, cascades720.1)
    print("Same scene, one → two hard maps at 3840×2160:")
    report("GPU", following4K.0, cascades4K.0)
    report("CPU submission + GPU wait", following4K.1, cascades4K.1)
    print("Same scene, nested filtered → camera-depth filtered at 1280×720:")
    report("GPU", nestedFiltered720.0, depth720.0)
    print("Same scene, nested filtered → camera-depth filtered at 3840×2160:")
    report("GPU", nestedFiltered4K.0, depth4K.0)
    print("Same scene, hard ↔ filtered alternating order; 10 warmup pairs + 120 measured pairs:")
    report("GPU", alternating.gpu[0], alternating.gpu[1])
    report("CPU submission + GPU wait", alternating.wall[0], alternating.wall[1])
    for (size, pair) in [("1280×720", dense720), ("3840×2160", dense4K)] {
        print("64-building scene, all casters ↔ per-map static selection at \(size):")
        report("GPU", pair.gpu[0], pair.gpu[1])
        report("CPU encode", pair.encode[0], pair.encode[1])
        report("CPU submission + GPU wait", pair.wall[0], pair.wall[1])
    }
    try writeEvidence()
    print("Shadow reference passed. Synthetic offscreen only; no display cadence or sustained 4K claim.")
}
