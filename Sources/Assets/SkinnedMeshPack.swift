import AegisCore
import CryptoKit
import Foundation

/// Bounded self-contained authoring pack for one skinned mesh and one local transform clip.
public enum SkinnedMeshPack {
    public enum Rejection: Error, Equatable {
        case invalidFile, tooLarge, malformed, unsupportedVersion(Int), invalidMesh, invalidRig, invalidClip
    }

    public struct Limits: Sendable {
        public static let lab = Limits(maximumBytes: 2 * 1024 * 1024, maximumJoints: 256,
                                       maximumKeyframes: 4096, maximumJSONTokens: 100_000)!
        /// Production authoring limit for hero characters and dense animation clips.
        public static let production = Limits(maximumBytes: 64 * 1024 * 1024, maximumJoints: 256,
                                              maximumKeyframes: 65_536, maximumJSONTokens: 4_000_000)!
        public let maximumBytes: Int
        public let maximumJoints: Int
        public let maximumKeyframes: Int
        public let maximumJSONTokens: Int
        /// Trusted caller selection, never controlled by a serialized pack.
        /// Fine detail is supported by multi-material JSON and the bounded
        /// binary static mesh container embedded by skinned-pack encoding.
        public let trianglePolicy: SceneMesh.TrianglePolicy

        public init?(maximumBytes: Int, maximumJoints: Int, maximumKeyframes: Int, maximumJSONTokens: Int) {
            self.init(maximumBytes: maximumBytes, maximumJoints: maximumJoints,
                      maximumKeyframes: maximumKeyframes, maximumJSONTokens: maximumJSONTokens,
                      trianglePolicy: .standard)
        }

        public init?(maximumBytes: Int, maximumJoints: Int, maximumKeyframes: Int, maximumJSONTokens: Int,
                     trianglePolicy: SceneMesh.TrianglePolicy) {
            guard maximumBytes > 0, maximumBytes < Int.max, maximumJoints > 0,
                  maximumJoints <= Int(UInt16.max) + 1,
                  maximumKeyframes > 0, maximumJSONTokens > 0 else { return nil }
            self.maximumBytes = maximumBytes
            self.maximumJoints = maximumJoints
            self.maximumKeyframes = maximumKeyframes
            self.maximumJSONTokens = maximumJSONTokens
            self.trianglePolicy = trianglePolicy
        }
    }

    public struct Asset: Sendable {
        public let binding: SkinBinding
        public let clip: SkeletalClip
        public let body: SkeletalBody?
    }

    public static func bundledLab() throws -> Asset {
        guard let url = try assetResources.require().url(forResource: "rig-lab-v1", withExtension: "json", subdirectory: "Scenes")
        else { throw Rejection.invalidFile }
        return try read(from: url)
    }

    /// Reads the caller-selected local regular file, without following its final symlink.
    public static func read(from url: URL, limits: Limits = .lab) throws -> Asset {
        let data: Data
        do { data = try BoundedAssetFile.read(url, maximumBytes: limits.maximumBytes) }
        catch BoundedAssetFile.Rejection.tooLarge { throw Rejection.tooLarge }
        catch BoundedAssetFile.Rejection.invalidFile { throw Rejection.invalidFile }
        return try decode(data, limits: limits)
    }

