import AegisAssets
import AegisCore
import Foundation
import XCTest

final class SkinnedMeshPackTests: XCTestCase {
    private func pack() throws -> [String: Any] {
        let vertices: [[Float]] = [[0, 0, 0, 0, 0, 1], [1, 0, 0, 0, 0, 1], [0, 1, 0, 0, 0, 1]]
        let mesh = try JSONSerialization.data(withJSONObject: [
            "version": 1, "vertices": vertices, "indices": [0, 1, 2], "linearColor": [1, 0, 0]
        ])
        let identity = [0, 0, 0, 0, 0, 0, 1, 1, 1, 1]
        let moved = [0, 2, 0, 0, 0, 0, 1, 1, 1, 1]
        let keys: [[String: Any]] = [["time": 0, "local": identity], ["time": 1, "local": moved]]
        let tracks: [[String: Any]] = [["joint": 1, "keys": keys]]
        let joints: [[String: Any]] = [["id": 1, "rest": identity], ["id": 2, "parent": 0, "rest": identity]]
        let influence = ["joints": [0, 1, 0, 0], "weights": [0, 1, 0, 0]]
        return ["version": 1, "skeletonID": 77, "mesh": mesh.base64EncodedString(), "joints": joints,
                "influences": Array(repeating: influence, count: 3), "clip": ["duration": 1, "tracks": tracks]]
    }

    func testPackBuildsUsableSkinAndClipWithJSONOrBinaryMesh() throws {
        var raw = try pack()
        let json = try JSONSerialization.data(withJSONObject: raw)
        let source = try SkinnedMeshPack.decode(json)
        XCTAssertEqual(source.binding.skeleton.id, 77)
        XCTAssertEqual(source.binding.mesh.indices, [0, 1, 2])
        XCTAssertEqual(source.binding.influences[0].jointIndices.y, 1)
        let pose = try XCTUnwrap(source.clip.sample(at: 0.5))
        XCTAssertEqual(pose.locals[1].translation, [0, 1, 0])
        XCTAssertEqual(source.binding.palette(for: pose)?.count, 2)

        raw["mesh"] = try StaticMeshPack.encodeBinary(source.binding.mesh).base64EncodedString()
        let binaryMesh = try SkinnedMeshPack.decode(JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(binaryMesh.binding.mesh, source.binding.mesh)
        XCTAssertEqual(binaryMesh.clip.sample(at: 0.5)?.locals, pose.locals)
    }

    func testRejectsBadVersionMeshHierarchyWeightsAndKeys() throws {
        let valid = try pack()
        func check(field: String, value: Any, error: SkinnedMeshPack.Rejection) throws {
            var altered = valid
            altered[field] = value
            let data = try JSONSerialization.data(withJSONObject: altered)
            XCTAssertThrowsError(try SkinnedMeshPack.decode(data)) {
                XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, error)
            }
        }
        try check(field: "version", value: 2, error: .unsupportedVersion(2))
        try check(field: "mesh", value: "outside.mesh", error: .invalidMesh)
        try check(field: "mesh", value: Data(String(repeating: "[", count: 20).utf8).base64EncodedString(), error: .invalidMesh)
        try check(field: "joints", value: [["id": 1, "parent": 0, "rest": [0, 0, 0, 0, 0, 0, 1, 1, 1, 1]]],
                  error: .invalidRig)
        try check(field: "influences", value: Array(repeating: ["joints": [0, 1, 0, 2], "weights": [1, 0, 0, 0]], count: 3),
                  error: .invalidRig)
        try check(field: "influences", value: Array(repeating: ["joints": [0, 1, 0, 0], "weights": [1, 1, 0, 0]], count: 3),
                  error: .invalidRig)
        let keys: [[String: Any]] = [["time": 0, "local": [0, 0, 0, 0, 0, 0, 1, 1, 1, 1]]]
        try check(field: "clip", value: ["duration": 1, "tracks": [["joint": 2, "keys": keys]]], error: .invalidClip)
    }

    func testRespectsByteStructureJointAndKeyBudgets() throws {
        let data = try JSONSerialization.data(withJSONObject: pack())
        let profiles: [(Int, Int, Int, Int, SkinnedMeshPack.Rejection)] = [
            (data.count - 1, 2, 2, 1000, .tooLarge),
            (data.count, 2, 2, 1, .tooLarge),
            (data.count, 1, 2, 1000, .invalidRig),
            (data.count, 2, 1, 1000, .invalidClip)
        ]
        for (bytes, joints, keys, tokens, error) in profiles {
            let limits = try XCTUnwrap(SkinnedMeshPack.Limits(maximumBytes: bytes, maximumJoints: joints,
                                                              maximumKeyframes: keys, maximumJSONTokens: tokens))
            XCTAssertThrowsError(try SkinnedMeshPack.decode(data, limits: limits)) {
                XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, error)
            }
        }
        let nested = String(repeating: "[", count: 17) + String(repeating: "]", count: 17)
        XCTAssertThrowsError(try SkinnedMeshPack.decode(Data(nested.utf8))) {
            XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, .malformed)
        }
    }

    func testLocalReadRejectsSymlinkAndDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("asset.json")
        let link = directory.appendingPathComponent("link.json")
        try JSONSerialization.data(withJSONObject: pack()).write(to: file)
        XCTAssertEqual(try SkinnedMeshPack.read(from: file).clip.keyframeCount, 2)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        for invalid in [link, directory] {
            XCTAssertThrowsError(try SkinnedMeshPack.read(from: invalid)) {
                XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, .invalidFile)
            }
        }
    }
}
