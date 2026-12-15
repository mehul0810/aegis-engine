@testable import AegisAssets
@testable import AegisMetal
import CoreGraphics
import Foundation
import ImageIO
import XCTest

final class StaticMaterialAlphaV1Tests: XCTestCase {
    private func fixture(_ path: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(path)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testMaskPackKeepsStraightRGBAAndRejectsCorruption() throws {
        var root = try fixture("AlphaMaskV1/grille.gltf")
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        var pbr = try XCTUnwrap(materials[0]["pbrMetallicRoughness"] as? [String: Any])
        pbr["baseColorFactor"] = [1, 1, 1, 0.75]
        materials[0]["pbrMetallicRoughness"] = pbr
        materials[0]["alphaCutoff"] = 0.375
        root["materials"] = materials
        let source = try JSONSerialization.data(withJSONObject: root)
        let pack = try GLTFStaticMeshCompiler.compileMask(source)
        XCTAssertEqual(try GLTFStaticMeshCompiler.compileMask(source), pack)
        XCTAssertThrowsError(try StaticMeshBinaryPack.decode(pack))
        for offset in [7, 8, 16, 24, pack.count - 1] {
            var damaged = pack
            damaged[offset] ^= 1
            XCTAssertThrowsError(try StaticMaskPack.decode(damaged))
        }
        XCTAssertThrowsError(try StaticMaskPack.decode(pack.dropLast()))
        let recovered = try StaticMaskPack.decode(pack)
        XCTAssertEqual(recovered.cutoff, 0.375)
        XCTAssertEqual(recovered.factor, 0.75)
        let row: [UInt8] = [255, 0, 128, 127]
        let pixels = Array(repeating: row, count: 4).flatMap { $0 }.flatMap { a -> [UInt8] in [180, 96, 32, a] }
        XCTAssertEqual(recovered.mesh.baseColor?.rgba, pixels)
        root["materials"] = [materials[0].merging(["normalTexture": ["index": 0]]) { _, new in new }]
        XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileMask(JSONSerialization.data(withJSONObject: root)))
        for mode in ["BLEND", "OPAQUE", "UNSUPPORTED"] {
            materials[0]["alphaMode"] = mode
            root["materials"] = materials
            XCTAssertThrowsError(try GLTFStaticMeshCompiler.compileMask(JSONSerialization.data(withJSONObject: root)))
        }
    }

    func testZeroCutoffKeepsColorEvenAtZeroAlpha() throws {
        let image: [UInt8] = [255, 0, 0, 0, 255, 0, 0, 0]
        let levels = try XCTUnwrap(MaterialMipChain.makeCutout(width: 2, height: 1, rgba: image,
                                                               cutoff: 0, factor: 0))
        XCTAssertEqual(levels.last?.rgba, [255, 0, 0, 0])
    }