    public static func decode(_ data: Data, limits: Limits = .lab) throws -> Asset {
        guard data.count <= limits.maximumBytes else { throw Rejection.tooLarge }
        guard !data.isEmpty, !data.contains(0) else { throw Rejection.malformed }
        do { try JSONPackShape.validate(data, maximumTokens: limits.maximumJSONTokens) }
        catch JSONPackShape.Rejection.tooLarge { throw Rejection.tooLarge }
        catch { throw Rejection.malformed }
        let pack: Pack
        do { pack = try JSONDecoder().decode(Pack.self, from: data) }
        catch Rejection.tooLarge { throw Rejection.tooLarge }
        catch { throw Rejection.malformed }
        switch (pack.version, pack.body) {
        case (1,nil): break
        case (1,_): throw Rejection.invalidRig
        case (2,.some):
            guard pack.joints.count <= Limits.lab.maximumJoints else { throw Rejection.tooLarge }
        default: throw Rejection.unsupportedVersion(pack.version)
        }
        guard (1...limits.maximumJoints).contains(pack.joints.count) else { throw Rejection.invalidRig }
        guard pack.mesh.utf8.count <= ((StaticMeshPack.maximumBytes + 2) / 3) * 4,
              let meshData = Data(base64Encoded: pack.mesh), meshData.count <= StaticMeshPack.maximumBytes
        else { throw Rejection.invalidMesh }
        if !meshData.starts(with: BinaryStaticMeshPack.signature) {
            guard !meshData.contains(0) else { throw Rejection.invalidMesh }
            do { try JSONPackShape.validate(meshData, maximumTokens: limits.maximumJSONTokens) }
            catch { throw Rejection.invalidMesh }
        }
        guard let mesh = try? StaticMeshPack.decode(meshData, trianglePolicy: limits.trianglePolicy) else {
            throw Rejection.invalidMesh
        }

        let joints = try pack.joints.map {
            Skeleton.Joint(id: $0.id, parentIndex: $0.parent, restLocal: try transform($0.rest, error: .invalidRig))
        }
        guard let skeleton = Skeleton(id: pack.skeletonID, joints: joints, maximumJoints: limits.maximumJoints),
              pack.influences.count == mesh.vertices.count else { throw Rejection.invalidRig }
        let influences = try pack.influences.map { row -> SkinBinding.Influences in
            guard row.joints.count == 4, row.weights.count == 4 else { throw Rejection.invalidRig }
            let indices = SIMD4(row.joints[0], row.joints[1], row.joints[2], row.joints[3])
            let weights = SIMD4(row.weights[0], row.weights[1], row.weights[2], row.weights[3])
            guard let influence = SkinBinding.Influences(jointIndices: indices, weights: weights) else {
                throw Rejection.invalidRig
            }
            return influence
        }
        guard let binding = SkinBinding(skeleton: skeleton, mesh: mesh, influences: influences)
        else { throw Rejection.invalidRig }
        guard (1...joints.count).contains(pack.clip.tracks.count) else { throw Rejection.invalidClip }

        var remaining = pack.body == nil ? limits.maximumKeyframes : min(limits.maximumKeyframes, Limits.lab.maximumKeyframes)
        let tracks = try pack.clip.tracks.map { track -> SkeletalClip.Track in
            guard !track.keys.isEmpty, track.keys.count <= remaining else { throw Rejection.invalidClip }
            remaining -= track.keys.count
            let keys = try track.keys.map {
                SkeletalClip.Keyframe(timeSeconds: $0.time, transform: try transform($0.local, error: .invalidClip))
            }
            return SkeletalClip.Track(jointIndex: track.joint, keyframes: keys)
        }
        guard let clip = SkeletalClip(skeleton: skeleton, durationSeconds: pack.clip.duration, tracks: tracks,
                                      maximumKeyframes: limits.maximumKeyframes) else { throw Rejection.invalidClip }
        let body = try pack.body.map { record in
            guard record.layoutSHA256 == (try layoutDigest(pack.joints)) else { throw Rejection.invalidRig }
            let value = try record.bind(to: skeleton)
            try validate(value, clip: clip)
            return value
        }
        return Asset(binding: binding, clip: clip, body: body)
    }

    /// Deterministic V1 authoring output for a trusted in-memory binding and
    /// one clip. Keep both the original file limits and any smaller caller limits.
    public static func encode(binding: SkinBinding, clip: SkeletalClip, limits: Limits = .lab) throws -> Data {
        try write(binding: binding, clip: clip, body: nil, limits: limits)
    }

    /// V2 requires a matching rigid body and checks every distinct authored key time.
    public static func encode(binding: SkinBinding, clip: SkeletalClip, body: SkeletalBody,
                              limits: Limits = .lab) throws -> Data {
        try write(binding: binding, clip: clip, body: body, limits: limits)
    }

    private static func validate(_ body: SkeletalBody, clip: SkeletalClip) throws {
        var visited = Set<Double>()
        for track in clip.tracks {
            for key in track.keyframes where visited.insert(key.timeSeconds).inserted {
                guard let pose = clip.sample(at: key.timeSeconds), body.sample(pose) != nil else {
                    throw Rejection.invalidClip
                }
            }
        }
    }

