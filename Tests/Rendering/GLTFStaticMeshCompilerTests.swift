import AegisAssets
import AegisCore
@testable import AegisMetal
import CoreGraphics
import Foundation
import ImageIO
import Metal
import XCTest

final class GLTFStaticMeshCompilerTests: XCTestCase {
    func testTwoMaterialStaticGLTFCompilesDeterministicallyAndRenders() throws {
        let input = try syntheticGLTF()
        let pack = try GLTFStaticMeshCompiler.compile(input)
        XCTAssertEqual(pack, try GLTFStaticMeshCompiler.compile(input))
        let mesh = try StaticMeshPack.decode(pack)
        XCTAssertEqual(mesh.vertices.count, 8)
        XCTAssertEqual(mesh.indices, [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7])
        XCTAssertEqual(mesh.materials.count, 2)
        XCTAssertEqual(mesh.submeshes.map(\.indexRange), [0..<6, 6..<12])
        XCTAssertEqual(mesh.submeshes.map(\.material.rawValue), [0, 1])
        XCTAssertEqual(mesh.materials[0].linearColor, [0.95, 0.03, 0.02])
        XCTAssertEqual(mesh.materials[0].metallicRoughness?.metallic, 0)
        XCTAssertEqual(mesh.materials[0].metallicRoughness?.roughness, 0.8)
        XCTAssertEqual(mesh.materials[1].linearColor, [0.02, 0.08, 0.95])
        XCTAssertEqual(mesh.materials[1].metallicRoughness?.metallic, 0.35)
        XCTAssertEqual(mesh.materials[1].metallicRoughness?.roughness, 0.25)

        let size = 256
        let rowBytes = size * 4
        let pixels = try render(mesh, size: size)
        var redCoverage = 0
        var blueCoverage = 0
        for y in 72..<184 {
            for x in 55..<128 {
                let offset = y * rowBytes + x * 4
                if Int(pixels[offset + 2]) > Int(pixels[offset]) + 24,
                   Int(pixels[offset + 2]) > Int(pixels[offset + 1]) + 24 { redCoverage += 1 }
            }
            for x in 128..<202 {
                let offset = y * rowBytes + x * 4
                if Int(pixels[offset]) > Int(pixels[offset + 2]) + 24,
                   Int(pixels[offset]) > Int(pixels[offset + 1]) + 24 { blueCoverage += 1 }
            }
        }
        XCTAssertGreaterThan(redCoverage, 100, "The first imported material was not visible in the Metal output.")
        XCTAssertGreaterThan(blueCoverage, 100, "The second imported material was not visible in the Metal output.")
    }

