import AegisAssets
import AegisCore
import Foundation
import simd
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

extension SkinnedMeshPackTests {
    func testBodyPackBindsProvenanceLimitsAndRejectsInvalidKeys() throws {
        let original = try SkinnedMeshPack.decode(JSONSerialization.data(withJSONObject: pack()))
        XCTAssertNil(original.body)
        let rig = original.binding.skeleton
        typealias Limit = SkeletalBody.JointLimit
        let base = try XCTUnwrap(Limit(jointID: 1, localAxis: [0,0,1], twistRadians: [-1,1], maximumSwingRadians: 0))
        let pair = try XCTUnwrap(Limit.Coupling(parentRatio: 0.5, toleranceRadians: 0.01))
        let tip = try XCTUnwrap(Limit(jointID: 2, localAxis: [0,0,1], twistRadians: [-1,1],
                                     maximumSwingRadians: 0, coupling: pair))
        let body = try XCTUnwrap(SkeletalBody(version: 1, skeletonID: 77, skeleton: rig,
            source: .measured(referenceID: UInt64.max), kilograms: 3,
            segments: [.init(jointID: 2, kilograms: 1, localCenter: [0,1,0]),
                       .init(jointID: 1, kilograms: 2, localCenter: [0,0,0])],
            landmarks: [.init(id: 5, jointID: 2, localPoint: [1,0,0], localAxis: [0,0,1])],
            jointLimits: [tip,base]))
        // The original V1 clip translates the constrained link.
        XCTAssertThrowsError(try SkinnedMeshPack.encode(binding: original.binding, clip: original.clip, body: body))
        let rest = rig.restPose.locals[0]
        let clip = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
            .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: rest),
                                            .init(timeSeconds: 1, transform: rest)])
        ], maximumKeyframes: 2))
        let bytes = try SkinnedMeshPack.encode(binding: original.binding, clip: clip, body: body)
        let loaded = try SkinnedMeshPack.decode(bytes)
        let profile = try XCTUnwrap(loaded.body)
        XCTAssertEqual(profile.source, .measured(referenceID: UInt64.max))
        XCTAssertEqual(try SkinnedMeshPack.encode(binding: loaded.binding, clip: loaded.clip, body: profile), bytes)
        let sample = try XCTUnwrap(profile.sample(rig.restPose))
        XCTAssertEqual(sample.centerOfMass.y, 1.0/3, accuracy: 1e-10)
        XCTAssertEqual(sample.landmarks[5]?.point, [1,0,0])
        var bent = rig.restPose.locals
        bent[0] = try XCTUnwrap(.init(rotationXYZW: simd_quatf(angle: 0.5, axis: [0,0,1]).vector))
        XCTAssertNil(profile.sample(try XCTUnwrap(rig.pose(localTransforms: bent))))
        let invalid = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
            .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: rest),
                                            .init(timeSeconds: 0.5, transform: bent[0]),
                                            .init(timeSeconds: 1, transform: rest)])
        ], maximumKeyframes: 3))
        XCTAssertThrowsError(try SkinnedMeshPack.encode(binding: original.binding, clip: invalid, body: profile))
        var input = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let record = try XCTUnwrap(input["body"] as? [String: Any])
        func reject(_ candidate: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: candidate)
            XCTAssertThrowsError(try SkinnedMeshPack.decode(data))
        }
        var joints = try XCTUnwrap(input["joints"] as? [[String: Any]])
        joints[1]["rest"] = [1,0,0,0,0,0,1,1,1,1]
        var stale = input
        stale["joints"] = joints
        try reject(stale)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: SkinnedMeshPack.encode(
            binding: original.binding, clip: invalid)) as? [String: Any])
        stale = input
        stale["clip"] = raw["clip"]
        try reject(stale)
        for (key,value) in ["version": 2, "referenceID": NSNull(), "skeletonID": 78,
                            "source": "authored", "kilograms": 4, "landmarks": [], "jointLimits": NSNull(),
                            "segments": Array(repeating: 0, count: 257)] as [String: Any] {
            var bad = record
            bad[key] = value
            input["body"] = bad
            try reject(input)
        }
        input.removeValue(forKey: "body")
        try reject(input)
        input["body"] = record
        input["version"] = 1
        try reject(input)
        XCTAssertEqual(try SkinnedMeshPack.decode(bytes).body?.kilograms, 3)
    }

    func testDeterministicExportReadbackRejectsStaleClipsAndSmallerBudgets() throws {
        let raw = try pack()
        let original = try SkinnedMeshPack.decode(JSONSerialization.data(withJSONObject: raw))
        let bytes = try SkinnedMeshPack.encode(binding: original.binding, clip: original.clip)
        let restored = try SkinnedMeshPack.decode(bytes)
        XCTAssertEqual(try SkinnedMeshPack.encode(binding: restored.binding, clip: restored.clip), bytes)
        XCTAssertEqual(original.binding.mesh, restored.binding.mesh)
        XCTAssertEqual(original.binding.influences, restored.binding.influences)
        XCTAssertEqual(original.binding.skeleton.joints, restored.binding.skeleton.joints)
        XCTAssertEqual(original.clip.sample(at: 0.25)?.locals, restored.clip.sample(at: 0.25)?.locals)

        var stale = raw
        var joints = try XCTUnwrap(stale["joints"] as? [[String: Any]])
        joints[1]["id"] = 99
        stale["joints"] = joints
        let other = try SkinnedMeshPack.decode(JSONSerialization.data(withJSONObject: stale))
        XCTAssertThrowsError(try SkinnedMeshPack.encode(binding: original.binding, clip: other.clip)) {
            XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, .invalidRig)
        }
        for (size, jointCount, keyCount, tokens) in [(bytes.count - 1,2,2,500), (bytes.count,1,2,500),
                                                     (bytes.count,2,1,500), (bytes.count,2,2,10)] {
            let limits = try XCTUnwrap(SkinnedMeshPack.Limits(maximumBytes: size, maximumJoints: jointCount,
                                                             maximumKeyframes: keyCount, maximumJSONTokens: tokens))
            XCTAssertThrowsError(try SkinnedMeshPack.encode(binding: original.binding, clip: original.clip, limits: limits)) {
                XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, .tooLarge)
            }
        }
        // Texture bytes alone consume the inner binary mesh budget.
        let rgba = [UInt8](repeating: 128, count: StaticMeshPack.maximumBytes)
        let texture = try XCTUnwrap(SceneMesh.BaseColor(width: 512, height: 384, rgba: rgba))
        let mesh = try XCTUnwrap(SceneMesh(vertices: original.binding.mesh.vertices, indices: [0,1,2],
                                           linearColor: [1,1,1], baseColor: texture))
        let large = try XCTUnwrap(SkinBinding(skeleton: original.binding.skeleton, mesh: mesh,
                                              influences: original.binding.influences))
        XCTAssertThrowsError(try SkinnedMeshPack.encode(binding: large, clip: original.clip)) {
            XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, .tooLarge)
        }
        XCTAssertThrowsError(try SkinnedMeshPack.decode(Data(bytes.dropLast())))
        XCTAssertEqual(try SkinnedMeshPack.decode(bytes).binding.mesh, original.binding.mesh)
    }
}

