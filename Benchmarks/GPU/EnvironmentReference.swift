import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum EnvironmentReferenceError: Error, CustomStringConvertible {
    case resource, command, invalid(String)
    var description: String {
        switch self {
        case .resource: "Could not create the environment reference resources."
        case .command: "The environment reference GPU command failed."
        case let .invalid(reason): "Environment reference failed: \(reason)"
        }
    }
}

/// Original offscreen swatches test the analytic environment; not an image probe or visual acceptance test.
func runEnvironmentReference() throws {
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
    let unlitNormal = simd_normalize(SIMD3<Float>(0.7, -0.4, 0.59))
    let view = simd_normalize(eye - target)
    guard simd_dot(unlitNormal, sun) < 0, simd_dot(unlitNormal, view) > 0 else {
        throw EnvironmentReferenceError.invalid("swatch must face the eye and away from the sun")
    }
    guard let environment = StreetEnvironment(upperRadiance: [0.6, 1, 2], lowerRadiance: [10, 5, 2]),
          let black = StreetEnvironment(upperRadiance: .zero, lowerRadiance: .zero),
          let uniform = StreetEnvironment(upperRadiance: [2, 2, 2], lowerRadiance: [2, 2, 2]),
          let brightest = StreetEnvironment(upperRadiance: [32, 32, 32], lowerRadiance: [32, 32, 32]),
          let shadow = StreetDirectionalShadow(center: target, radius: 8, biasMeters: 0.1) else {
        throw EnvironmentReferenceError.resource
    }
    let tint: SIMD3<Float> = [0.8, 0.5, 0.2]
    func mesh(normal: SIMD3<Float>, metallic: Float?, roughness: Float = 0.5,
              mapped: Bool = false, textured: Bool = false, caster: Bool = false,
              normalPixel: [UInt8]? = nil, color: SIMD3<Float>? = nil) throws -> SceneMesh {
        let tangent: SIMD4<Float>? = normalPixel == nil ? nil : SIMD4(simd_normalize(simd_cross([0, 1, 0], normal)), 1)
        func vertex(_ point: SIMD3<Float>, _ uv: SIMD2<Float>) -> SceneMesh.Vertex {
            SceneMesh.Vertex(position: point, normal: normal, uv: uv, tangent: tangent)
        }
        var vertices = [vertex([-4, -1, 9], [0, 0]), vertex([4, -1, 9], [1, 0]),
                        vertex([4, 6, 9], [1, 1]), vertex([-4, 6, 9], [0, 1])]
        var indices: [UInt16] = [0, 1, 2, 0, 2, 3]
        if caster {
            let p = target + sun * 1.5, h: Float = 0.22
            vertices += [vertex([p.x-h, p.y-h, p.z], [0, 0]), vertex([p.x+h, p.y-h, p.z], [1, 0]),
                         vertex([p.x+h, p.y+h, p.z], [1, 1]), vertex([p.x-h, p.y+h, p.z], [0, 1])]
            indices += [4, 5, 6, 4, 6, 7]
        }
        let factors = metallic.flatMap { SceneMesh.MetallicRoughness(metallic: $0, roughness: roughness) }
        let data = mapped ? SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 255, 255, 255]) : nil
        let texture = textured ? SceneMesh.BaseColor(width: 1, height: 1, rgba: [255, 255, 255, 255]) : nil
        let normalMap = normalPixel.flatMap { SceneMesh.LinearTexture(width: 1, height: 1, rgba: $0) }
        guard normalPixel == nil || normalMap != nil else { throw EnvironmentReferenceError.invalid("invalid normal fixture") }
        guard let result = SceneMesh(vertices: vertices, indices: indices, linearColor: color ?? tint, baseColor: texture,
                                     metallicRoughness: factors, metallicRoughnessMap: data, normalMap: normalMap) else {
            throw EnvironmentReferenceError.invalid("invalid synthetic material fixture")
        }
        return result
    }
    enum Output { case sdr, hdr, resolved }
    func capture(_ mesh: SceneMesh?, environment: StreetEnvironment?, diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
                 shadow: StreetDirectionalShadow? = nil,
                 palette: StreetInstancedMaterials? = nil, output: Output = .hdr) throws -> Data {
        let hdr = output != .sdr
        let format: MTLPixelFormat = hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb
        let renderer = try StreetRenderer(color: format, layout: layout, decoration: mesh,
                                          instancedMaterials: palette, directionalShadow: shadow,
                                          environment: environment, diffuseProbe: diffuseProbe)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
        descriptor.usage = output == .resolved ? [.renderTarget, .shaderRead] : .renderTarget
        descriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                        width: size, height: size, mipmapped: false)
        depthDescriptor.usage = .renderTarget; depthDescriptor.storageMode = .private
        let bytesPerPixel = output == .hdr ? 8 : 4, stride = size * bytesPerPixel
        guard let color = renderer.device.makeTexture(descriptor: descriptor),
              let depth = renderer.device.makeTexture(descriptor: depthDescriptor),
              let readback = renderer.device.makeBuffer(length: stride * size, options: .storageModeShared),
              let command = renderer.queue.makeCommandBuffer() else { throw EnvironmentReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard renderer.encode(scene: scene, aspect: 1, pass: pass, command: command) else { throw EnvironmentReferenceError.resource }
        let outputTexture: any MTLTexture
        if output == .resolved {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                  width: size, height: size, mipmapped: false)
            desc.usage = .renderTarget; desc.storageMode = .private
            guard let resolved = renderer.device.makeTexture(descriptor: desc) else { throw EnvironmentReferenceError.resource }
            let tone = try ToneMapPass(device: renderer.device)
            guard tone.encode(source: color, output: resolved, command: command) else { throw EnvironmentReferenceError.resource }
            outputTexture = resolved
        } else { outputTexture = color }
        guard let blit = command.makeBlitCommandEncoder() else { throw EnvironmentReferenceError.resource }
        blit.copy(from: outputTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: size, height: size, depth: 1), to: readback, destinationOffset: 0,
                  destinationBytesPerRow: stride, destinationBytesPerImage: stride * size)
        blit.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw EnvironmentReferenceError.command }
        return Data(bytes: readback.contents(), count: stride * size)
    }
    func pixel(_ data: Data, output: Output) -> SIMD3<Float> {
        let bpp = output == .hdr ? 8 : 4
        let offset = (size / 2 * size + size / 2) * bpp
        if output == .hdr {
            return SIMD3((0..<3).map { channel in
                let p = offset + channel * 2
                return Float(Float16(bitPattern: UInt16(data[p]) | UInt16(data[p + 1]) << 8))
            })
        }
        return [Float(data[offset + 2]), Float(data[offset + 1]), Float(data[offset])]
    }
    func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        max(abs(a.x - b.x), max(abs(a.y - b.y), abs(a.z - b.z)))
    }
    // Independent CPU equation for a surface with no direct sun contribution.
    func expected(metallic: Float, roughness: Float, tint: SIMD3<Float>) -> SIMD3<Float> {
        let upper = environment.upperRadiance, lower = environment.lowerRadiance
        let mean = (upper + lower) * 0.5
        let diffuse = mean + (upper - lower) * (unlitNormal.y / 3)
        let reflected = -view + 2 * simd_dot(unlitNormal, view) * unlitNormal
        let mirror = mean + (upper - lower) * (reflected.y * 0.5)
        let filtered = mirror * (1 - roughness * roughness) + diffuse * (roughness * roughness)
        let grazing = pow(1 - max(0, simd_dot(unlitNormal, view)), 5)
        let f0 = SIMD3<Float>(repeating: 0.04) * (1 - metallic) + tint * metallic
        let fresnel = f0 + (SIMD3<Float>(repeating: 1) - f0) * grazing
        return diffuse * tint * (1 - metallic) * (SIMD3<Float>(repeating: 1) - fresnel) + filtered * fresnel
    }
    let smooth = try mesh(normal: unlitNormal, metallic: 1, roughness: 0.1)
    let rough = try mesh(normal: unlitNormal, metallic: 1, roughness: 0.9)
    let plasterTint: SIMD3<Float> = [0.5, 0.5, 0.5]
    let plaster = try mesh(normal: unlitNormal, metallic: 0, roughness: 0.9, color: plasterTint)
    let smoothOff = pixel(try capture(smooth, environment: nil), output: .hdr)
    let smoothHDR = pixel(try capture(smooth, environment: environment), output: .hdr)
    let roughHDR = pixel(try capture(rough, environment: environment), output: .hdr)
    let plasterHDR = pixel(try capture(plaster, environment: environment), output: .hdr)
    let plasterOff = pixel(try capture(plaster, environment: nil), output: .hdr)
    let blackMetal = pixel(try capture(smooth, environment: black), output: .hdr)
    let blackPlaster = pixel(try capture(plaster, environment: black), output: .hdr)
    let smoothUniform = pixel(try capture(smooth, environment: uniform), output: .hdr)
    let roughUniform = pixel(try capture(rough, environment: uniform), output: .hdr)
    let bright = pixel(try capture(smooth, environment: brightest), output: .hdr)
    let backface = try mesh(normal: -unlitNormal, metallic: 1, roughness: 0.1)
    let backfaceHDR = pixel(try capture(backface, environment: environment), output: .hdr)
    let smoothExpected = expected(metallic: 1, roughness: 0.1, tint: tint)
    let roughExpected = expected(metallic: 1, roughness: 0.9, tint: tint)
    let plasterExpected = expected(metallic: 0, roughness: 0.9, tint: plasterTint)
    print("Unlit metal HDR: off \(smoothOff), smooth \(smoothHDR), rough \(roughHDR); rough dielectric \(plasterHDR).")
    print("CPU equation max deltas: smooth \(distance(smoothHDR, smoothExpected)), rough \(distance(roughHDR, roughExpected)), dielectric \(distance(plasterHDR, plasterExpected)).")
    guard distance(smoothOff, .zero) <= 0.001, distance(blackMetal, .zero) <= 0.001,
          distance(blackPlaster, .zero) <= 0.001, smoothHDR.x > 1, smoothHDR.x > roughHDR.x + 0.3,
          plasterHDR.x > plasterOff.x + 0.3, distance(smoothUniform, roughUniform) <= 0.01,
          bright.x.isFinite, bright.y.isFinite, bright.z.isFinite,
          bright.x <= 32, bright.y <= 32, bright.z <= 32, bright.x > 1,
          distance(backfaceHDR, .zero) <= 0.001,
          distance(smoothHDR, smoothExpected) <= 0.03, distance(roughHDR, roughExpected) <= 0.03,
          distance(plasterHDR, plasterExpected) <= 0.03 else {
        throw EnvironmentReferenceError.invalid("unlit material, roughness, black/uniform environment or CPU control")
    }
    let mapped = try mesh(normal: unlitNormal, metallic: 1, roughness: 0.1, mapped: true)
    let textured = try mesh(normal: unlitNormal, metallic: 1, roughness: 0.1, textured: true)
    guard distance(smoothHDR, pixel(try capture(mapped, environment: environment), output: .hdr)) <= 0.01,
          distance(smoothHDR, pixel(try capture(textured, environment: environment), output: .hdr)) <= 0.01 else {
        throw EnvironmentReferenceError.invalid("mapped or textured environment path diverged")
    }
    let normalPixel: [UInt8] = [128, 255, 218, 255]
    let tangent = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), unlitNormal))
    let local = simd_normalize(SIMD3<Float>(Float(normalPixel[0]) * 2 / 255 - 1,
                                             Float(normalPixel[1]) * 2 / 255 - 1,
                                             Float(normalPixel[2]) * 2 / 255 - 1))
    let transformed = simd_normalize(tangent * local.x + simd_cross(unlitNormal, tangent) * local.y + unlitNormal * local.z)
    let perturbed = try mesh(normal: unlitNormal, metallic: 1, roughness: 0.1, mapped: true, normalPixel: normalPixel)
    let transformedControl = try mesh(normal: transformed, metallic: 1, roughness: 0.1)
    let normalMapHDR = pixel(try capture(perturbed, environment: environment), output: .hdr)
    let normalControlHDR = pixel(try capture(transformedControl, environment: environment), output: .hdr)
    guard normalMapHDR.x > 0.1, distance(normalMapHDR, normalControlHDR) <= 0.03 else {
        throw EnvironmentReferenceError.invalid("normal-mapped environment did not match transformed-normal control")
    }
    print("Normal-map transformed-control HDR delta: \(distance(normalMapHDR, normalControlHDR)).")
    let resolved = pixel(try capture(smooth, environment: environment, output: .resolved), output: .resolved)
    let sdr = pixel(try capture(smooth, environment: environment, output: .sdr), output: .sdr)
    func resolve(_ radiance: Float) -> Float {
        let linear = radiance / (1 + radiance)
        return (linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055) * 255
    }
    let expectedResolved = SIMD3(resolve(smoothHDR.x), resolve(smoothHDR.y), resolve(smoothHDR.z))
    guard distance(resolved, expectedResolved) <= 2, sdr.x >= 254 else {
        throw EnvironmentReferenceError.invalid("HDR resolve or SDR clipping failed")
    }
    print("HDR resolved sRGB \(resolved); direct SDR \(sdr); uniform roughness delta \(distance(smoothUniform, roughUniform)).")

    let probeWidth = 128, probeHeight = 64
    let probeAxis = simd_normalize(SIMD3<Float>(-0.45, 0.72, 0.53))
    var probePixels = [SIMD3<Float>](); probePixels.reserveCapacity(probeWidth * probeHeight)
    for y in 0..<probeHeight {
        let theta = Float.pi * (Float(y) + 0.5) / Float(probeHeight)
        for x in 0..<probeWidth {
            let longitude = 2 * Float.pi * (Float(x) + 0.5) / Float(probeWidth) - Float.pi
            let direction = SIMD3(sin(theta) * cos(longitude), cos(theta), sin(theta) * sin(longitude))
            let lobe = pow(max(0, simd_dot(probeAxis, direction)), 4)
            probePixels.append([1.1 + 0.35 * direction.x + 0.2 * direction.y + 0.8 * lobe,
                                0.75 + 0.18 * direction.y + 0.3 * lobe,
                                0.5 + 0.12 * direction.z + 0.2 * lobe])
        }
    }
    guard let diffuseProbe = StreetDiffuseEnvironmentProbe(width: probeWidth, height: probeHeight,
                                                            linearRGB: probePixels),
          let irradiance = diffuseProbe.diffuseRadiance(normal: unlitNormal) else {
        throw EnvironmentReferenceError.resource
    }
    let probeNdotV = max(0, simd_dot(unlitNormal, view))
    let probeFresnel = SIMD3<Float>(repeating: 0.04) + SIMD3<Float>(repeating: 0.96 * pow(1 - probeNdotV, 5))
    let diffuseProbeExpected = irradiance * plasterTint * (SIMD3<Float>(repeating: 1) - probeFresnel)
    let diffuseProbeActual = pixel(try capture(plaster, environment: nil, diffuseProbe: diffuseProbe), output: .hdr)
    print("Diffuse HDR probe SH result \(diffuseProbeActual), CPU SH/material equation \(diffuseProbeExpected), uniform size \(StreetDiffuseEnvironmentProbe.logicalUniformBytes) bytes.")
    guard distance(diffuseProbeActual, diffuseProbeExpected) <= 0.03 else {
        throw EnvironmentReferenceError.invalid("diffuse probe renderer did not match CPU SH/material equation")
    }
    let mappedProbeMesh = try mesh(normal: unlitNormal, metallic: 0, roughness: 0.9, mapped: true)
    let texturedProbeMesh = try mesh(normal: unlitNormal, metallic: 0, roughness: 0.9, textured: true)
    let normalProbeMesh = try mesh(normal: unlitNormal, metallic: 0, roughness: 0.9, mapped: true,
                                   normalPixel: [128, 255, 218, 255])
    let mappedProbe = pixel(try capture(mappedProbeMesh, environment: nil, diffuseProbe: diffuseProbe), output: .hdr)
    let texturedProbe = pixel(try capture(texturedProbeMesh, environment: nil, diffuseProbe: diffuseProbe), output: .hdr)
    let normalProbe = pixel(try capture(normalProbeMesh, environment: nil, diffuseProbe: diffuseProbe), output: .hdr)
    guard mappedProbe.x > 0, texturedProbe.x > 0, normalProbe.x > 0,
          (try? StreetRenderer(color: .rgba16Float, decoration: plaster, environment: environment,
                               diffuseProbe: diffuseProbe)) == nil else {
        throw EnvironmentReferenceError.invalid("mapped PBR probe paths or mutually exclusive environments failed")
    }
    print("Mapped, textured, normal-mapped diffuse probe controls: \(mappedProbe), \(texturedProbe), \(normalProbe).")

    let shadowProbeMesh = try mesh(normal: [0, 0, 1], metallic: 0, roughness: 0.75, caster: true)
    let sunAndProbe = pixel(try capture(shadowProbeMesh, environment: nil, diffuseProbe: diffuseProbe), output: .hdr)
    let shadowAndProbe = pixel(try capture(shadowProbeMesh, environment: nil, diffuseProbe: diffuseProbe,
                                           shadow: shadow), output: .hdr)
    let shadowWithoutProbe = pixel(try capture(shadowProbeMesh, environment: nil, shadow: shadow), output: .hdr)
    guard sunAndProbe.x > shadowAndProbe.x + 0.02, shadowAndProbe.x > shadowWithoutProbe.x + 0.15 else {
        throw EnvironmentReferenceError.invalid("sun shadow and diffuse image probe did not compose independently")
    }
    print("Shadowed diffuse probe controls: unshadowed \(sunAndProbe), shadowed \(shadowAndProbe), no-probe \(shadowWithoutProbe).")

    let legacy = try mesh(normal: unlitNormal, metallic: nil)
    for output in [Output.sdr, .hdr] {
        for sunShadow: StreetDirectionalShadow? in [nil, shadow] {
            guard try capture(legacy, environment: nil, shadow: sunShadow, output: output)
                == capture(legacy, environment: environment, shadow: sunShadow, output: output) else {
                throw EnvironmentReferenceError.invalid("environment altered an unconfigured legacy material")
            }
        }
    }
    // Opposing valid vertex normals can interpolate to zero. The opt-in path
    // must still write finite HDR values, including near the cancellation line.
    let opposing = [SceneMesh.Vertex(position: [target.x - 4, -1, 9], normal: [0, 0, 1]),
                    SceneMesh.Vertex(position: [target.x + 4, -1, 9], normal: [0, 0, -1]),
                    SceneMesh.Vertex(position: [target.x + 4, 6, 9], normal: [0, 0, -1]),
                    SceneMesh.Vertex(position: [target.x - 4, 6, 9], normal: [0, 0, 1])]
    guard let factors = SceneMesh.MetallicRoughness(metallic: 1, roughness: 0.2),
          let opposingMesh = SceneMesh(vertices: opposing, indices: [0, 1, 2, 0, 2, 3],
                                       linearColor: tint, metallicRoughness: factors) else {
        throw EnvironmentReferenceError.resource
    }
    let opposingHDR = try capture(opposingMesh, environment: environment)
    for offset in stride(from: 0, to: opposingHDR.count, by: 8) {
        for channel in 0..<3 {
            let i = offset + 2 * channel
            let value = Float(Float16(bitPattern: UInt16(opposingHDR[i]) | UInt16(opposingHDR[i + 1]) << 8))
            guard value.isFinite && value >= 0 else {
                throw EnvironmentReferenceError.invalid("nonfinite or negative HDR from interpolated normals")
            }
        }
    }
    print("Opposing vertex normals produced finite HDR output.")
    let lit = try mesh(normal: [0, 0, 1], metallic: 0, roughness: 0.75, caster: true)
    let litWithEnv = pixel(try capture(lit, environment: environment), output: .hdr)
    let shadowWithEnv = pixel(try capture(lit, environment: environment, shadow: shadow), output: .hdr)
    let shadowWithoutEnv = pixel(try capture(lit, environment: nil, shadow: shadow), output: .hdr)
    guard litWithEnv.x > shadowWithEnv.x + 0.02, shadowWithEnv.x > shadowWithoutEnv.x + 0.3 else {
        throw EnvironmentReferenceError.invalid("sun shadow must reduce direct light while preserving environment light")
    }
    print("Sun-lit, shadowed+environment, shadowed opt-out HDR: \(litWithEnv), \(shadowWithEnv), \(shadowWithoutEnv).")
    let litMapped = try mesh(normal: [0, 0, 1], metallic: 0, roughness: 0.75, mapped: true, caster: true)
    let litTextured = try mesh(normal: [0, 0, 1], metallic: 0, roughness: 0.75, textured: true, caster: true)
    guard distance(shadowWithEnv, pixel(try capture(litMapped, environment: environment, shadow: shadow), output: .hdr)) <= 0.01,
          distance(shadowWithEnv, pixel(try capture(litTextured, environment: environment, shadow: shadow), output: .hdr)) <= 0.01 else {
        throw EnvironmentReferenceError.invalid("shadowed mapped or textured environment path diverged")
    }
    let palette = StreetInstancedMaterials(road: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8),
                                           structures: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7),
                                           vehicleBody: SceneMesh.MetallicRoughness(metallic: 0.7, roughness: 0.3))
    let instanceBaseline = try capture(nil, environment: nil, palette: palette)
    let instanceProbe = try capture(nil, environment: nil, diffuseProbe: diffuseProbe, palette: palette)
    guard instanceBaseline != instanceProbe else {
        throw EnvironmentReferenceError.invalid("instanced diffuse probe pipeline produced no image change")
    }
    for output in [Output.sdr, .hdr] {
        for sunShadow: StreetDirectionalShadow? in [nil, shadow] {
            let without = try capture(nil, environment: nil, shadow: sunShadow, palette: palette, output: output)
            let with = try capture(nil, environment: nil, diffuseProbe: diffuseProbe,
                                   shadow: sunShadow, palette: palette, output: output)
            guard without != with else {
                throw EnvironmentReferenceError.invalid("instanced diffuse probe had no response")
            }
        }
    }
    for output in [Output.sdr, .hdr] {
        for sunShadow: StreetDirectionalShadow? in [nil, shadow] {
            let without = try capture(nil, environment: nil, shadow: sunShadow, palette: palette, output: output)
            let with = try capture(nil, environment: environment, shadow: sunShadow, palette: palette, output: output)
            guard without != with else { throw EnvironmentReferenceError.invalid("instanced material environment had no effect") }
            let empty = StreetInstancedMaterials()
            guard try capture(nil, environment: nil, shadow: sunShadow, palette: empty, output: output)
                == capture(nil, environment: environment, shadow: sunShadow, palette: empty, output: output) else {
                throw EnvironmentReferenceError.invalid("environment changed unselected instanced groups")
            }
        }
    }
    print("Legacy opt-out, mapped/textured material, HDR and shadowed instanced pipeline controls passed.")
    func time(width: Int = 1280, height: Int = 720, environment: StreetEnvironment? = nil,
              diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
              diffuseProbeMaterial: Bool = false) throws -> (FrameStatistics, FrameStatistics) {
        let warmup = 10, measured = 120
        let swatch = try mesh(normal: unlitNormal, metallic: diffuseProbeMaterial ? 0 : 1,
                              roughness: 0.3, mapped: true)
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: swatch,
                                          environment: environment, diffuseProbe: diffuseProbe)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                              width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget; desc.storageMode = .private
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                   width: width, height: height, mipmapped: false)
        depthDesc.usage = .renderTarget; depthDesc.storageMode = .private
        guard OffscreenFramePlan(width: width, height: height, maximumBufferBytes: renderer.device.maxBufferLength,
                                 budgetBytes: 128 * 1024 * 1024) != nil,
              let color = renderer.device.makeTexture(descriptor: desc),
              let depth = renderer.device.makeTexture(descriptor: depthDesc) else { throw EnvironmentReferenceError.resource }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        var gpu: [Double] = [], wall: [Double] = []
        gpu.reserveCapacity(measured); wall.reserveCapacity(measured)
        for index in 0..<(warmup + measured) {
            let start = ProcessInfo.processInfo.systemUptime
            guard let command = renderer.queue.makeCommandBuffer(),
                  renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command) else {
                throw EnvironmentReferenceError.resource
            }
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed else { throw EnvironmentReferenceError.command }
            if index >= warmup {
                gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
                wall.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
        }
        guard let gpuStats = FrameStatistics(milliseconds: gpu), let wallStats = FrameStatistics(milliseconds: wall),
              gpuStats.maxMilliseconds > 0 else { throw EnvironmentReferenceError.command }
        return (gpuStats, wallStats)
    }
    func timeDiffuseProbePair(width: Int, height: Int) throws
        -> (baseline: (FrameStatistics, FrameStatistics), probe: (FrameStatistics, FrameStatistics)) {
        let warmup = 10, measured = 120
        let swatch = try mesh(normal: unlitNormal, metallic: 0, roughness: 0.3, mapped: true)
        let baselineRenderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: swatch)
        let probeRenderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: swatch,
                                               diffuseProbe: diffuseProbe)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                              width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget; desc.storageMode = .private
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                   width: width, height: height, mipmapped: false)
        depthDesc.usage = .renderTarget; depthDesc.storageMode = .private
        guard baselineRenderer.device === probeRenderer.device,
              OffscreenFramePlan(width: width, height: height, maximumBufferBytes: baselineRenderer.device.maxBufferLength,
                                 budgetBytes: 128 * 1024 * 1024) != nil,
              let color = baselineRenderer.device.makeTexture(descriptor: desc),
              let depth = baselineRenderer.device.makeTexture(descriptor: depthDesc) else {
            throw EnvironmentReferenceError.resource
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        var baselineGPU: [Double] = [], baselineWall: [Double] = []
        var probeGPU: [Double] = [], probeWall: [Double] = []
        baselineGPU.reserveCapacity(measured); baselineWall.reserveCapacity(measured)
        probeGPU.reserveCapacity(measured); probeWall.reserveCapacity(measured)
        func submit(_ renderer: StreetRenderer) throws -> (Double, Double) {
            let start = ProcessInfo.processInfo.systemUptime
            guard let command = renderer.queue.makeCommandBuffer(),
                  renderer.encode(scene: scene, aspect: Float(width) / Float(height), pass: pass, command: command) else {
                throw EnvironmentReferenceError.resource
            }
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed else { throw EnvironmentReferenceError.command }
            return ((command.gpuEndTime - command.gpuStartTime) * 1000,
                    (ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        for pair in 0..<(warmup + measured) {
            let baselineFirst = pair.isMultiple(of: 2)
            let first = try submit(baselineFirst ? baselineRenderer : probeRenderer)
            let second = try submit(baselineFirst ? probeRenderer : baselineRenderer)
            guard pair >= warmup else { continue }
            let baselineResult = baselineFirst ? first : second
            let probeResult = baselineFirst ? second : first
            baselineGPU.append(baselineResult.0); baselineWall.append(baselineResult.1)
            probeGPU.append(probeResult.0); probeWall.append(probeResult.1)
        }
        guard let bg = FrameStatistics(milliseconds: baselineGPU), let bw = FrameStatistics(milliseconds: baselineWall),
              let pg = FrameStatistics(milliseconds: probeGPU), let pw = FrameStatistics(milliseconds: probeWall) else {
            throw EnvironmentReferenceError.command
        }
        return ((bg, bw), (pg, pw))
    }
    let off = try time(environment: nil), on = try time(environment: environment)
    func report(_ name: String, _ a: FrameStatistics, _ b: FrameStatistics) {
        print(String(format: "%@ p50/p95/p99/max ms: %.3f/%.3f/%.3f/%.3f → %.3f/%.3f/%.3f/%.3f", name,
                     a.medianMilliseconds, a.p95Milliseconds, a.p99Milliseconds, a.maxMilliseconds,
                     b.medianMilliseconds, b.p95Milliseconds, b.p99Milliseconds, b.maxMilliseconds))
    }
    print("Same synthetic mapped swatch at 1280×720, environment off → on; 10 warmups + 120 samples each.")
    report("GPU", off.0, on.0)
    report("CPU submission + GPU wait", off.1, on.1)
    for (width, height) in [(1280, 720), (3840, 2160)] {
        let paired = try timeDiffuseProbePair(width: width, height: height)
        print("Same mapped diffuse material at \(width)×\(height), alternating probe off/on; 10 warmup and 120 measured pairs. SH uniform: \(StreetDiffuseEnvironmentProbe.logicalUniformBytes) bytes.")
        report("Diffuse probe GPU", paired.baseline.0, paired.probe.0)
        report("Diffuse probe CPU submission + GPU wait", paired.baseline.1, paired.probe.1)
    }
    print("Physical Metal device: \(MTLCreateSystemDefaultDevice()?.name ?? "unavailable").")
    print("Environment reference pixel checks passed. Synthetic offscreen only; not split-sum IBL or display proof.")
}
