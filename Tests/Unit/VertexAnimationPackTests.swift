import AegisAssets
import CryptoKit
import XCTest

final class VertexAnimationPackTests: XCTestCase {
    private func fixture(index: UInt8 = 2, normal: UInt8 = 127, extra: Bool = false, weights: [UInt8]? = nil) -> Data {
        var bytes = Data((weights == nil ? "AVP1" : "AVP2").utf8)
        for n: UInt8 in [1,1,2,3,3] { bytes.append(contentsOf: [n,0,0,0]) }
        bytes.append(contentsOf: [0,0,1,0,index,0])
        bytes.append(Data(repeating: 128, count: 12))
        if let weights { bytes.append(contentsOf: weights) }
        for _ in 0..<6 {
            bytes.append(contentsOf: [0,0,1,0,0,0,0,0,255,normal,0,0])
        }
        if extra { bytes.append(1) }
        bytes.append(contentsOf: SHA256.hash(data: bytes))
        return bytes
    }

    func testBadGeometryAndIntegrityCannotPublishPartialParts() throws {
        var damaged = fixture()
        damaged[40] ^= 1
        for invalid in [damaged, fixture(index: 3), fixture(normal: 0), fixture(extra: true), fixture().dropLast()] {
            XCTAssertThrowsError(try VertexAnimationPack(data: invalid))
        }
        let pack = try VertexAnimationPack(data: fixture())
        XCTAssertEqual(pack.parts.first?.poses.count, 72)
        XCTAssertEqual(pack.framesPerClip, 2)
    }

    func testLayerBudgetAndLegacyRecovery() throws {
        for weights: [UInt8] in [[255,1,0,0,0,0], [0,0,0,0,0], [0,0,0,0,0,0,0]] {
            XCTAssertThrowsError(try VertexAnimationPack(data: fixture(weights: weights)))
        }
        let weights: [UInt8] = [255,0,20,235,0,0]
        let part = try VertexAnimationPack(data: fixture(weights: weights)).parts[0]
        let legacy = try VertexAnimationPack(data: fixture()).parts[0]
        XCTAssertEqual(part.layerWeights, Data(weights))
        XCTAssertNil(legacy.layerWeights)
        XCTAssertEqual(part.poses, legacy.poses)
    }
}