extension SkinnedMeshPackTests {
    private func detailPack(mesh: Data) throws -> Data {
        var raw = try pack()
        let rest = [0, 0, 0, 0, 0, 0, 1, 1, 1, 1]
        var joints: [[String: Any]] = [["id": 1, "rest": rest]]
        for id in 2...52 { joints.append(["id": id, "parent": 0, "rest": rest]) }
        raw["joints"] = joints
        raw["influences"] = Array(repeating: ["joints": [51, 0, 0, 0], "weights": [1, 0, 0, 0]], count: 3)
        raw["mesh"] = mesh.base64EncodedString()
        return try JSONSerialization.data(withJSONObject: raw, options: .sortedKeys)
    }

    private func detailGeometry(version: Int = 5, edge: Double = 0.0005, height: Double = 0.0003,
                                offset: Double = 0,
                                indices: [Int] = [0, 1, 2]) throws -> Data {
        let vertices: [[Double]] = [[0,0,0,0,0,1,0,0], [edge,0,0,0,0,1,1,0], [offset,height,0,0,0,1,0,1]]
        let object: [String: Any] = [
            "version": version, "vertices": vertices, "indices": indices,
            "materials": [["id": 7, "linearColor": [1, 0, 0]]],
            "submeshes": [["indexStart": 0, "indexCount": 3, "material": 7]]
        ]
        return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }

