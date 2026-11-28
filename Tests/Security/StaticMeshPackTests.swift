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
        XCTAssertThrowsError(try StaticMeshPack.decode(bytes(["version": 2]))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .unsupportedVersion(2))
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(Data(count: StaticMeshPack.maximumBytes + 1))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .tooLarge)
        }
    }

    private func bytes(_ change: [String: Any] = [:]) throws -> Data {
        let fixture: [String: Any] = ["version": 1, "linearColor": [0.3, 0.5, 0.7], "indices": [0,1,2],
                                    "vertices": [[0,0,0,0,1,0], [1,0,0,0,1,0], [0,0,1,0,1,0]]]
        return try JSONSerialization.data(withJSONObject: fixture.merging(change) { _, new in new })
    }
}