    private static func layoutDigest(_ joints: [Pack.Joint]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(joints)).map { String(format: "%02x", $0) }.joined()
    }

    private static func write(binding: SkinBinding, clip: SkeletalClip, body: SkeletalBody?, limits: Limits) throws -> Data {
        let rig = binding.skeleton
        guard rig.joints.count <= min(limits.maximumJoints, Limits.lab.maximumJoints),
              clip.keyframeCount <= min(limits.maximumKeyframes, Limits.lab.maximumKeyframes)
        else { throw Rejection.tooLarge }
        guard clip.matches(rig) else { throw Rejection.invalidRig }
        if let body {
            guard clip.matches(body.skeleton) else { throw Rejection.invalidRig }
            try validate(body, clip: clip)
        }
        let mesh: Data
        do { mesh = try BinaryStaticMeshPack.encode(binding.mesh, trianglePolicy: limits.trianglePolicy) }
        catch StaticMeshPackError.tooLarge { throw Rejection.tooLarge }
        catch { throw Rejection.invalidMesh }
        let bytes = min(limits.maximumBytes, Limits.lab.maximumBytes)
        guard (mesh.count + 2) / 3 * 4 <= bytes else { throw Rejection.tooLarge }
        func row(_ t: Skeleton.Transform) -> [Float] {
            let p = t.translation, r = t.rotationXYZW, s = t.scale
            return [p.x, p.y, p.z, r.x, r.y, r.z, r.w, s.x, s.y, s.z]
        }
        let joints = rig.joints.map { Pack.Joint(id: $0.id, parent: $0.parentIndex, rest: row($0.restLocal)) }
        let influences = binding.influences.map { value -> Pack.Influence in
            let j = value.jointIndices, w = value.weights
            return .init(joints: [j.x,j.y,j.z,j.w], weights: [w.x,w.y,w.z,w.w])
        }
        let tracks = clip.tracks.map { track in
            Pack.Clip.Track(joint: track.jointIndex, keys: track.keyframes.map {
                .init(time: $0.timeSeconds, local: row($0.transform))
            })
        }
        let record = try body.map { BodyRecord($0, layoutSHA256: try layoutDigest(joints)) }
        let pack = Pack(version: body == nil ? 1 : 2, skeletonID: rig.id, mesh: mesh.base64EncodedString(), joints: joints,
                        influences: influences, clip: .init(duration: clip.durationSeconds, tracks: tracks), body: record)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let result = try encoder.encode(pack)
        guard result.count <= bytes else { throw Rejection.tooLarge }
        do { try JSONPackShape.validate(result, maximumTokens: min(limits.maximumJSONTokens, Limits.lab.maximumJSONTokens)) }
        catch JSONPackShape.Rejection.tooLarge { throw Rejection.tooLarge }
        catch { throw Rejection.malformed }
        // Reload the actual representation before publishing. Quaternion
        // normalization on read can move a sample across a tight joint limit.
        if body != nil { _ = try decode(result, limits: limits) }
        return result
    }

    private static func transform(_ row: [Float], error: Rejection) throws -> Skeleton.Transform {
        guard row.count == 10 else { throw error }
        let translation = SIMD3(row[0], row[1], row[2])
        let rotation = SIMD4(row[3], row[4], row[5], row[6])
        let scale = SIMD3(row[7], row[8], row[9])
        guard let transform = Skeleton.Transform(translation: translation, rotationXYZW: rotation, scale: scale)
        else { throw error }
        return transform
    }

    private struct Pack: Codable {
        struct Joint: Codable {
            let id: UInt32
            let parent: Int?
            let rest: [Float]
        }

        struct Influence: Codable {
            let joints: [UInt16]
            let weights: [Float]
        }

        struct Clip: Codable {
            struct Track: Codable {
                struct Key: Codable {
                    let time: Double
                    let local: [Float]
                }

                let joint: Int
                let keys: [Key]
            }

            let duration: Double
            let tracks: [Track]
        }

        let version: Int
        let skeletonID: UInt64
        let mesh: String
        let joints: [Joint]
        let influences: [Influence]
        let clip: Clip
        let body: BodyRecord?
    }
}
