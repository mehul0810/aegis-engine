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
/// numerical smoke check, not a photorealism, performance or display acceptance test.
func runMaterialReference() throws {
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
              normal: SIMD3<Float>? = nil) throws -> SceneMesh {
        guard let factors = SceneMesh.MetallicRoughness(metallic: metallic, roughness: roughness) else {
            throw MaterialReferenceError.invalid("invalid test factors")
        }
        let texture = pixel.flatMap { SceneMesh.BaseColor(width: 1, height: 1, rgba: [$0, $0, $0, 255]) }
        let surface = normal.map { normal in
            vertices.map { SceneMesh.Vertex(position: $0.position, normal: normal, uv: $0.uv) }
        } ?? vertices
        guard let result = SceneMesh(vertices: surface, indices: [0, 1, 2, 0, 2, 3], linearColor: color,
                                     baseColor: texture, metallicRoughness: factors) else {
            throw MaterialReferenceError.invalid("invalid synthetic mesh")
        }
        return result
    }
    func render(_ mesh: SceneMesh, hdr: Bool = false, resolve: Bool = false,
                light: ScenePointLight? = nil) throws -> [Float] {
        precondition(!resolve || hdr)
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
        let offset = (size / 2) * stride + (size / 2) * bytesPerPixel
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
    guard let local = ScenePointLight(position: [0, 2.5, 10], linearColor: [1, 1, 1], range: 4, intensity: 8,
                                      region: Bounds([-8, -8], [8, 12])) else {
        throw MaterialReferenceError.invalid("invalid synthetic light")
    }
    let noLocal = try render(sideMesh)
    let withLocal = try render(sideMesh, light: local)
    let packed: [String: Any] = ["version": 3, "linearColor": [0.55, 0.25, 0.10],
        "vertices": vertices.map { [Double($0.position.x), Double($0.position.y), Double($0.position.z),
                                    Double($0.normal.x), Double($0.normal.y), Double($0.normal.z),
                                    Double($0.uv.x), Double($0.uv.y)] },
        "indices": [0, 1, 2, 0, 2, 3],
        "baseColor": ["width": 1, "height": 1, "srgbRGBA": Data([255, 255, 255, 255]).base64EncodedString()],
        "metallicRoughness": ["metallic": 0, "roughness": 0.8]]
    let loaded = try render(StaticMeshPack.decode(JSONSerialization.data(withJSONObject: packed)))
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
    print("Material reference passed. Synthetic offscreen pixels only; not a display or photorealism test.")
}
