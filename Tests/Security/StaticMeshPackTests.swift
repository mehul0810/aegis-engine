import AegisAssets
import Foundation
import XCTest

final class StaticMeshPackTests: XCTestCase {
    func testBoundedIndexedMesh() throws {
        let mesh = try StaticMeshPack.decode(bytes())
        XCTAssertEqual(mesh.vertices.count, 3)
        XCTAssertEqual(mesh.indices, [0, 1, 2])
        XCTAssertEqual(mesh.linearColor, [0.3, 0.5, 0.7])
    }

    func testRejectsInvalidIndexNormalTriangleAndVersion() throws {
        let bad: [[String: Any]] = [
            ["indices": [0, 1, 3]], ["indices": [0, 1, 1]], ["indices": [0, 1]],
            ["linearColor": [0, 1, 9]],
            ["vertices": [[0,0,0,0,0,0], [1,0,0,0,1,0], [0,0,1,0,1,0]]],
            ["vertices": [[1025,0,0,0,1,0], [1,0,0,0,1,0], [0,0,1,0,1,0]]],
        ]
        for mutation in bad {
            XCTAssertThrowsError(try StaticMeshPack.decode(bytes(mutation))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(bytes(["version": 3]))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .unsupportedVersion(3))
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(Data(count: StaticMeshPack.maximumBytes + 1))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .tooLarge)
        }
    }

    func testTexturedV2AndBounds() throws {
        let vertices: [[Double]] = [[0,0,0,0,1,0,0,0], [1,0,0,0,1,0,1,0], [0,0,1,0,1,0,0,1]]
        let sample = Data([0, 64, 128, 255]).base64EncodedString()
        let pixel: [String: Any] = ["width": 1, "height": 1, "srgbRGBA": sample]
        let v2: [String: Any] = ["version": 2, "vertices": vertices, "baseColor": pixel]
        let mesh = try StaticMeshPack.decode(bytes(v2))
        XCTAssertEqual(mesh.vertices[1].uv, [1, 0])
        XCTAssertEqual(mesh.baseColor?.rgba, [0, 64, 128, 255])
        var invalidUV = vertices
        invalidUV[0][6] = -1
        let cases: [[String: Any]] = [
            ["version": 1], ["vertices": invalidUV],
            ["baseColor": ["width": Int.max, "height": 1, "srgbRGBA": sample]],
            ["baseColor": ["width": 2, "height": 1, "srgbRGBA": sample]],
            ["baseColor": ["width": 1, "height": 1, "srgbRGBA": "!!!!!!!!"]],
        ]
        for mutation in cases {
            let invalid = v2.merging(mutation) { _, new in new }
            XCTAssertThrowsError(try StaticMeshPack.decode(bytes(invalid))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
    }
    private func bytes(_ change: [String: Any] = [:]) throws -> Data {
        let fixture: [String: Any] = ["version": 1, "linearColor": [0.3, 0.5, 0.7], "indices": [0,1,2],
                                    "vertices": [[0,0,0,0,1,0], [1,0,0,0,1,0], [0,0,1,0,1,0]]]
        return try JSONSerialization.data(withJSONObject: fixture.merging(change) { _, new in new })
    }
}