    func testGrilleCoverageUsesLinearAlpha() throws {
        let root = try fixture("AlphaMaskV1/grille.gltf")
        let materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        let alpha = try GLTFStaticMeshCompiler.baseColorParametersV1(materials[0]).alpha
        XCTAssertEqual(alpha, .mask(cutoff: 0.5, factor: 1))

        let buffers = try XCTUnwrap(root["buffers"] as? [[String: Any]])
        let uri = try XCTUnwrap(buffers[0]["uri"] as? String)
        let payload = try XCTUnwrap(uri.split(separator: ",").last)
        let binary = try XCTUnwrap(Data(base64Encoded: String(payload)))
        let views = try XCTUnwrap(root["bufferViews"] as? [[String: Int]])
        let images = try XCTUnwrap(root["images"] as? [[String: Any]])
        let view = views[try XCTUnwrap(images[0]["bufferView"] as? Int)]
        let start = try XCTUnwrap(view["byteOffset"])
        let count = try XCTUnwrap(view["byteLength"])
        let png = binary.subdata(in: start..<(start + count))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 4)
        var pixels = [UInt8](repeating: 0, count: 64)
        try pixels.withUnsafeMutableBytes { storage in
            let context = try XCTUnwrap(CGContext(data: storage.baseAddress, width: 4, height: 4,
                                                  bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let samples = stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }
        let row: [UInt8] = [255, 0, 128, 127]
        XCTAssertEqual(samples, Array(repeating: row, count: 4).flatMap { $0 })
        let expectedRow = [true, false, true, false]
        XCTAssertEqual(samples.map(alpha.covers), Array(repeating: expectedRow, count: 4).flatMap { $0 })

        // Only alpha enters this reference. The bitmap's RGB channels are premultiplied.
        let levels = try XCTUnwrap(MaterialMipChain.make(width: 4, height: 4, rgba: pixels, encoding: .sRGB))
        let survivors = levels.map { level in
            stride(from: 3, to: level.rgba.count, by: 4).filter { alpha.covers(alphaByte: level.rgba[$0]) }.count
        }
        XCTAssertEqual(levels.map { $0.width * $0.height }, [16, 4, 1])
        XCTAssertEqual(survivors, [8, 4, 1], "The ordinary mip chain closes both gaps at the first reduction.")

        // Use the fixture's actual alpha bytes with a straight, constant RGB.
        let straight: [UInt8] = samples.flatMap { a -> [UInt8] in [17, 42, 255, a] }
        let mask = try XCTUnwrap(MaterialMipChain.makeCutout(width: 4, height: 4, rgba: straight,
                                                             cutoff: 0.5, factor: 1))
        XCTAssertEqual(mask.first?.rgba, straight)
        XCTAssertEqual(mask.map { level in
            stride(from: 3, to: level.rgba.count, by: 4).map { alpha.covers(alphaByte: level.rgba[$0]) }
        }, [Array(repeating: expectedRow, count: 4).flatMap { $0 }, expectedRow, [true]])
    }

    func testCutoutReductionRejectsInvalidInputAndIgnoresHiddenColor() throws {
        let pixels: [UInt8] = [255, 0, 0, 255, 0, 0, 255, 0]
        func reduce(_ cutoff: Double, _ factor: Double) -> [MaterialMipChain.Level]? {
            MaterialMipChain.makeCutout(width: 2, height: 1, rgba: pixels, cutoff: cutoff, factor: factor)
        }
        XCTAssertNil(reduce(.nan, 1))
        XCTAssertNil(reduce(-1, 1))
        XCTAssertNil(reduce(1, .infinity))
        XCTAssertNil(MaterialMipChain.makeCutout(width: 2, height: 2, rgba: pixels, cutoff: 0.5, factor: 1))
        XCTAssertEqual(try XCTUnwrap(reduce(0.5, 0.5)?.last).rgba, [255, 0, 0, 255])
        XCTAssertEqual(try XCTUnwrap(reduce(0, 0)?.last).rgba, [188, 0, 188, 128])
        XCTAssertEqual(try XCTUnwrap(reduce(1.5, 1)?.last).rgba, [255, 0, 0, 128])
    }

    func testOddCutoutCountsRoundFromBaseWithoutDrift() throws {
        for n in 0...35 {
            let pixels: [UInt8] = (0..<35).flatMap { i -> [UInt8] in [0, 255, 0, i < n ? 255 : 0] }
            let levels = try XCTUnwrap(MaterialMipChain.makeCutout(width: 7, height: 5, rgba: pixels,
                                                                    cutoff: 0.5, factor: 1))
            for level in levels {
                let count = stride(from: 3, to: level.rgba.count, by: 4).filter { level.rgba[$0] >= 128 }.count
                XCTAssertEqual(count, Int((Double(n * level.width * level.height) / 35).rounded()))
            }
        }
    }

    func testCutoffAndFactorBoundaries() throws {
        let mask = try StaticMaterialAlphaV1(mode: "MASK", cutoff: nil, factor: 0.5)
        XCTAssertTrue(mask.covers(alphaByte: 255))
        XCTAssertFalse(mask.covers(alphaByte: 254))
        XCTAssertTrue(try StaticMaterialAlphaV1(mode: "MASK", cutoff: 0, factor: 0).covers(alphaByte: 0))
        XCTAssertFalse(try StaticMaterialAlphaV1(mode: "MASK", cutoff: 1.1, factor: 1).covers(alphaByte: 255))
        XCTAssertTrue(try StaticMaterialAlphaV1(mode: nil, cutoff: nil, factor: 1).covers(alphaByte: 0))
        for value in [Double.nan, -.infinity, .infinity, -0.01] {
            XCTAssertThrowsError(try StaticMaterialAlphaV1(mode: "MASK", cutoff: value, factor: 1))
        }
        for value in [Double.nan, -.infinity, .infinity, -0.01, 1.01] {
            XCTAssertThrowsError(try StaticMaterialAlphaV1(mode: "MASK", cutoff: nil, factor: value))
        }
    }

    func testOpaqueOutputParityAndMaskDiagnostics() throws {
        var root = try fixture("AssetManifestV1/street-corner.gltf")
        let encoders = [GLTFStaticMeshCompiler.compile, GLTFStaticMeshCompiler.compileBinary]
        func data() throws -> Data { try JSONSerialization.data(withJSONObject: root, options: .sortedKeys) }
        let original = try data()
        var materials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        materials[0]["alphaMode"] = "OPAQUE"
        root["materials"] = materials
        for encode in encoders {
            XCTAssertEqual(try encode(original), try encode(data()))
        }

        root = try fixture("AlphaMaskV1/grille.gltf")
        let grilleMaterials = try XCTUnwrap(root["materials"] as? [[String: Any]])
        let pbr = try XCTUnwrap(grilleMaterials[0]["pbrMetallicRoughness"])
        let cases: [([String: Any], StaticMaterialAlphaError)] = [
            (grilleMaterials[0], .maskPackUnavailable),
            (["alphaMode": "BLEND"], .unsupportedBlend),
            (["name": "Glass", "alphaMode": "BLEND", "doubleSided": true], .unsupportedBlend),
            (["alphaMode": "BLENDED", "pbrMetallicRoughness": pbr], .unknownMode),
            (["alphaMode": "MASK", "alphaCutoff": -0.1, "pbrMetallicRoughness": pbr], .invalidMaskAlpha),
            (["alphaMode": "MASK", "pbrMetallicRoughness": ["baseColorFactor": [1, 1, 1, 1.1]]], .invalidMaskAlpha),
            (["pbrMetallicRoughness": ["baseColorFactor": [1, 1, 1, 0.5]]], .invalidOpaqueAlpha),
            (["alphaMode": "OPAQUE", "alphaCutoff": 0.5, "pbrMetallicRoughness": pbr], .invalidOpaqueAlpha)
        ]
        for (material, expected) in cases {
            root["materials"] = [material]
            for encode in encoders {
                XCTAssertThrowsError(try encode(data())) { XCTAssertEqual($0 as? StaticMaterialAlphaError, expected) }
            }
        }
        for (field, value): (String, Any) in [("alphaCutoff", true), ("alphaCutoff", "0.5"), ("alphaMode", NSNull())] {
            var material = grilleMaterials[0]
            material[field] = value
            root["materials"] = [material]
            XCTAssertThrowsError(try GLTFStaticMeshCompiler.compile(data())) {
                XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .malformed)
            }
        }
    }
}