    private func detailLimits(bytes: Int = 65536, joints: Int = 52, keys: Int = 2,
                              tokens: Int = 10000) throws -> SkinnedMeshPack.Limits {
        try XCTUnwrap(.init(maximumBytes: bytes, maximumJoints: joints, maximumKeyframes: keys,
                            maximumJSONTokens: tokens, trianglePolicy: .fineDetail))
    }

    func testFineDetailRequiresExplicitSelectionAndPreserves52JointSkin() throws {
        let limits = try detailLimits()
        for version in 5...8 {
            let geometry = try detailGeometry(version: version)
            let data = try detailPack(mesh: geometry)
            XCTAssertThrowsError(try StaticMeshPack.decode(geometry))
            XCTAssertThrowsError(try SkinnedMeshPack.decode(data, limits: .production))
            let source = try SkinnedMeshPack.decode(data, limits: limits)
            let binding = source.binding
            XCTAssertEqual(binding.skeleton.joints.count, 52)
            XCTAssertEqual(binding.influences[0].jointIndices.x, 51)
            XCTAssertEqual(binding.mesh.vertices[1].position.x, 0.0005)
            XCTAssertEqual(binding.mesh.vertices[2].position.y, 0.0003)
            XCTAssertThrowsError(try StaticMeshPack.encodeBinary(binding.mesh))
            XCTAssertThrowsError(try SkinnedMeshPack.encode(binding: binding, clip: source.clip))
            let encoded = try SkinnedMeshPack.encode(binding: binding, clip: source.clip, limits: limits)
            XCTAssertThrowsError(try SkinnedMeshPack.decode(encoded))
            let result = try SkinnedMeshPack.decode(encoded, limits: limits)
            XCTAssertEqual(result.binding.mesh, binding.mesh)
            XCTAssertEqual(result.binding.influences, binding.influences)
            XCTAssertEqual(result.binding.skeleton.joints, binding.skeleton.joints)
            XCTAssertEqual(result.clip.sample(at: 0.5)?.locals, source.clip.sample(at: 0.5)?.locals)
            XCTAssertEqual(try SkinnedMeshPack.encode(binding: result.binding, clip: result.clip, limits: limits), encoded)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            let binary = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(payload["mesh"] as? String)))
            XCTAssertEqual(binary.prefix(8), Data("AEGMSHBN".utf8))
            XCTAssertThrowsError(try StaticMeshPack.decode(binary))
            var invalid = binary
            invalid.replaceSubrange(18..<22, with: [0, 0, 192, 127]) // Float NaN in the first position.
            XCTAssertThrowsError(try SkinnedMeshPack.decode(detailPack(mesh: invalid), limits: limits))
            invalid = binary
            invalid[18 + 3 * 48] = 3
            XCTAssertThrowsError(try SkinnedMeshPack.decode(detailPack(mesh: invalid), limits: limits))
        }
    }

    func testFineDetailRejectsDegeneracyAndPreservesBudgets() throws {
        let limits = try detailLimits()
        for mesh in try [detailGeometry(height: 0, offset: 0.0002), detailGeometry(height: 1e-11),
                         detailGeometry(edge: 1e-6, height: 1e-6),
                         detailGeometry(indices: [0, 0, 2]), detailGeometry(indices: [0, 1, 3])] {
            XCTAssertThrowsError(try SkinnedMeshPack.decode(detailPack(mesh: mesh), limits: limits)) {
                XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, .invalidMesh)
            }
        }
        let data = try detailPack(mesh: detailGeometry())
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        raw["trianglePolicy"] = "fineDetail"
        XCTAssertThrowsError(try SkinnedMeshPack.decode(JSONSerialization.data(withJSONObject: raw)))
        let cases: [(SkinnedMeshPack.Limits, SkinnedMeshPack.Rejection)] = try [
            (detailLimits(bytes: data.count - 1), .tooLarge), (detailLimits(tokens: 1), .tooLarge),
            (detailLimits(joints: 51), .invalidRig), (detailLimits(keys: 1), .invalidClip)
        ]
        for (profile, expected) in cases {
            XCTAssertThrowsError(try SkinnedMeshPack.decode(data, limits: profile)) {
                XCTAssertEqual($0 as? SkinnedMeshPack.Rejection, expected)
            }
        }
        XCTAssertNoThrow(try SkinnedMeshPack.decode(data, limits: detailLimits(bytes: data.count)))
    }
}
