import AegisAssets
import AegisCore
@testable import AegisMetal
import Foundation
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

        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device is available for the renderer-consumption check.")
        }
        let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                                  playerStart: [1, 7], carStart: [1, 2], goal: [1, -32])
        let scene = StreetSimulation(layout: layout).snapshot
        let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, decoration: mesh)
        let size = 256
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
            XCTFail("The imported collection was rejected by the renderer.")
            return
        }
        guard let blit = command.makeBlitCommandEncoder() else { throw XCTSkip("No Metal blit encoder.") }
        blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: size, height: size, depth: 1), to: readback, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * size)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed, command.error?.localizedDescription ?? "")
        let pixels = readback.contents().assumingMemoryBound(to: UInt8.self)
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

    private func syntheticObject() throws -> [String: Any] {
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
            primitives.append(["attributes": ["POSITION": position, "NORMAL": normal, "TEXCOORD_0": uv],
                               "indices": indices, "material": material, "mode": 4])
        }

        return [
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
