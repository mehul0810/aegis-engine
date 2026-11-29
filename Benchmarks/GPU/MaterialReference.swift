import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum MaterialReferenceError: Error, CustomStringConvertible {
    case resource, command, invalid(String)
    var description: String {
        switch self {
        case .resource: "Could not allocate the bounded material reference resources."
        case .command: "The material reference GPU command failed."
        case let .invalid(reason): "Material reference failed: \(reason)"
        }
    }
}

/// Render the real decoration pipeline with original synthetic geometry. This is a
/// numerical and equal-workload offscreen check, not a photorealism or display test.
func runMaterialReference(normalMinificationOnly: Bool = false) throws {
    let size = 256
    let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                              playerStart: [0, 7], carStart: [1, 2], goal: [1, -32])
    let scene = StreetSimulation(layout: layout).snapshot
    // The geometric plane faces the camera; the unit normals orient a synthetic
    // highlight towards the lab's known light and eye for a useful roughness test.
    let eye = SIMD3<Float>(0, 2.75, 11.7)
    let viewForward = simd_normalize(SIMD3<Float>(0, 1.53, 1) - eye)
    let viewRight = simd_normalize(simd_cross(viewForward, SIMD3<Float>(0, 1, 0)))
    let viewUp = simd_cross(viewRight, viewForward)
    let pixelOffset = tan(Float.pi / 6) / Float(size)
    let ray = simd_normalize(viewForward + viewRight * pixelOffset - viewUp * pixelOffset)
    let point = eye + ray * ((9 - eye.z) / ray.z)
    let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
    let n = simd_normalize(sun + simd_normalize(eye - point))
    let vertices = [
        SceneMesh.Vertex(position: [-3, 0, 9], normal: n, uv: [0, 0]),
        SceneMesh.Vertex(position: [3, 0, 9], normal: n, uv: [1, 0]),
        SceneMesh.Vertex(position: [3, 4.5, 9], normal: n, uv: [1, 1]),
        SceneMesh.Vertex(position: [-3, 4.5, 9], normal: n, uv: [0, 1])
    ]
    func mesh(color: SIMD3<Float>, metallic: Float, roughness: Float, pixel: UInt8? = nil,
              normal: SIMD3<Float>? = nil, materialPixel: [UInt8]? = nil,
              normalPixel: [UInt8]? = nil, handedness: Float = 1) throws -> SceneMesh {
        guard let factors = SceneMesh.MetallicRoughness(metallic: metallic, roughness: roughness) else {
            throw MaterialReferenceError.invalid("invalid test factors")
        }
        let texture = pixel.flatMap { SceneMesh.BaseColor(width: 1, height: 1, rgba: [$0, $0, $0, 255]) }
        let surfaceNormal = normal ?? n
        let tangent = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), surfaceNormal))
        let surface = vertices.map {
            SceneMesh.Vertex(position: $0.position, normal: surfaceNormal, uv: $0.uv,
                             tangent: normalPixel == nil ? nil : SIMD4(tangent, handedness))
        }
        let materialMap = materialPixel.flatMap { SceneMesh.LinearTexture(width: 1, height: 1, rgba: $0) }
        let normalMap = normalPixel.flatMap { SceneMesh.LinearTexture(width: 1, height: 1, rgba: $0) }
        guard (materialPixel == nil || materialMap != nil), (normalPixel == nil || normalMap != nil),
              let result = SceneMesh(vertices: surface, indices: [0, 1, 2, 0, 2, 3], linearColor: color,
                                     baseColor: texture, metallicRoughness: factors,
                                     metallicRoughnessMap: materialMap, normalMap: normalMap) else {
            throw MaterialReferenceError.invalid("invalid synthetic mesh")
        }
        return result
    }
    func render(_ mesh: SceneMesh, hdr: Bool = false, resolve: Bool = false,
                light: ScenePointLight? = nil, resolution: Int = 256,
                sample: (x: Int, y: Int)? = nil) throws -> [Float] {
        precondition(!resolve || hdr)
        let size = resolution
        let format: MTLPixelFormat = hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb
        let renderer = try StreetRenderer(color: format, layout: layout, decoration: mesh, pointLight: light)
        let device = renderer.device
        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
        colorDescriptor.usage = resolve ? [.renderTarget, .shaderRead] : .renderTarget
        colorDescriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                        width: size, height: size, mipmapped: false)
        depthDescriptor.usage = .renderTarget
        depthDescriptor.storageMode = .private
        let bytesPerPixel = hdr && !resolve ? 8 : 4
        let stride = size * bytesPerPixel
        guard let color = device.makeTexture(descriptor: colorDescriptor),
              let depth = device.makeTexture(descriptor: depthDescriptor),
              let readback = device.makeBuffer(length: stride * size, options: .storageModeShared),
              let command = renderer.queue.makeCommandBuffer() else { throw MaterialReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard renderer.encode(scene: scene, aspect: 1, pass: pass, command: command) else {
            throw MaterialReferenceError.resource
        }
        let output: any MTLTexture
        if resolve {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                      width: size, height: size, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            guard let resolved = device.makeTexture(descriptor: descriptor) else { throw MaterialReferenceError.resource }
            let toneMap = try ToneMapPass(device: device)
            guard toneMap.encode(source: color, output: resolved, command: command) else { throw MaterialReferenceError.resource }
            output = resolved
        } else {
            output = color
        }
        guard let blit = command.makeBlitCommandEncoder() else { throw MaterialReferenceError.resource }
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: size, height: size, depth: 1), to: readback, destinationOffset: 0,
                  destinationBytesPerRow: stride, destinationBytesPerImage: stride * size)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw MaterialReferenceError.command }
        let offset = (sample?.y ?? size / 2) * stride + (sample?.x ?? size / 2) * bytesPerPixel
        if hdr && !resolve {
            let values = readback.contents().advanced(by: offset).assumingMemoryBound(to: UInt16.self)
            return (0..<3).map { Float(Float16(bitPattern: values[$0])) }
        }
        let values = readback.contents().advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        return [Float(values[2]), Float(values[1]), Float(values[0])]
    }
    func difference(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).map { abs($0 - $1) }.max() ?? 0
    }
    if normalMinificationOnly {
        try reportNormalMinification(vertices: vertices, normal: n) { mesh, pixel in
            try render(mesh, hdr: true, resolution: 16, sample: pixel)
        }
        return
    }
    let tint: SIMD3<Float> = [0.55, 0.25, 0.10]
    let matte = try render(mesh(color: tint, metallic: 0, roughness: 0.8))
    let metal = try render(mesh(color: tint, metallic: 1, roughness: 0.8))
    let smooth = try render(mesh(color: tint, metallic: 1, roughness: 0.2))
    let whiteTexture = try render(mesh(color: tint, metallic: 0, roughness: 0.8, pixel: 255))
    let grayTexture = try render(mesh(color: [1, 1, 1], metallic: 0, roughness: 0.8, pixel: 128))
    let srgb = Float(128) / 255
    let linear = pow((srgb + 0.055) / 1.055, 2.4)
    let grayLinear = try render(mesh(color: SIMD3(repeating: linear), metallic: 0, roughness: 0.8))
    let brightHDR = try render(mesh(color: [1, 1, 1], metallic: 1, roughness: 0.2), hdr: true)
    let extremeHDR = try render(mesh(color: [1, 1, 1], metallic: 1, roughness: 0), hdr: true)
    let resolvedHDR = try render(mesh(color: [1, 1, 1], metallic: 1, roughness: 0.2), hdr: true, resolve: true)
    let sideNormal = simd_normalize(SIMD3<Float>(0.9, 0, 0.436))
    let sideMesh = try mesh(color: tint, metallic: 0, roughness: 0.8, normal: sideNormal)
    // Independent CPU evaluation of the documented direct-light reference,
    // before tone mapping. These checks do not use another GPU material path
    // as their expected value and do not assert calibrated real-world units.
    func cpuReference(base: SIMD3<Float>, metallic: Float, roughness: Float) -> SIMD3<Float> {
        let view = simd_normalize(eye - point), halfVector = simd_normalize(sun + view)
        let nl = max(0, simd_dot(n, sun)), nv = max(0, simd_dot(n, view))
        let nh = max(0, simd_dot(n, halfVector)), vh = max(0, simd_dot(view, halfVector))
        let alpha = max(roughness, 0.05) * max(roughness, 0.05), a2 = alpha * alpha
        let denominator = nh * nh * (a2 - 1) + 1
        let distribution = a2 / (Float.pi * denominator * denominator)
        let gl = nl + sqrt(a2 + (1 - a2) * nl * nl)
        let gv = nv + sqrt(a2 + (1 - a2) * nv * nv)
        let visibility = 1 / (gl * gv)
        var result = SIMD3<Float>.zero
        for channel in 0..<3 {
            let f0 = 0.04 * (1 - metallic) + base[channel] * metallic
            let fresnel = f0 + (1 - f0) * pow(1 - vh, 5)
            let diffuse = (1 - fresnel) * (1 - metallic) * base[channel] / Float.pi
            result[channel] = base[channel] * (1 - metallic) * 0.03
                + (diffuse + fresnel * distribution * visibility) * nl * 3
        }
        return result
    }
    var referenceRelativeError: Float = 0
    let referenceCases: [(Float, Float)] = [(0, 0.8), (1, 0.8), (1, 0.2)]
    for (metallic, roughness) in referenceCases {
        let gpu = try render(mesh(color: tint, metallic: metallic, roughness: roughness), hdr: true)
        let expected = cpuReference(base: tint, metallic: metallic, roughness: roughness)
        for channel in 0..<3 {
            let relativeError = abs(gpu[channel] - expected[channel]) / max(expected[channel], 0.01)
            referenceRelativeError = max(referenceRelativeError, relativeError)
        }
    }
    guard let local = ScenePointLight(position: [0, 2.5, 10], linearColor: [1, 1, 1], range: 4, intensity: 8,
                                      region: Bounds([-8, -8], [8, 12])) else {
        throw MaterialReferenceError.invalid("invalid synthetic light")
    }
    let noLocal = try render(sideMesh)
    let withLocal = try render(sideMesh, light: local)
    let mapPixel: [UInt8] = [10, 128, 64, 255]
    let mappedFactors = try render(mesh(color: tint, metallic: 0.8, roughness: 0.6, materialPixel: mapPixel))
    let scalarFactors = try render(mesh(color: tint, metallic: 0.8 * 64 / 255, roughness: 0.6 * 128 / 255))
    let mapOtherChannels = try render(mesh(color: tint, metallic: 0.8, roughness: 0.6,
                                           materialPixel: [240, 128, 64, 3]))
    let normalPixel: [UInt8] = [128, 255, 218, 255]
    let tangent = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), n))
    let localNormal = simd_normalize(SIMD3<Float>(Float(normalPixel[0]) * 2 / 255 - 1,
                                                  Float(normalPixel[1]) * 2 / 255 - 1,
                                                  Float(normalPixel[2]) * 2 / 255 - 1))
    func expectedNormal(_ sign: Float) -> SIMD3<Float> {
        simd_normalize(tangent * localNormal.x + simd_cross(n, tangent) * sign * localNormal.y + n * localNormal.z)
    }
    let normalPlus = try render(mesh(color: tint, metallic: 0, roughness: 0.8, normalPixel: normalPixel))
    let normalPlusControl = try render(mesh(color: tint, metallic: 0, roughness: 0.8, normal: expectedNormal(1)))
    let normalMinus = try render(mesh(color: tint, metallic: 0, roughness: 0.8, normalPixel: normalPixel, handedness: -1))
    let normalMinusControl = try render(mesh(color: tint, metallic: 0, roughness: 0.8, normal: expectedNormal(-1)))
    let combined = try mesh(color: tint, metallic: 0.8, roughness: 0.6, pixel: 255,
                            materialPixel: mapPixel, normalPixel: normalPixel)
    let combinedHDR = try render(combined, hdr: true)
    let combinedControl = try render(mesh(color: tint, metallic: 0.8 * 64 / 255, roughness: 0.6 * 128 / 255,
                                          normal: expectedNormal(1)), hdr: true)
    // High-frequency original fixture: minifying it should approach the same
    // linear-light color and linear data as the one-texel control.
    var colorBytes: [UInt8] = [], materialBytes: [UInt8] = [], normalBytes: [UInt8] = []
    for y in 0..<256 {
        for x in 0..<256 {
            let high = ((x / 2 + y / 2) % 2) == 0
            let color: UInt8 = high ? 255 : 0
            colorBytes.append(contentsOf: [color, color, color, 255])
            materialBytes.append(contentsOf: high ? [0, 255, 192, 255] : [0, 0, 64, 255])
            normalBytes.append(contentsOf: high ? [176, 128, 230, 255] : [80, 128, 230, 255])
        }
    }
    let mipVertices = vertices.map {
        SceneMesh.Vertex(position: $0.position, normal: n, uv: $0.uv, tangent: SIMD4(tangent, 1))
    }
    guard let mipColor = SceneMesh.BaseColor(width: 256, height: 256, rgba: colorBytes),
          let mipMaterial = SceneMesh.LinearTexture(width: 256, height: 256, rgba: materialBytes),
          let mipNormal = SceneMesh.LinearTexture(width: 256, height: 256, rgba: normalBytes),
          let mipFactors = SceneMesh.MetallicRoughness(metallic: 0.8, roughness: 0.6),
          let minified = SceneMesh(vertices: mipVertices, indices: [0, 1, 2, 0, 2, 3], linearColor: tint,
                                    baseColor: mipColor, metallicRoughness: mipFactors,
                                    metallicRoughnessMap: mipMaterial, normalMap: mipNormal),
          let mipControlColor = SceneMesh.BaseColor(width: 1, height: 1, rgba: [188, 188, 188, 255]),
          let mipControlMaterial = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 128, 128, 255]),
          let mipControlNormal = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 230, 255]),
          let mipControl = SceneMesh(vertices: mipVertices, indices: [0, 1, 2, 0, 2, 3], linearColor: tint,
                                      baseColor: mipControlColor, metallicRoughness: mipFactors,
                                      metallicRoughnessMap: mipControlMaterial, normalMap: mipControlNormal) else {
        throw MaterialReferenceError.invalid("invalid mip-filter fixture")
    }
    var mipDelta: Float = 0
    for point in [(x: 6, y: 7), (x: 8, y: 7), (x: 10, y: 7), (x: 7, y: 9), (x: 9, y: 9)] {
        let filtered = try render(minified, resolution: 16, sample: point)
        let average = try render(mipControl, resolution: 16, sample: point)
        mipDelta = max(mipDelta, difference(filtered, average))
    }
    let packed: [String: Any] = ["version": 3, "linearColor": [0.55, 0.25, 0.10],
        "vertices": vertices.map { [Double($0.position.x), Double($0.position.y), Double($0.position.z),
                                    Double($0.normal.x), Double($0.normal.y), Double($0.normal.z),
                                    Double($0.uv.x), Double($0.uv.y)] },
        "indices": [0, 1, 2, 0, 2, 3],
        "baseColor": ["width": 1, "height": 1, "srgbRGBA": Data([255, 255, 255, 255]).base64EncodedString()],
        "metallicRoughness": ["metallic": 0, "roughness": 0.8]]
    let loaded = try render(StaticMeshPack.decode(JSONSerialization.data(withJSONObject: packed)))
    var mappedPack = packed
    mappedPack["version"] = 4
    mappedPack["vertices"] = vertices.map { [Double($0.position.x), Double($0.position.y), Double($0.position.z),
                                            Double($0.normal.x), Double($0.normal.y), Double($0.normal.z),
                                            Double($0.uv.x), Double($0.uv.y),
                                            Double(tangent.x), Double(tangent.y), Double(tangent.z), 1] }
    mappedPack["metallicRoughness"] = ["metallic": 0.8, "roughness": 0.6]
    mappedPack["metallicRoughnessMap"] = ["width": 1, "height": 1, "linearRGBA": Data(mapPixel).base64EncodedString()]
    mappedPack["normalMap"] = ["width": 1, "height": 1, "linearRGBA": Data(normalPixel).base64EncodedString()]
    let loadedMapped = try render(StaticMeshPack.decode(JSONSerialization.data(withJSONObject: mappedPack)), hdr: true)
    var legacyPack = packed
    legacyPack["version"] = 2
    legacyPack.removeValue(forKey: "metallicRoughness")
    let legacyTextured = try render(StaticMeshPack.decode(JSONSerialization.data(withJSONObject: legacyPack)))
    guard let legacyMesh = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: tint) else {
        throw MaterialReferenceError.invalid("invalid legacy control")
    }
    let legacyPlain = try render(legacyMesh)
    print("Material reference RGB (sRGB 8-bit): dielectric \(matte), rough metal \(metal), smooth metal \(smooth).")
    print("Material reference texture controls: white delta \(difference(matte, whiteTexture)); sRGB gray delta \(difference(grayTexture, grayLinear)).")
    print("Material reference linear HDR RGB: \(brightHDR); zero-roughness control: \(extremeHDR).")
    print("Material reference V3 loaded-asset delta: \(difference(matte, loaded)); legacy texture delta: \(difference(legacyPlain, legacyTextured)).")
    print("Material reference local-light RGB: \(noLocal) → \(withLocal); HDR resolve: \(resolvedHDR).")
    print("Direct-light HDR maximum relative error vs independent CPU equation: \(referenceRelativeError).")
    print("Linear map/scalar delta: \(difference(mappedFactors, scalarFactors)); unused channel delta: \(difference(mappedFactors, mapOtherChannels)).")
    print("Normal tangent controls (+/−): \(difference(normalPlus, normalPlusControl))/\(difference(normalMinus, normalMinusControl)); handedness difference: \(difference(normalPlus, normalMinus)).")
    print("Combined map HDR/control delta: \(difference(combinedHDR, combinedControl)); V4 loader delta: \(difference(combinedHDR, loadedMapped)).")
    print("Minified color/data/normal map maximum delta vs averaged control: \(mipDelta).")
    guard referenceRelativeError <= 0.02 else {
        throw MaterialReferenceError.invalid("direct-light HDR differs from the independent CPU reference")
    }
    guard mipDelta <= 2 else { throw MaterialReferenceError.invalid("minified maps did not approach their linear-light controls") }
    guard difference(mappedFactors, scalarFactors) <= 1, difference(mappedFactors, mapOtherChannels) <= 1 else {
        throw MaterialReferenceError.invalid("metallic–roughness map channels or linear sampling differ from scalar controls")
    }
    guard difference(normalPlus, normalPlusControl) <= 2, difference(normalMinus, normalMinusControl) <= 2,
          difference(normalPlus, normalMinus) >= 3 else {
        throw MaterialReferenceError.invalid("normal-map tangent frame or handedness did not match controls")
    }
    guard combinedHDR.allSatisfy({ $0.isFinite && $0 >= 0 }), difference(combinedHDR, combinedControl) <= 0.02,
          difference(combinedHDR, loadedMapped) <= 0.02 else {
        throw MaterialReferenceError.invalid("combined mapped HDR material or V4 loader differed from its control")
    }
    guard difference(matte, metal) >= 3, difference(metal, smooth) >= 3 else {
        throw MaterialReferenceError.invalid("metalness or roughness did not change the same-frame pixel")
    }
    guard difference(matte, whiteTexture) <= 1, difference(grayTexture, grayLinear) <= 1,
          difference(matte, loaded) <= 1, difference(legacyPlain, legacyTextured) <= 1 else {
        throw MaterialReferenceError.invalid("sRGB base-color sampling differs from linear controls")
    }
    guard brightHDR.allSatisfy({ $0.isFinite && $0 >= 0 }), brightHDR.max() ?? 0 > 1,
          extremeHDR.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
        throw MaterialReferenceError.invalid("HDR highlight was not finite and above display white")
    }
    let expectedResolve = brightHDR.map { radiance -> Float in
        let linear = radiance / (1 + radiance)
        let srgb = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        return srgb * 255
    }
    guard difference(resolvedHDR, expectedResolve) <= 2 else {
        throw MaterialReferenceError.invalid("HDR material did not resolve through the existing tone map")
    }
    guard zip(withLocal, noLocal).contains(where: { $0 > $1 + 3 }) else {
        throw MaterialReferenceError.invalid("local light did not increase the synthetic material response")
    }
    func time(_ mesh: SceneMesh) throws -> (FrameStatistics, FrameStatistics) {
        let width = 1280, height = 720, warmup = 10, measured = 120
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: mesh)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
            width: width, height: height, mipmapped: false)
        depthDescriptor.usage = .renderTarget
        depthDescriptor.storageMode = .private
        guard OffscreenFramePlan(width: width, height: height, maximumBufferBytes: renderer.device.maxBufferLength,
                                 budgetBytes: 128 * 1024 * 1024, hdr: false) != nil,
              let color = renderer.device.makeTexture(descriptor: descriptor),
              let depth = renderer.device.makeTexture(descriptor: depthDescriptor) else {
            throw MaterialReferenceError.resource
        }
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
                  renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command) else {
                throw MaterialReferenceError.resource
            }
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed else { throw MaterialReferenceError.command }
            if index >= warmup {
                wall.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
            }
        }
        guard let gpuStats = FrameStatistics(milliseconds: gpu), let wallStats = FrameStatistics(milliseconds: wall),
              gpuStats.maxMilliseconds > 0 else { throw MaterialReferenceError.command }
        return (gpuStats, wallStats)
    }
    let scalar = try time(mesh(color: tint, metallic: 0.8, roughness: 0.6, pixel: 255))
    let mapped = try time(combined)
    let mappedLarge = try time(minified)
    func report(_ label: String, _ before: FrameStatistics, _ after: FrameStatistics) {
        print(String(format: "%@ p50/p95/p99/max ms: %.3f/%.3f/%.3f/%.3f → %.3f/%.3f/%.3f/%.3f", label,
                     before.medianMilliseconds, before.p95Milliseconds, before.p99Milliseconds, before.maxMilliseconds,
                     after.medianMilliseconds, after.p95Milliseconds, after.p99Milliseconds, after.maxMilliseconds))
    }
    print("Same synthetic geometry at 1280×720: scalar/base texture → metallic–roughness and normal maps; 10 warmups + 120 samples each.")
    report("GPU", scalar.0, mapped.0)
    report("CPU submission + GPU wait", scalar.1, mapped.1)
    print("Same geometry, mapped 1×1 textures → mapped 256×256 textures (different synthetic texels):")
    report("GPU", mapped.0, mappedLarge.0)
    report("CPU submission + GPU wait", mapped.1, mappedLarge.1)
    print("Material reference passed. Synthetic offscreen pixels only; not a display or photorealism test.")
}