    func testEquivalentCookedMaterialsDeduplicateWithStableSubmeshMapping() throws {
        let pixels: [UInt8] = [32, 64, 96, 255]
        let png = try makePNG(width: 1, height: 1, rgba: pixels, alphaInfo: .last)
        var root = try syntheticObject(baseColorImages: [png, png])
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])

        var duplicateWall = materials[0]
        var duplicatePBR = try XCTUnwrap(duplicateWall["pbrMetallicRoughness"] as? [String: Any])
        duplicatePBR["baseColorTexture"] = ["index": 1, "texCoord": 0]
        duplicateWall["pbrMetallicRoughness"] = duplicatePBR

        var distinctSurface = materials[1]
        var distinctPBR = try XCTUnwrap(distinctSurface["pbrMetallicRoughness"] as? [String: Any])
        distinctPBR["baseColorTexture"] = ["index": 0, "texCoord": 0]
        distinctSurface["pbrMetallicRoughness"] = distinctPBR
        materials = [materials[0], duplicateWall, distinctSurface]

        var meshes = try XCTUnwrap(root["meshes"] as? [[String: Any]])
        var primitives = try XCTUnwrap(meshes[0]["primitives"] as? [[String: Any]])
        var thirdPrimitive = primitives[0]
        thirdPrimitive["material"] = 2
        primitives.append(thirdPrimitive)
        meshes[0]["primitives"] = primitives
        root["materials"] = materials
        root["meshes"] = meshes

        let source = try json(root)
        let firstPack = try GLTFStaticMeshCompiler.compile(source)
        XCTAssertEqual(firstPack, try GLTFStaticMeshCompiler.compile(source))

        let mesh = try StaticMeshPack.decode(firstPack)
        XCTAssertEqual(mesh.materials.map(\.handle.rawValue), [0, 1])
        XCTAssertEqual(mesh.submeshes.map(\.material.rawValue), [0, 0, 1])
        XCTAssertEqual(mesh.materials[0].baseColor?.rgba, pixels)
        XCTAssertEqual(mesh.materials[0].baseColor, mesh.materials[1].baseColor,
                       "Equivalent decoded inputs from separate images should share one cooked material identity.")
        XCTAssertNotEqual(mesh.materials[0].linearColor, mesh.materials[1].linearColor,
                          "Distinct material factors must retain distinct packed material IDs.")
    }

    private func render(_ mesh: SceneMesh, size: Int = 256) throws -> [UInt8] {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device is available for the renderer-consumption check.")
        }
        let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                                  playerStart: [1, 7], carStart: [1, 2], goal: [1, -32])
        let scene = StreetSimulation(layout: layout).snapshot
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: mesh)
        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                        width: size, height: size, mipmapped: false)
        colorDescriptor.usage = .renderTarget
        colorDescriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                        width: size, height: size, mipmapped: false)
        depthDescriptor.usage = .renderTarget
        depthDescriptor.storageMode = .private
        let rowBytes = size * 4
        guard let color = renderer.device.makeTexture(descriptor: colorDescriptor),
              let depth = renderer.device.makeTexture(descriptor: depthDescriptor),
              let readback = renderer.device.makeBuffer(length: rowBytes * size, options: .storageModeShared),
              let command = renderer.queue.makeCommandBuffer() else {
            throw XCTSkip("Metal could not allocate the small offscreen fixture.")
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
        guard renderer.encode(scene: scene, aspect: 1, pass: pass, command: command) else {
            throw RenderError.badCommand("The imported collection was rejected by the renderer.")
        }
        guard let blit = command.makeBlitCommandEncoder() else { throw XCTSkip("No Metal blit encoder.") }
        blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: size, height: size, depth: 1), to: readback, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * size)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed, command.error?.localizedDescription ?? "")
        return Array(UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt8.self),
                                         count: rowBytes * size))
    }

    private func metallicRoughnessFixture(roughness: UInt8, metalness: UInt8) throws -> [String: Any] {
        let png = try makePNG(width: 2, height: 1, rgba: [49, roughness, metalness, 255, 49, roughness, metalness, 255])
        var root = try syntheticObject(baseColorImages: [png])
        root["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        materials[0]["pbrMetallicRoughness"] = [
            "baseColorFactor": [0.95, 0.03, 0.02, 1], "metallicFactor": 1, "roughnessFactor": 0.8,
            "metallicRoughnessTexture": ["index": 0]
        ]
        root["materials"] = materials
        return root
    }

    func testMetallicRoughnessPreservesLinearSamplesAndContainerParity() throws {
        var root = try metallicRoughnessFixture(roughness: 64, metalness: 192)
        let (binaryRoot, binary) = try binaryData(from: root)
        let pack = try GLTFStaticMeshCompiler.compile(json(root))
        XCTAssertEqual(pack, try GLTFStaticMeshCompiler.compileGLB(makeGLB(json(binaryRoot), binary: binary)))
        let mesh = try StaticMeshPack.decode(pack)
        let map = try XCTUnwrap(mesh.materials[0].metallicRoughnessMap)
        XCTAssertEqual(map.rgba, [49, 64, 192, 255, 49, 64, 192, 255])
        XCTAssertEqual(mesh.materials[0].metallicRoughness?.roughness, 0.8)
        XCTAssertNil(mesh.materials[0].baseColor)
        XCTAssertNil(mesh.materials[1].metallicRoughnessMap)

        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        var pbr = try XCTUnwrap(materials[0]["pbrMetallicRoughness"] as? [String: Any])
        for info in [["index": 1], ["index": 0, "texCoord": 1]] {
            pbr["metallicRoughnessTexture"] = info
            materials[0]["pbrMetallicRoughness"] = pbr
            root["materials"] = materials
            XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))
        }
        pbr["metallicRoughnessTexture"] = ["index": 0]
        pbr["baseColorTexture"] = ["index": 0]
        materials[0]["pbrMetallicRoughness"] = pbr
        root["materials"] = materials
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileBinary(json(root)))

        root = try metallicRoughnessFixture(roughness: 64, metalness: 192)
        root["samplers"] = [["magFilter": 9729, "minFilter": 9729, "wrapS": 33071, "wrapT": 33071]]
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileBinary(json(root)))
    }

    func testOneMaterialCanImportDistinctColorAndLinearMaps() throws {
        let color = try makePNG(width: 1, height: 1, rgba: [40, 90, 160, 255])
        let data = try makePNG(width: 1, height: 1, rgba: [17, 55, 200, 255])
        var root = try syntheticObject(baseColorImages: [color, data])
        root["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        var pbr = try XCTUnwrap(materials[0]["pbrMetallicRoughness"] as? [String: Any])
        pbr["metallicRoughnessTexture"] = ["index": 1]
        materials[0]["pbrMetallicRoughness"] = pbr
        var otherPBR = try XCTUnwrap(materials[1]["pbrMetallicRoughness"] as? [String: Any])
        otherPBR.removeValue(forKey: "baseColorTexture")
        materials[1]["pbrMetallicRoughness"] = otherPBR
        root["materials"] = materials
        let pack = try StaticMeshPack.decode(GLTFStaticMeshCompiler.compile(json(root)))
        XCTAssertEqual(pack.materials[0].baseColor?.rgba, [40, 90, 160, 255])
        XCTAssertEqual(pack.materials[0].metallicRoughnessMap?.rgba, [17, 55, 200, 255])

        var meshes = try XCTUnwrap(root["meshes"] as? [[String: Any]])
        var primitives = try XCTUnwrap(meshes[0]["primitives"] as? [[String: Any]])
        var attributes = try XCTUnwrap(primitives[0]["attributes"] as? [String: Int])
        attributes.removeValue(forKey: "TEXCOORD_0")
        primitives[0]["attributes"] = attributes
        meshes[0]["primitives"] = primitives
        root["meshes"] = meshes
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileBinary(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }
    }

    func testImportedMetallicRoughnessChangesOnlyItsMaterialRegionOnMetal() throws {
        func frame(_ green: UInt8, _ blue: UInt8) throws -> [UInt8] {
            let pack = try GLTFStaticMeshCompiler.compile(json(metallicRoughnessFixture(roughness: green, metalness: blue)))
            return try render(StaticMeshPack.decode(pack))
        }
        let baseline = try frame(255, 0)
        for changed in [try frame(64, 0), try frame(255, 255)] {
            var changedLeft = 0
            for y in 72..<184 {
                for x in 55..<202 where x < 120 || x >= 136 {
                    let i = (y * 256 + x) * 4
                    let delta = (0..<3).map { abs(Int(baseline[i + $0]) - Int(changed[i + $0])) }.max() ?? 0
                    if delta > 1 {
                        if x < 128 { changedLeft += 1 }
                        else { return XCTFail("Map changed the neighboring material region.") }
                    }
                }
            }
            XCTAssertGreaterThan(changedLeft, 20)
        }
    }

    private func normalFixture(green: UInt8 = 245, blue: UInt8 = 176, scale: Double = 1,
                               tangents: [[Float]]? = Array(repeating: [1, 0, 0, -1], count: 4)) throws -> [String: Any] {
        let png = try makePNG(width: 1, height: 1, rgba: [128, green, blue, 255])
        var root = try syntheticObject(baseColorImages: [png], firstTangents: tangents)
        root["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        var pbr = try XCTUnwrap(materials[0]["pbrMetallicRoughness"] as? [String: Any])
        pbr.removeValue(forKey: "baseColorTexture")
        materials[0]["pbrMetallicRoughness"] = pbr
        materials[0]["normalTexture"] = ["index": 0, "scale": scale]
        root["materials"] = materials
        return root
    }

    func testNormalMapPreservesLinearPixelsAndAuthoredTangentFrames() throws {
        var root = try normalFixture()
        let (binaryRoot, binary) = try binaryData(from: root)
        let pack = try GLTFStaticMeshCompiler.compile(json(root))
        XCTAssertEqual(pack, try GLTFStaticMeshCompiler.compileGLB(makeGLB(json(binaryRoot), binary: binary)))
        let mesh = try StaticMeshPack.decode(pack)
        XCTAssertEqual(mesh.materials[0].normalMap?.rgba, [128, 245, 176, 255])
        XCTAssertNil(mesh.materials[1].normalMap)
        XCTAssertEqual(mesh.vertices.prefix(4).map(\.tangent), Array(repeating: SIMD4<Float>(1, 0, 0, -1), count: 4))
        XCTAssertEqual(mesh.vertices.suffix(4).map(\.tangent), Array(repeating: SIMD4<Float>(0, 1, 0, 1), count: 4))

        for tangents: [[Float]]? in [
            nil,
            Array(repeating: [0, 0, 1, 1], count: 4),
            Array(repeating: [0.5, 0, 0, 1], count: 4),
            Array(repeating: [1, 0, 0, 0], count: 4),
            [[1, 0, 0, -1], [1, 0, 0, 1], [1, 0, 0, 1], [1, 0, 0, 1]],
            Array(repeating: [1, 0, 0, 1], count: 3)
        ] {
            XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(normalFixture(tangents: tangents))))
        }
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(normalFixture(blue: 100))))

        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        for info: [String: Any] in [["index": 2], ["index": 0, "texCoord": 1]] {
            materials[0]["normalTexture"] = info
            root["materials"] = materials
            XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))
        }
    }

    func testNormalMapStrengthStaysAsMaterialDataAcrossPackFormats() throws {
        let cases: [Double] = [-4, -1.01, -0.5, 0, 0.5, 1, 1.01, 2, 4,
                               Double(Float.greatestFiniteMagnitude)]
        for scale in cases {
            let source = try normalFixture(scale: scale)
            let sourceJSON = try json(source)
            let (binaryRoot, binary) = try binaryData(from: source)
            let jsonPack = try GLTFStaticMeshCompiler.compile(sourceJSON)
            let glbPack = try GLTFStaticMeshCompiler.compileGLB(makeGLB(json(binaryRoot), binary: binary))
            XCTAssertEqual(jsonPack, glbPack, "JSON and GLB paths must cook normal strength identically")

            let jsonMesh = try StaticMeshPack.decode(jsonPack)
            XCTAssertEqual(jsonMesh.materials[0].normalMap?.rgba, [128, 245, 176, 255],
                           "Strength is a material property and must not quantize source pixels.")
            XCTAssertEqual(jsonMesh.materials[0].normalScale, Float(scale))
            let binaryPack = try GLTFStaticMeshCompiler.compileBinary(sourceJSON)
            XCTAssertEqual(try StaticMeshPack.decode(binaryPack), jsonMesh,
                           "runtime binary round trips must preserve normal strength")
            let legacyBinary = try StaticMeshPack.encodeBinary(jsonMesh)
            XCTAssertEqual(try StaticMeshPack.decode(legacyBinary), jsonMesh,
                           "The compact binary format must version non-default normal strength.")
        }
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(normalFixture(
            scale: Double.greatestFiniteMagnitude))))
    }

    func testZeroEmissiveFactorKeepsLegacyJSONAndSectionedBinaryVersions() throws {
        var root = try syntheticObject()
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        materials[0]["emissiveFactor"] = [0.0, 0.0, 0.0]
        root["materials"] = materials
        let source = try json(root)
        let jsonPack = try GLTFStaticMeshCompiler.compile(source)
        let packObject = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonPack) as? [String: Any])
        XCTAssertEqual(packObject["version"] as? Int, 6)
        let packedMaterials = try XCTUnwrap(packObject["materials"] as? [[String: Any]])
        XCTAssertNil(packedMaterials[0]["emissiveFactor"])
        let sectioned = try GLTFStaticMeshCompiler.compileBinary(source)
        XCTAssertEqual(UInt16(sectioned[8]) | (UInt16(sectioned[9]) << 8), 3)
        XCTAssertEqual(try StaticMeshPack.decode(sectioned), try StaticMeshPack.decode(jsonPack))
    }

    func testEmissiveFactorSurvivesGLTFJSONGLBBothBinaryPacksAndRejectsExtensions() throws {
        var root = try syntheticObject()
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        materials[0]["emissiveFactor"] = [0.1, 0.4, 1.0]
        root["materials"] = materials
        let source = try json(root)
        let (binaryRoot, binary) = try binaryData(from: root)

        let jsonPack = try GLTFStaticMeshCompiler.compile(source)
        XCTAssertEqual(jsonPack, try GLTFStaticMeshCompiler.compile(source))
        XCTAssertEqual(jsonPack, try GLTFStaticMeshCompiler.compileGLB(
            makeGLB(json(binaryRoot), binary: binary)
        ))
        let packObject = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonPack) as? [String: Any])
        XCTAssertEqual(packObject["version"] as? Int, 7)
        let mesh = try StaticMeshPack.decode(jsonPack)
        XCTAssertEqual(mesh.materials[0].emissiveFactor, [0.1, 0.4, 1])
        XCTAssertEqual(mesh.materials[1].emissiveFactor, .zero)

        let sectioned = try GLTFStaticMeshCompiler.compileBinary(source)
        XCTAssertEqual(UInt16(sectioned[8]) | (UInt16(sectioned[9]) << 8), 4)
        XCTAssertEqual(try StaticMeshPack.decode(sectioned), mesh)
        let compact = try StaticMeshPack.encodeBinary(mesh)
        XCTAssertEqual(UInt16(compact[8]) | (UInt16(compact[9]) << 8), 3)
        XCTAssertEqual(try StaticMeshPack.decode(compact), mesh)

        for invalid: [Any] in [[-0.01, 0, 0], [0, 1.01, 0], [0, 0]] {
            var invalidRoot = try syntheticObject()
            var invalidMaterials = try XCTUnwrap(invalidRoot["materials"] as? [[String: Any]])
            invalidMaterials[0]["emissiveFactor"] = invalid
            invalidRoot["materials"] = invalidMaterials
            XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(invalidRoot)))
        }
        var extensionRoot = try syntheticObject()
        var extensionMaterials = try XCTUnwrap(extensionRoot["materials"] as? [[String: Any]])
        extensionMaterials[0]["emissiveTexture"] = ["index": 0]
        extensionRoot["materials"] = extensionMaterials
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(extensionRoot)))
    }

    func testScalarClearcoatSurvivesCookedFormatsAndRejectsUnsupportedInputs() throws {
        var root = try syntheticObject()
        root["extensionsUsed"] = ["KHR_materials_clearcoat"]
        root["extensionsRequired"] = ["KHR_materials_clearcoat"]
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        materials[0]["extensions"] = ["KHR_materials_clearcoat": [
            "clearcoatFactor": 0.85, "clearcoatRoughnessFactor": 0.18,
        ]]
        root["materials"] = materials

        let source = try json(root)
        let (binaryRoot, binary) = try binaryData(from: root)
        let jsonPack = try GLTFStaticMeshCompiler.compile(source)
        XCTAssertEqual(jsonPack, try GLTFStaticMeshCompiler.compile(source))
        XCTAssertEqual(jsonPack, try GLTFStaticMeshCompiler.compileGLB(
            makeGLB(json(binaryRoot), binary: binary)
        ))
        let packObject = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonPack) as? [String: Any])
        XCTAssertEqual(packObject["version"] as? Int, 8)

        let mesh = try StaticMeshPack.decode(jsonPack)
        XCTAssertEqual(mesh.materials[0].clearcoatFactor, 0.85, accuracy: 0.0001)
        XCTAssertEqual(mesh.materials[0].clearcoatRoughnessFactor, 0.18, accuracy: 0.0001)
        XCTAssertEqual(mesh.materials[1].clearcoatFactor, 0)
        XCTAssertEqual(try StaticMeshPack.decode(jsonPack), mesh)

        let sectioned = try GLTFStaticMeshCompiler.compileBinary(source)
        XCTAssertEqual(UInt16(sectioned[8]) | (UInt16(sectioned[9]) << 8), 5)
        XCTAssertEqual(try StaticMeshPack.decode(sectioned), mesh)
        let compact = try StaticMeshPack.encodeBinary(mesh)
        XCTAssertEqual(UInt16(compact[8]) | (UInt16(compact[9]) << 8), 4)
        XCTAssertEqual(try StaticMeshPack.decode(compact), mesh)

        for key in ["clearcoatFactor", "clearcoatRoughnessFactor"] {
            for invalid: Double in [-0.01, 1.01] {
                var invalidRoot = root
                var invalidMaterials = try XCTUnwrap(invalidRoot["materials"] as? [[String: Any]])
                var extensionObject = try XCTUnwrap(invalidMaterials[0]["extensions"] as? [String: Any])
                var clearcoat = try XCTUnwrap(extensionObject["KHR_materials_clearcoat"] as? [String: Any])
                clearcoat[key] = invalid
                extensionObject["KHR_materials_clearcoat"] = clearcoat
                invalidMaterials[0]["extensions"] = extensionObject
                invalidRoot["materials"] = invalidMaterials
                XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(invalidRoot)))
            }
        }

        var undeclaredRoot = root
        undeclaredRoot.removeValue(forKey: "extensionsUsed")
        undeclaredRoot.removeValue(forKey: "extensionsRequired")
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(undeclaredRoot)))

        var texturedRoot = root
        var texturedMaterials = try XCTUnwrap(texturedRoot["materials"] as? [[String: Any]])
        var textureExtension = try XCTUnwrap(texturedMaterials[0]["extensions"] as? [String: Any])
        textureExtension["KHR_materials_clearcoat"] = [
            "clearcoatFactor": 1.0, "clearcoatTexture": ["index": 0],
        ]
        texturedMaterials[0]["extensions"] = textureExtension
        texturedRoot["materials"] = texturedMaterials
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(texturedRoot)))
    }

    func testImportedNormalMapBinaryPackMatchesV5PixelsOnMetal() throws {
        let jsonPack = try GLTFStaticMeshCompiler.compile(json(normalFixture()))
        let jsonMesh = try StaticMeshPack.decode(jsonPack)
        let pack = try StaticMeshPack.encodeBinary(jsonMesh)
        let binaryMesh = try StaticMeshPack.decode(pack)
        XCTAssertEqual(binaryMesh, jsonMesh)
        XCTAssertLessThan(pack.count, jsonPack.count)
        let binaryPixels = try render(binaryMesh)
        let jsonPixels = try render(jsonMesh)
        XCTAssertEqual(binaryPixels, jsonPixels)
    }

    func testImportedNormalMapHandednessChangesOnlyItsMaterialOnMetal() throws {
        func frame(_ sign: Float, _ green: UInt8) throws -> [UInt8] {
            let root = try normalFixture(green: green, tangents: Array(repeating: [1, 0, 0, sign], count: 4))
            return try render(StaticMeshPack.decode(GLTFStaticMeshCompiler.compile(json(root))))
        }
        let positive = try frame(1, 245)
        let negative = try frame(-1, 245)
        let inverseGreen = try frame(1, 10)
        var changedLeft = 0
        for y in 72..<184 {
            for x in 55..<202 where x < 120 || x >= 136 {
                let i = (y * 256 + x) * 4
                for channel in 0..<3 {
                    if abs(Int(negative[i + channel]) - Int(inverseGreen[i + channel])) > 1 {
                        return XCTFail("Tangent handedness and inverse green did not agree.")
                    }
                }
                let delta = (0..<3).map { abs(Int(negative[i + $0]) - Int(positive[i + $0])) }.max() ?? 0
                if delta > 1 {
                    if x < 120 { changedLeft += 1 }
                    else { return XCTFail("Normal map changed the neighboring material region.") }
                }
            }
        }
        XCTAssertGreaterThan(changedLeft, 20)
    }

    func testStaticGLBCompilesToTheSameDeterministicV5Pack() throws {
        let jsonRoot = try syntheticObject()
        let jsonInput = try json(jsonRoot)
        var glbRoot = jsonRoot
        var buffers = try XCTUnwrap(glbRoot["buffers"] as? [[String: Any]])
        let uri = try XCTUnwrap(buffers[0]["uri"] as? String)
        let prefix = "data:application/octet-stream;base64,"
        let binary = try XCTUnwrap(Data(base64Encoded: String(uri.dropFirst(prefix.count))))
        buffers[0] = ["byteLength": binary.count]
        glbRoot["buffers"] = buffers
        let glbInput = try makeGLB(json(glbRoot), binary: binary)

        let jsonOutput = try GLTFStaticMeshCompiler.compile(jsonInput)
        let glbOutput = try GLTFStaticMeshCompiler.compileGLB(glbInput)
        XCTAssertEqual(glbOutput, jsonOutput)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compileGLB(glbInput), glbOutput)
    }

    func testGLTFAndGLBBinaryRuntimeOutputsDecodeToTheV5Mesh() throws {
        let jsonInput = try syntheticGLTF()
        let jsonMesh = try StaticMeshPack.decode(GLTFStaticMeshCompiler.compile(jsonInput))
        let jsonBinary = try GLTFStaticMeshCompiler.compileBinary(jsonInput)
        XCTAssertEqual(try StaticMeshPack.decode(jsonBinary), jsonMesh)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compileBinary(jsonInput), jsonBinary)

        let (glbRoot, binary) = try binaryData(from: syntheticObject())
        let glbInput = try makeGLB(json(glbRoot), binary: binary)
        let glbMesh = try StaticMeshPack.decode(GLTFStaticMeshCompiler.compileGLB(glbInput))
        let glbBinary = try GLTFStaticMeshCompiler.compileGLBBinary(glbInput)
        XCTAssertEqual(try StaticMeshPack.decode(glbBinary), glbMesh)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compileGLBBinary(glbInput), glbBinary)
    }

    func testCompilersAcceptNonzeroIndexedDataSlices() throws {
        let jsonInput = try syntheticGLTF()
        let jsonPack = try GLTFStaticMeshCompiler.compile(jsonInput)
        let jsonWrapped = Data([0xA1, 0xB2, 0xC3]) + jsonInput + Data([0xD4])
        let jsonSlice = jsonWrapped[3..<(3 + jsonInput.count)]
        XCTAssertNotEqual(jsonSlice.startIndex, 0)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compile(jsonSlice), jsonPack)

        let (glbRoot, binary) = try binaryData(from: syntheticObject())
        let glbInput = try makeGLB(json(glbRoot), binary: binary)
        let glbPack = try GLTFStaticMeshCompiler.compileGLB(glbInput)
        let glbWrapped = Data([0xA1, 0xB2, 0xC3]) + glbInput + Data([0xD4])
        let glbSlice = glbWrapped[3..<(3 + glbInput.count)]
        XCTAssertNotEqual(glbSlice.startIndex, 0)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compileGLB(glbSlice), glbPack)
    }

    func testEmbeddedOpaqueBaseColorPNGCompilesToExactV5SRGBPixels() throws {
        let rgba: [UInt8] = [
            255, 0, 0, 255, 0, 128, 0, 255,
            0, 0, 255, 255, 240, 240, 240, 255
        ]
        let png = try makePNG(width: 2, height: 2, rgba: rgba)
        let root = try syntheticObject(baseColorImages: [png])
        let (binaryRoot, binary) = try binaryData(from: root)
        let glb = try makeGLB(json(binaryRoot), binary: binary)

        let jsonPack = try GLTFStaticMeshCompiler.compile(json(root))
        let glbPack = try GLTFStaticMeshCompiler.compileGLB(glb)
        XCTAssertEqual(glbPack, jsonPack)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compileGLB(glb), glbPack)

        let mesh = try StaticMeshPack.decode(glbPack)
        let image = try XCTUnwrap(mesh.materials[0].baseColor)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(image.rgba, rgba, "RGBA8 sRGB pixels must survive the offline import unchanged.")
        XCTAssertEqual(mesh.materials[0].linearColor, [0.95, 0.03, 0.02])
    }

    func testEmbeddedMetallicRoughnessPNGPreservesLinearChannelsInJSONAndGLB() throws {
        let rgba: [UInt8] = [
            255, 0, 0, 255, 0, 128, 0, 255,
            0, 0, 255, 255, 240, 240, 240, 255
        ]
        let png = try makePNG(width: 2, height: 2, rgba: rgba)
        var root = try syntheticObject(baseColorImages: [png, png])
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        var otherPBR = try XCTUnwrap(materials[1]["pbrMetallicRoughness"] as? [String: Any])
        otherPBR.removeValue(forKey: "baseColorTexture")
        materials[1]["pbrMetallicRoughness"] = otherPBR
        root["materials"] = materials
        root["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        try setMetallicRoughnessTexture(1, materialIndex: 0, in: &root)
        let (binaryRoot, binary) = try binaryData(from: root)
        let glb = try makeGLB(json(binaryRoot), binary: binary)

        let jsonPack = try GLTFStaticMeshCompiler.compile(json(root))
        let glbPack = try GLTFStaticMeshCompiler.compileGLB(glb)
        XCTAssertEqual(glbPack, jsonPack)

        let mesh = try StaticMeshPack.decode(glbPack)
        let baseColor = try XCTUnwrap(mesh.materials[0].baseColor)
        let materialData = try XCTUnwrap(mesh.materials[0].metallicRoughnessMap)
        XCTAssertEqual(baseColor.rgba, rgba)
        XCTAssertEqual(materialData.width, 2)
        XCTAssertEqual(materialData.height, 2)
        XCTAssertEqual(materialData.rgba, rgba,
                       "Metallic-roughness channels are linear data and must not receive an sRGB transfer.")
    }

    func testEmbeddedNormalMapPNGCompilesThroughJSONGLBAndBinary() throws {
        let rgba: [UInt8] = [
            220, 128, 180, 255, 128, 128, 255, 255,
            180, 160, 220, 255, 128, 128, 255, 255,
        ]
        let png = try makePNG(width: 2, height: 2, rgba: rgba)
        let root = try addingNormalMapImages([png], to: syntheticObject())
        let (binaryRoot, binary) = try binaryData(from: root)
        let glb = try makeGLB(json(binaryRoot), binary: binary)

        let jsonPack = try GLTFStaticMeshCompiler.compile(json(root))
        let glbPack = try GLTFStaticMeshCompiler.compileGLB(glb)
        XCTAssertEqual(glbPack, jsonPack)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compile(json(root)), jsonPack)

        let mesh = try StaticMeshPack.decode(jsonPack)
        XCTAssertEqual(try XCTUnwrap(mesh.materials[0].normalMap).rgba, rgba,
                       "Normal-map values are linear data and must survive import unchanged.")
        XCTAssertTrue(mesh.vertices.allSatisfy { $0.tangent != nil })
        XCTAssertEqual(try StaticMeshPack.decode(GLTFStaticMeshCompiler.compileBinary(json(root))), mesh)
        XCTAssertEqual(try StaticMeshPack.decode(GLTFStaticMeshCompiler.compileGLBBinary(glb)), mesh)
    }

    func testBinaryCompilerDeduplicatesSharedImageBeyondJSONExpansionLimit() throws {
        var pixels: [UInt8] = []
        pixels.reserveCapacity(256 * 256 * 4)
        for _ in 0..<(256 * 256) { pixels.append(contentsOf: [32, 64, 96, 255]) }
        let png = try makePNG(width: 256, height: 256, rgba: pixels, alphaInfo: .last)

        var root = try syntheticObject()
        let (withoutURI, initialBinary) = try binaryData(from: root)
        root = withoutURI
        var binary = initialBinary
        while !binary.count.isMultiple(of: 4) { binary.append(0) }
        var views = try XCTUnwrap(root["bufferViews"] as? [[String: Any]])
        let imageView = views.count
        views.append(["buffer": 0, "byteOffset": binary.count, "byteLength": png.count])
        binary.append(png)

        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        for index in materials.indices {
            var pbr = try XCTUnwrap(materials[index]["pbrMetallicRoughness"] as? [String: Any])
            pbr["baseColorTexture"] = ["index": 0, "texCoord": 0]
            materials[index]["pbrMetallicRoughness"] = pbr
        }
        materials.append(materials[0])
        var thirdMaterial = materials[1]
        var thirdPBR = try XCTUnwrap(thirdMaterial["pbrMetallicRoughness"] as? [String: Any])
        thirdPBR["baseColorFactor"] = [0.2, 0.7, 0.3, 1]
        thirdMaterial["pbrMetallicRoughness"] = thirdPBR
        materials.append(thirdMaterial)

        var meshes = try XCTUnwrap(root["meshes"] as? [[String: Any]])
        var primitives = try XCTUnwrap(meshes[0]["primitives"] as? [[String: Any]])
        var repeatedPrimitive = primitives[0]
        repeatedPrimitive["material"] = 2
        primitives.append(repeatedPrimitive)
        var thirdPrimitive = primitives[0]
        thirdPrimitive["material"] = 3
        primitives.append(thirdPrimitive)
        meshes[0]["primitives"] = primitives

        root["buffers"] = [["uri": "data:application/octet-stream;base64,\(binary.base64EncodedString())",
                             "byteLength": binary.count]]
        root["bufferViews"] = views
        root["images"] = [["bufferView": imageView, "mimeType": "image/png"]]
        root["textures"] = [["source": 0, "sampler": 0]]
        root["samplers"] = [["magFilter": 9729, "minFilter": 9729,
                              "wrapS": 33071, "wrapT": 33071]]
        root["materials"] = materials
        root["meshes"] = meshes

        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .tooLarge)
        }
        let binaryPack = try GLTFStaticMeshCompiler.compileBinary(json(root))
        let mesh = try StaticMeshPack.decode(binaryPack)
        XCTAssertEqual(mesh.materials.count, 3)
        XCTAssertEqual(mesh.submeshes.map(\.material.rawValue), [0, 1, 0, 2])
        XCTAssertTrue(mesh.materials.allSatisfy { $0.baseColor?.rgba == pixels })
        XCTAssertLessThan(binaryPack.count, StaticMeshBinaryPack.maximumBytes)
    }

    func testNormalMapSubsetRejectsUnrepresentableScaleTexCoordMissingTangentsAndNegativeZ() throws {
        let normal = try makePNG(width: 1, height: 1, rgba: [128, 128, 255, 255])

        let badScale = try addingNormalMapImages([normal], to: syntheticObject(),
                                                 scale: Double.greatestFiniteMagnitude)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(badScale))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }

        let badTexCoord = try addingNormalMapImages([normal], to: syntheticObject(), texCoord: 1)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(badTexCoord))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }

        let missingTangents = try addingNormalMapImages([normal], to: syntheticObject(), includeTangents: false)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(missingTangents))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }

        let negativeZ = try makePNG(width: 1, height: 1, rgba: [128, 128, 127, 255])
        let invalidNormal = try addingNormalMapImages([negativeZ], to: syntheticObject())
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(invalidNormal)))
    }

    func testNormalAndMetallicRoughnessMapsShareLinearImageBudget() throws {
        func image(_ color: [UInt8]) throws -> Data {
            try makePNG(width: 256, height: 256,
                        rgba: Array(repeating: color, count: 256 * 256).flatMap { $0 })
        }
        let normal = try image([128, 128, 255, 255])
        let metallicRoughness = try image([0, 128, 128, 255])
        var root = try addingNormalMapImages([normal], to: syntheticObject())
        root = try addingMetallicRoughnessImages([metallicRoughness], to: root)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .tooLarge)
        }
    }

    func testMetallicRoughnessRejectsNonopaquePNGAndRequiresTexCoordZero() throws {
        let png = try makePNG(width: 1, height: 1, rgba: [128, 64, 32, 128], alphaInfo: .last)
        var root = try syntheticObject()
        root = try addingMetallicRoughnessImages([png], to: root)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileBinary(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }

        root = try addingMetallicRoughnessImages([png], to: syntheticObject(), texCoord: 1)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }

        let zeroAlphaPixel: [UInt8] = [9, 128, 240, 0]
        let zeroAlphaPNG = try makePNG(width: 1, height: 1, rgba: zeroAlphaPixel, alphaInfo: .last)
        root = try addingMetallicRoughnessImages([zeroAlphaPNG], to: syntheticObject())
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }
    }

    func testLinearMapNeverSilentlyUnpremultipliesLowEightBitChannels() throws {
        let lowValuePNG = try makePNG(width: 1, height: 1, rgba: [1, 1, 1, 1], alphaInfo: .last)
        let root = try addingMetallicRoughnessImages([lowValuePNG], to: syntheticObject())
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }
    }

    func testMetallicRoughnessJPEGIsRejected() throws {
        let jpeg = try makeImage(width: 2, height: 2,
                                 rgba: Array(repeating: [UInt8(80), 120, 180, 255], count: 4).flatMap { $0 },
                                 type: "public.jpeg")
        let root = try addingMetallicRoughnessImages([jpeg], to: syntheticObject(), mimeType: "image/jpeg")
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileBinary(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .unsupported)
        }
    }

    func testMetallicRoughnessImagesRespectCombinedDecodedDataBudget() throws {
        func image(_ dimension: Int, color: [UInt8]) throws -> Data {
            var rgba = [UInt8]()
            rgba.reserveCapacity(dimension * dimension * 4)
            for _ in 0..<(dimension * dimension) { rgba.append(contentsOf: color) }
            return try makePNG(width: dimension, height: dimension, rgba: rgba)
        }
        let first = try image(SceneMesh.LinearTexture.maximumDimension, color: [24, 128, 220, 255])
        let second = try image(SceneMesh.LinearTexture.maximumDimension, color: [48, 96, 180, 255])
        let third = try image(1, color: [32, 112, 196, 255])
        let metallicRoughnessRoot = try addingMetallicRoughnessImages([first, second], to: syntheticObject())
        let root = try addingNormalMapImages([third], to: metallicRoughnessRoot)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .tooLarge)
        }
    }

    func test1024PixelBaseColorCompilesToBinaryV2ButNotLegacyJSON() throws {
        let dimension = SceneMesh.BaseColor.maximumDimension
        var pixels = [UInt8]()
        pixels.reserveCapacity(dimension * dimension * 4)
        var state: UInt32 = 0xA11C_E55
        for _ in 0..<(dimension * dimension) {
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            pixels.append(UInt8(truncatingIfNeeded: state))
            pixels.append(UInt8(truncatingIfNeeded: state >> 8))
            pixels.append(UInt8(truncatingIfNeeded: state >> 16))
            pixels.append(255)
        }
        let png = try makePNG(width: dimension, height: dimension, rgba: pixels)
        XCTAssertGreaterThan(png.count, 1024 * 1024,
                             "The regression needs an embedded image buffer above the previous 1 MiB cap.")
        let source = try json(syntheticObject(baseColorImages: [png]))

        let binary = try GLTFStaticMeshCompiler.compileBinary(source)
        XCTAssertGreaterThan(binary.count, StaticMeshPack.maximumBytes)
        XCTAssertLessThanOrEqual(binary.count, StaticMeshBinaryPack.maximumBytes)
        let texture = try XCTUnwrap(StaticMeshPack.decode(binary).materials[0].baseColor)
        XCTAssertEqual(texture.width, dimension)
        XCTAssertEqual(texture.height, dimension)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(source)) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .tooLarge)
        }
    }

    func testImportedMappedMaterialAndNormalMapRenderReadback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device is available for mapped-material renderer readback.")
        }
        let baseColorPNG = try makePNG(width: 2, height: 2,
                                       rgba: Array(repeating: [UInt8(160), 120, 80, 255], count: 4).flatMap { $0 })
        var scalarRoot = try syntheticObject(baseColorImages: [baseColorPNG])
        try setMaterialFactors(metallic: 0.7, roughness: 0.8, materialIndex: 0, in: &scalarRoot)
        let scalarMesh = try StaticMeshPack.decode(GLTFStaticMeshCompiler.compile(json(scalarRoot)))

        let materialDataPNG = try makePNG(width: 1, height: 1, rgba: [7, 32, 230, 255], alphaInfo: .last)
        var mappedSource = scalarRoot
        // The importer contract requires every texture on a mapped material, including base color,
        // to use trilinear minification. Keep the scalar-only baseline at linear minification.
        mappedSource["samplers"] = [["magFilter": 9729, "minFilter": 9987,
                                     "wrapS": 33071, "wrapT": 33071]]
        let mappedRoot = try addingMetallicRoughnessImages([materialDataPNG], to: mappedSource)
        let mappedMesh = try StaticMeshPack.decode(GLTFStaticMeshCompiler.compile(json(mappedRoot)))
        XCTAssertEqual(mappedMesh.materials[0].metallicRoughnessMap?.rgba, [7, 32, 230, 255])
        let normalPixels: [UInt8] = [220, 128, 180, 255]
        let normalPNG = try makePNG(width: 1, height: 1, rgba: normalPixels)
        let normalRoot = try addingNormalMapImages([normalPNG], to: mappedRoot)
        let normalMappedMesh = try StaticMeshPack.decode(GLTFStaticMeshCompiler.compile(json(normalRoot)))
        XCTAssertEqual(normalMappedMesh.materials[0].normalMap?.rgba, normalPixels)
        let reducedStrengthRoot = try addingNormalMapImages([normalPNG], to: mappedRoot, scale: 0)
        let reducedStrengthMesh = try StaticMeshPack.decode(
            GLTFStaticMeshCompiler.compile(json(reducedStrengthRoot)))
        XCTAssertEqual(reducedStrengthMesh.materials[0].normalMap?.rgba, normalPixels)
        XCTAssertEqual(reducedStrengthMesh.materials[0].normalScale, 0)
        let extremeStrengthRoot = try addingNormalMapImages(
            [normalPNG], to: mappedRoot, scale: Double(Float.greatestFiniteMagnitude))
        let extremeStrengthMesh = try StaticMeshPack.decode(
            GLTFStaticMeshCompiler.compile(json(extremeStrengthRoot)))
        XCTAssertEqual(extremeStrengthMesh.materials[0].normalScale, .greatestFiniteMagnitude)

        let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                                  playerStart: [1, 7], carStart: [1, 2], goal: [1, -32])
        func render(_ mesh: SceneMesh) throws -> [UInt8] {
            let renderer = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: layout,
                                              decoration: mesh)
            let size = 256
            let rowBytes = size * 4
            let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                            width: size, height: size,
                                                                            mipmapped: false)
            colorDescriptor.usage = .renderTarget
            colorDescriptor.storageMode = .private
            let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                            width: size, height: size,
                                                                            mipmapped: false)
            depthDescriptor.usage = .renderTarget
            depthDescriptor.storageMode = .private
            guard let color = device.makeTexture(descriptor: colorDescriptor),
                  let depth = device.makeTexture(descriptor: depthDescriptor),
                  let readback = device.makeBuffer(length: rowBytes * size, options: .storageModeShared),
                  let command = renderer.queue.makeCommandBuffer() else {
                throw XCTSkip("Metal could not allocate the bounded material readback fixture.")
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
            guard renderer.encode(scene: StreetSimulation(layout: layout).snapshot, aspect: 1,
                                  pass: pass, command: command) else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            guard let blit = command.makeBlitCommandEncoder() else {
                throw XCTSkip("Metal could not create a readback encoder.")
            }
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: size, height: size, depth: 1), to: readback,
                      destinationOffset: 0, destinationBytesPerRow: rowBytes,
                      destinationBytesPerImage: rowBytes * size)
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed, command.error?.localizedDescription ?? "")
            let pixels = readback.contents().assumingMemoryBound(to: UInt8.self)
            return Array(UnsafeBufferPointer(start: pixels, count: rowBytes * size))
        }

        let scalarPixels = try render(scalarMesh)
        let mappedPixels = try render(mappedMesh)
        let normalMappedPixels = try render(normalMappedMesh)
        let reducedStrengthPixels = try render(reducedStrengthMesh)
        let extremeStrengthPixels = try render(extremeStrengthMesh)
        XCTAssertEqual(normalMappedPixels.count, mappedPixels.count)
        var changedPixels = 0
        var maximumChannelDelta = 0
        var normalMapChangedPixels = 0
        var normalStrengthChangedPixels = 0
        var extremeStrengthChangedPixels = 0
        for offset in stride(from: 0, to: scalarPixels.count, by: 4) {
            let delta = (0..<3).map { abs(Int(scalarPixels[offset + $0]) - Int(mappedPixels[offset + $0])) }.max() ?? 0
            if delta > 2 { changedPixels += 1 }
            maximumChannelDelta = max(maximumChannelDelta, delta)
            let normalDelta = (0..<3).map {
                abs(Int(normalMappedPixels[offset + $0]) - Int(mappedPixels[offset + $0]))
            }.max() ?? 0
            if normalDelta > 2 { normalMapChangedPixels += 1 }
            let strengthDelta = (0..<3).map {
                abs(Int(reducedStrengthPixels[offset + $0]) - Int(normalMappedPixels[offset + $0]))
            }.max() ?? 0
            if strengthDelta > 2 { normalStrengthChangedPixels += 1 }
            let extremeDelta = (0..<3).map {
                abs(Int(extremeStrengthPixels[offset + $0]) - Int(normalMappedPixels[offset + $0]))
            }.max() ?? 0
            if extremeDelta > 2 { extremeStrengthChangedPixels += 1 }
        }
        XCTAssertGreaterThan(changedPixels, 25, "The imported linear map did not affect the rendered material pixels.")
        XCTAssertGreaterThan(maximumChannelDelta, 8)
        XCTAssertGreaterThan(normalMapChangedPixels, 25,
                             "The imported tangent-space normal map did not affect rendered pixels.")
        XCTAssertGreaterThan(normalStrengthChangedPixels, 25,
                             "A zero normalTexture.scale did not flatten the tangent normal.")
        XCTAssertGreaterThan(extremeStrengthChangedPixels, 25,
                             "Large above-one normal strength did not remain stable and visible.")
    }

    func testEmbeddedOpaqueJPEGCompilesToBoundedBaseColorMap() throws {
        let jpeg = try makeImage(width: 2, height: 2,
                                 rgba: Array(repeating: [UInt8(80), 120, 180, 255], count: 4).flatMap { $0 },
                                 type: "public.jpeg")
        let root = try syntheticObject(baseColorImages: [jpeg], mimeType: "image/jpeg")
        let pack = try GLTFStaticMeshCompiler.compile(json(root))
        let image = try XCTUnwrap(StaticMeshPack.decode(pack).materials[0].baseColor)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(image.rgba.count, 16)
    }

    func testBaseColorImageSubsetRejectsUnsupportedSamplingAlphaAndDecodeBudgets() throws {
        let opaque = try makePNG(width: 2, height: 2,
                                 rgba: Array(repeating: [UInt8(80), 120, 180, 255], count: 4).flatMap { $0 })
        var root = try syntheticObject(baseColorImages: [opaque])

        var images = try XCTUnwrap(root["images"] as? [[String: Any]])
        images[0] = ["uri": "../private.png", "mimeType": "image/png"]
        root["images"] = images
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject(baseColorImages: [opaque])
        var samplers = try XCTUnwrap(root["samplers"] as? [[String: Any]])
        samplers[0]["wrapS"] = 10497
        root["samplers"] = samplers
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject(baseColorImages: [opaque])
        images = try XCTUnwrap(root["images"] as? [[String: Any]])
        images[0]["mimeType"] = "image/jpeg"
        root["images"] = images
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject(baseColorImages: [
            makePNG(width: SceneMesh.BaseColor.maximumDimension + 1, height: 1,
                    rgba: Array(repeating: [UInt8(90), 100, 110, 255], count: SceneMesh.BaseColor.maximumDimension + 1)
                        .flatMap { $0 })
        ])
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        let transparent = try makePNG(width: 1, height: 1, rgba: [0, 0, 0, 0])
        root = try syntheticObject(baseColorImages: [transparent])
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        let firstBudgetImage = try makePNG(
            width: SceneMesh.BaseColor.maximumDimension, height: SceneMesh.BaseColor.maximumDimension,
            rgba: Array(repeating: [UInt8(60), 70, 80, 255],
                        count: SceneMesh.BaseColor.maximumDimension * SceneMesh.BaseColor.maximumDimension)
                .flatMap { $0 }
        )
        let secondBudgetImage = try makePNG(width: 182, height: 182,
                                            rgba: Array(repeating: [UInt8(90), 100, 110, 255], count: 182 * 182)
                                                .flatMap { $0 })
        root = try syntheticObject(baseColorImages: [firstBudgetImage, secondBudgetImage])
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .tooLarge)
        }
    }

    func testGLBValidatesChunkStructureAndBinaryPadding() throws {
        var root = try syntheticObject()
        var buffers = try XCTUnwrap(root["buffers"] as? [[String: Any]])
        let uri = try XCTUnwrap(buffers[0]["uri"] as? String)
        let prefix = "data:application/octet-stream;base64,"
        let binary = try XCTUnwrap(Data(base64Encoded: String(uri.dropFirst(prefix.count))))
        buffers[0] = ["byteLength": binary.count + 1]
        root["buffers"] = buffers
        let paddedBinary = binary + Data([0])
        let validPadded = try makeGLB(json(root), binary: paddedBinary)
        XCTAssertNoThrow(try GLTFStaticMeshCompiler.compileGLB(validPadded))

        var badMagic = validPadded
        badMagic[0] = 0
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(badMagic))

        var badLength = validPadded
        writeUInt32LE(UInt32(validPadded.count - 1), at: 8, in: &badLength)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(badLength))

        var badVersion = validPadded
        writeUInt32LE(1, at: 4, in: &badVersion)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(badVersion))

        var badChunk = validPadded
        badChunk[16] = 0
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(badChunk))

        var nonzeroPadding = validPadded
        nonzeroPadding[nonzeroPadding.count - 1] = 1
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(nonzeroPadding))

        var oversizedBinaryChunk = validPadded
        let binaryHeader = 20 + Int(readUInt32LE(validPadded, at: 12))
        writeUInt32LE(UInt32(GLTFStaticMeshCompiler.maximumBufferBytes + 4), at: binaryHeader,
                      in: &oversizedBinaryChunk)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(oversizedBinaryChunk))

        var extraChunk = validPadded
        appendUInt32LE(4, to: &extraChunk)
        appendUInt32LE(0x1234_5678, to: &extraChunk)
        extraChunk.append(contentsOf: [0, 0, 0, 0])
        writeUInt32LE(UInt32(extraChunk.count), at: 8, in: &extraChunk)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(extraChunk))

        buffers[0] = ["byteLength": binary.count]
        root["buffers"] = buffers
        let missingBinary = try makeGLB(json(root), binary: nil)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(missingBinary))
        let tooMuchPadding = try makeGLB(json(root), binary: binary + Data(repeating: 0, count: 4))
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(tooMuchPadding))

        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(Data(count: 19))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .malformed)
        }
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileGLB(
            Data(count: GLTFStaticMeshCompiler.maximumInputBytes + 1)
        )) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .tooLarge)
        }
    }

    func testRejectsExternalResourcesTransformsTexturesAndBadRanges() throws {
        var root = try syntheticObject()
        root["buffers"] = [["uri": "../asset.bin", "byteLength": 256]]
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        root["buffers"] = [["uri": "data:application/octet-stream;base64,AA==",
                            "byteLength": GLTFStaticMeshCompiler.maximumBufferBytes + 1]]
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        root["textures"] = []
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        root["nodes"] = [["mesh": 0, "translation": [0, 1, 0]]]
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        materials[0]["pbrMetallicRoughness"] = ["baseColorFactor": [-1e-50, 0.03, 0.02, 1],
                                                  "metallicFactor": 0, "roughnessFactor": 0.8]
        root["materials"] = materials
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        var accessors = try XCTUnwrap(root["accessors"] as? [[String: Any]])
        accessors[0]["count"] = 4097
        root["accessors"] = accessors
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        root["materials"] = Array(repeating: ["pbrMetallicRoughness": [:]], count: 17)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        var buffers = try XCTUnwrap(root["buffers"] as? [[String: Any]])
        let uri = try XCTUnwrap(buffers[0]["uri"] as? String)
        let prefix = "data:application/octet-stream;base64,"
        var binary = try XCTUnwrap(Data(base64Encoded: String(uri.dropFirst(prefix.count))))
        var outOfRange = Float(2048).bitPattern.littleEndian
        let replacement = withUnsafeBytes(of: &outOfRange) { Data($0) }
        binary.replaceSubrange(0..<4, with: replacement)
        buffers[0]["uri"] = prefix + binary.base64EncodedString()
        root["buffers"] = buffers
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        root = try syntheticObject()
        var views = try XCTUnwrap(root["bufferViews"] as? [[String: Any]])
        views[0]["byteOffset"] = 100_000
        root["bufferViews"] = views
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(json(root)))

        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(Data(count: GLTFStaticMeshCompiler.maximumInputBytes + 1))) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .tooLarge)
        }
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(Data())) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .malformed)
        }
        let nested = Data((String(repeating: "[", count: 17) + "0" + String(repeating: "]", count: 17)).utf8)
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(nested)) {
            XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .malformed)
        }
    }

    private func syntheticGLTF() throws -> Data { try json(syntheticObject()) }

    private func syntheticObject(baseColorImages: [Data] = [], mimeType: String = "image/png",
                                 firstTangents: [[Float]]? = nil) throws -> [String: Any] {
        var binary = Data()
        var views: [[String: Any]] = []
        var accessors: [[String: Any]] = []
        var primitives: [[String: Any]] = []

        func appendView(_ bytes: Data, target: Int) -> Int {
            while !binary.count.isMultiple(of: 4) { binary.append(0) }
            let viewIndex = views.count
            let offset = binary.count
            binary.append(bytes)
            views.append(["buffer": 0, "byteOffset": offset, "byteLength": bytes.count, "target": target])
            return viewIndex
        }
        func appendFloatView(_ values: [Float], count: Int, type: String) -> Int {
            var bytes = Data()
            for value in values {
                var bits = value.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { bytes.append(contentsOf: $0) }
            }
            let view = appendView(bytes, target: 34962)
            let accessor = accessors.count
            accessors.append(["bufferView": view, "componentType": 5126, "count": count, "type": type])
            return accessor
        }
        func appendIndexView() -> Int {
            var bytes = Data()
            for index: UInt16 in [0, 1, 2, 0, 2, 3] {
                var little = index.littleEndian
                withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
            }
            let view = appendView(bytes, target: 34963)
            let accessor = accessors.count
            accessors.append(["bufferView": view, "componentType": 5123, "count": 6, "type": "SCALAR"])
            return accessor
        }

        for (lower, upper) in [(Float(0.1), Float(1.0)), (Float(1.0), Float(1.9))] {
            let positions: [Float] = [lower, 0.5, 9, upper, 0.5, 9, upper, 4.2, 9, lower, 4.2, 9]
            let faceNormals: [Float] = [0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1]
            let uvs: [Float] = [0, 0, 1, 0, 1, 1, 0, 1]
            let position = appendFloatView(positions, count: 4, type: "VEC3")
            let normal = appendFloatView(faceNormals, count: 4, type: "VEC3")
            let uv = appendFloatView(uvs, count: 4, type: "VEC2")
            let indices = appendIndexView()
            let material = primitives.count
            var attributes = ["POSITION": position, "NORMAL": normal, "TEXCOORD_0": uv]
            if material == 0, let firstTangents {
                attributes["TANGENT"] = appendFloatView(firstTangents.flatMap { $0 },
                                                       count: firstTangents.count, type: "VEC4")
            }
            primitives.append(["attributes": attributes, "indices": indices, "material": material, "mode": 4])
        }

        var imageEntries: [[String: Any]] = []
        var textureEntries: [[String: Any]] = []
        if !baseColorImages.isEmpty {
            for (index, image) in baseColorImages.enumerated() {
                while !binary.count.isMultiple(of: 4) { binary.append(0) }
                let viewIndex = views.count
                let offset = binary.count
                binary.append(image)
                views.append(["buffer": 0, "byteOffset": offset, "byteLength": image.count])
                imageEntries.append(["bufferView": viewIndex, "mimeType": mimeType])
                textureEntries.append(["source": index, "sampler": 0])
            }
        }

        var root: [String: Any] = [
            "asset": ["version": "2.0", "generator": "AEGIS synthetic regression fixture"],
            "scene": 0, "scenes": [["nodes": [0]]], "nodes": [["mesh": 0]],
            "meshes": [["primitives": primitives]],
            "buffers": [["uri": "data:application/octet-stream;base64,\(binary.base64EncodedString())",
                         "byteLength": binary.count]],
            "bufferViews": views,
            "accessors": accessors,
            "materials": [
                ["pbrMetallicRoughness": ["baseColorFactor": [0.95, 0.03, 0.02, 1],
                                          "metallicFactor": 0, "roughnessFactor": 0.8]],
                ["pbrMetallicRoughness": ["baseColorFactor": [0.02, 0.08, 0.95, 1],
                                          "metallicFactor": 0.35, "roughnessFactor": 0.25]]
            ]
        ]
        if !baseColorImages.isEmpty {
            var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
            guard baseColorImages.count <= materials.count else {
                throw XCTSkip("The synthetic mesh has two material slots.")
            }
            for imageIndex in baseColorImages.indices {
                var pbr = try XCTUnwrap(materials[imageIndex]["pbrMetallicRoughness"] as? [String: Any])
                pbr["baseColorTexture"] = ["index": imageIndex, "texCoord": 0]
                materials[imageIndex]["pbrMetallicRoughness"] = pbr
            }
            root["materials"] = materials
            root["images"] = imageEntries
            root["textures"] = textureEntries
            root["samplers"] = [["magFilter": 9729, "minFilter": 9729, "wrapS": 33071, "wrapT": 33071]]
        }
        return root
    }

    private func setMetallicRoughnessTexture(_ textureIndex: Int, materialIndex: Int, texCoord: Int = 0,
                                            in root: inout [String: Any]) throws {
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        var pbr = try XCTUnwrap(materials[materialIndex]["pbrMetallicRoughness"] as? [String: Any])
        pbr["metallicRoughnessTexture"] = ["index": textureIndex, "texCoord": texCoord]
        materials[materialIndex]["pbrMetallicRoughness"] = pbr
        root["materials"] = materials
    }

    private func setNormalTexture(_ textureIndex: Int, materialIndex: Int, texCoord: Int = 0,
                                  scale: Double = 1, in root: inout [String: Any]) throws {
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        materials[materialIndex]["normalTexture"] = ["index": textureIndex, "texCoord": texCoord, "scale": scale]
        root["materials"] = materials
    }

    private func addingNormalMapImages(_ encodedImages: [Data], to source: [String: Any],
                                       mimeType: String = "image/png", texCoord: Int = 0,
                                       scale: Double = 1, includeTangents: Bool = true) throws -> [String: Any] {
        guard !encodedImages.isEmpty else { throw XCTSkip("A normal-map fixture needs at least one image.") }
        var root = source
        var binary = try binaryData(from: root).1
        var views = try XCTUnwrap(root["bufferViews"] as? [[String: Any]])
        var accessors = try XCTUnwrap(root["accessors"] as? [[String: Any]])
        var images = root["images"] as? [[String: Any]] ?? []
        var textures = root["textures"] as? [[String: Any]] ?? []
        var samplers = root["samplers"] as? [[String: Any]] ?? []
        if samplers.isEmpty {
            samplers = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        }
        for (materialIndex, encodedImage) in encodedImages.enumerated() {
            while !binary.count.isMultiple(of: 4) { binary.append(0) }
            let viewIndex = views.count
            let imageOffset = binary.count
            binary.append(encodedImage)
            views.append(["buffer": 0, "byteOffset": imageOffset, "byteLength": encodedImage.count])

            let imageIndex = images.count
            images.append(["bufferView": viewIndex, "mimeType": mimeType])
            let textureIndex = textures.count
            textures.append(["source": imageIndex, "sampler": 0])
            try setNormalTexture(textureIndex, materialIndex: materialIndex, texCoord: texCoord,
                                 scale: scale, in: &root)
        }

        if includeTangents {
            var meshes = try XCTUnwrap(root["meshes"] as? [[String: Any]])
            var primitives = try XCTUnwrap(meshes[0]["primitives"] as? [[String: Any]])
            for primitiveIndex in primitives.indices {
                while !binary.count.isMultiple(of: 4) { binary.append(0) }
                var tangentBytes = Data()
                for _ in 0..<4 {
                    for value in [Float(1), 0, 0, 1] {
                        var bits = value.bitPattern.littleEndian
                        withUnsafeBytes(of: &bits) { tangentBytes.append(contentsOf: $0) }
                    }
                }
                let viewIndex = views.count
                views.append(["buffer": 0, "byteOffset": binary.count,
                              "byteLength": tangentBytes.count, "target": 34962])
                binary.append(tangentBytes)
                let accessorIndex = accessors.count
                accessors.append(["bufferView": viewIndex, "componentType": 5126, "count": 4, "type": "VEC4"])
                var attributes = try XCTUnwrap(primitives[primitiveIndex]["attributes"] as? [String: Any])
                attributes["TANGENT"] = accessorIndex
                primitives[primitiveIndex]["attributes"] = attributes
            }
            meshes[0]["primitives"] = primitives
            root["meshes"] = meshes
        }

        var buffers = try XCTUnwrap(root["buffers"] as? [[String: Any]])
        buffers[0]["uri"] = "data:application/octet-stream;base64,\(binary.base64EncodedString())"
        buffers[0]["byteLength"] = binary.count
        root["buffers"] = buffers
        root["bufferViews"] = views
        root["accessors"] = accessors
        root["images"] = images
        root["textures"] = textures
        root["samplers"] = samplers
        return root
    }

    private func setMaterialFactors(metallic: Double, roughness: Double, materialIndex: Int,
                                    in root: inout [String: Any]) throws {
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        var pbr = try XCTUnwrap(materials[materialIndex]["pbrMetallicRoughness"] as? [String: Any])
        pbr["metallicFactor"] = metallic
        pbr["roughnessFactor"] = roughness
        materials[materialIndex]["pbrMetallicRoughness"] = pbr
        root["materials"] = materials
    }

    private func addingMetallicRoughnessImages(_ encodedImages: [Data], to source: [String: Any],
                                               mimeType: String = "image/png", texCoord: Int = 0) throws -> [String: Any] {
        guard !encodedImages.isEmpty else { throw XCTSkip("A texture fixture needs at least one image.") }
        var root = source
        var binary = try binaryData(from: root).1
        var views = try XCTUnwrap(root["bufferViews"] as? [[String: Any]])
        var images = root["images"] as? [[String: Any]] ?? []
        var textures = root["textures"] as? [[String: Any]] ?? []
        var samplers = root["samplers"] as? [[String: Any]] ?? []
        if samplers.isEmpty {
            samplers = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        }
        for (materialIndex, encodedImage) in encodedImages.enumerated() {
            while !binary.count.isMultiple(of: 4) { binary.append(0) }
            let viewIndex = views.count
            let imageOffset = binary.count
            binary.append(encodedImage)
            views.append(["buffer": 0, "byteOffset": imageOffset, "byteLength": encodedImage.count])

            let imageIndex = images.count
            images.append(["bufferView": viewIndex, "mimeType": mimeType])
            let textureIndex = textures.count
            textures.append(["source": imageIndex, "sampler": 0])
            try setMetallicRoughnessTexture(textureIndex, materialIndex: materialIndex, texCoord: texCoord,
                                            in: &root)
        }
        var buffers = try XCTUnwrap(root["buffers"] as? [[String: Any]])
        buffers[0]["uri"] = "data:application/octet-stream;base64,\(binary.base64EncodedString())"
        buffers[0]["byteLength"] = binary.count
        root["buffers"] = buffers
        root["bufferViews"] = views
        root["images"] = images
        root["textures"] = textures
        root["samplers"] = samplers
        return root
    }

    private func binaryData(from source: [String: Any]) throws -> ([String: Any], Data) {
        var root = source
        var buffers = try XCTUnwrap(root["buffers"] as? [[String: Any]])
        let uri = try XCTUnwrap(buffers[0]["uri"] as? String)
        let prefix = "data:application/octet-stream;base64,"
        let binary = try XCTUnwrap(Data(base64Encoded: String(uri.dropFirst(prefix.count))))
        buffers[0] = ["byteLength": binary.count]
        root["buffers"] = buffers
        return (root, binary)
    }

    private func makePNG(width: Int, height: Int, rgba: [UInt8],
                         alphaInfo: CGImageAlphaInfo = .premultipliedLast) throws -> Data {
        try makeImage(width: width, height: height, rgba: rgba, type: "public.png", alphaInfo: alphaInfo)
    }

    private func makeImage(width: Int, height: Int, rgba: [UInt8], type: String,
                           alphaInfo: CGImageAlphaInfo = .premultipliedLast) throws -> Data {
        guard rgba.count == width * height * 4,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: alphaInfo.rawValue)
                                      .union(.byteOrder32Big), provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else {
            throw XCTSkip("Could not create the synthetic PNG fixture.")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil) else {
            throw XCTSkip("ImageIO could not create the synthetic image fixture.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw XCTSkip("Image fixture encoding failed.") }
        return output as Data
    }

    private func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func makeGLB(_ json: Data, binary: Data?) throws -> Data {
        var jsonChunk = json
        while !jsonChunk.count.isMultiple(of: 4) { jsonChunk.append(0x20) }
        var binaryChunk: Data?
        if var padded = binary {
            while !padded.count.isMultiple(of: 4) { padded.append(0) }
            binaryChunk = padded
        }
        let binaryChunkSize = binaryChunk.map { 8 + $0.count } ?? 0
        let totalLength = 12 + 8 + jsonChunk.count + binaryChunkSize
        var result = Data()
        appendUInt32LE(0x4654_6C67, to: &result)
        appendUInt32LE(2, to: &result)
        appendUInt32LE(UInt32(totalLength), to: &result)
        appendUInt32LE(UInt32(jsonChunk.count), to: &result)
        appendUInt32LE(0x4E4F_534A, to: &result)
        result.append(jsonChunk)
        if let binaryChunk {
            appendUInt32LE(UInt32(binaryChunk.count), to: &result)
            appendUInt32LE(0x004E_4942, to: &result)
            result.append(binaryChunk)
        }
        return result
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private func writeUInt32LE(_ value: UInt32, at offset: Int, in data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }
}
