import AegisAssets
import CryptoKit
import Foundation
import XCTest

final class CharacterAssetPackTests: XCTestCase {
    /// A minimum triangle in each mandatory ACL2 material slot. No human assets.
    private func fixture(wrist: Float = 11, tint: Float = 1) -> Data {
        var data = Data("ACL2M00".utf8)
        data.append(7)
        func integer(_ n: UInt32) {
            withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) }
        }
        func scalar(_ f: Float) { integer(f.bitPattern) }
        scalar(175)
        for i in 0..<27 {
            scalar(i == 10 ? wrist : Float(i+1))
            scalar(1)
            scalar(0)
        }
        let sizes = [1024,512,1024,512,256,512,0]
        for (slot, edge) in sizes.enumerated() {
            integer(UInt32(edge))
            scalar(slot == 2 ? tint : 1)
            scalar(1)
            scalar(1)
            scalar(0.5)
            data.append(Data(repeating: 0, count: edge*edge*4))
        }
        for slot in sizes.indices {
            integer(UInt32(slot))
            integer(3)
            integer(3)
            for (x,y): (Float,Float) in [(0,0),(1,0),(0,1)] {
                [x,y,0,0,0,1].forEach(scalar)
                integer(0)
                [1,0,0,0,0,0].forEach(scalar)
            }
            data.append(contentsOf: [0,0,1,0,2,0])
        }
        data.append(contentsOf: SHA256.hash(data: data))
        return data
    }

    func testSliceChecksumDimensionsAndCompatibleReplacement() throws {
        let initial = fixture()
        let entire = Data([9,8,7]) + initial
        let first = try CharacterAssetPack(data: entire.dropFirst(3))
        XCTAssertEqual(first.name, "M00")
        XCTAssertEqual(first.sha256, Array(SHA256.hash(data: initial)))
        XCTAssertEqual(first.bindings.count, 7)
        XCTAssertFalse(first.acceptsWardrobe(try CharacterAssetPack(data: fixture(wrist: 11.2))))
        XCTAssertThrowsError(try CharacterAssetPack(data: initial.dropLast()))
        var altered = Data(initial.dropLast(32))
        altered[336] = 255
        altered.append(contentsOf: SHA256.hash(data: altered))
        XCTAssertThrowsError(try CharacterAssetPack(data: altered))
        let next = try CharacterAssetPack(data: fixture(tint: 0.6))
        XCTAssertNotEqual(first.sha256, next.sha256)
        XCTAssertTrue(first.acceptsWardrobe(next))
    }

    func testRejectsOversizeAndShortInputsBeforeDecoding() {
        for count in [0, 1, 343, CharacterAssetPack.maximumBytes+1] {
            XCTAssertThrowsError(try CharacterAssetPack(data: Data(repeating: 0, count: count)))
        }
    }
}
