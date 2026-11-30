import AegisCore
import Darwin
import Foundation

/// Bounded self-contained authoring pack for one skinned mesh and one local transform clip.
public enum SkinnedMeshPack {
    public enum Rejection: Error, Equatable {
        case invalidFile, tooLarge, malformed, unsupportedVersion(Int), invalidMesh, invalidRig, invalidClip
    }

    public struct Limits: Sendable {
        public static let lab = Limits(maximumBytes: 2 * 1024 * 1024, maximumJoints: 256,
                                       maximumKeyframes: 4096, maximumJSONTokens: 100_000)!
        public let maximumBytes: Int
        public let maximumJoints: Int
        public let maximumKeyframes: Int
        public let maximumJSONTokens: Int

        public init?(maximumBytes: Int, maximumJoints: Int, maximumKeyframes: Int, maximumJSONTokens: Int) {
            guard maximumBytes > 0, maximumBytes < Int.max, maximumJoints > 0,
                  maximumJoints <= Int(UInt16.max) + 1,
                  maximumKeyframes > 0, maximumJSONTokens > 0 else { return nil }
            self.maximumBytes = maximumBytes
            self.maximumJoints = maximumJoints
            self.maximumKeyframes = maximumKeyframes
            self.maximumJSONTokens = maximumJSONTokens
        }
    }

    public struct Asset: Sendable {
        public let binding: SkinBinding
        public let clip: SkeletalClip
    }

    public static func bundledLab() throws -> Asset {
        guard let url = Bundle.module.url(forResource: "rig-lab-v1", withExtension: "json", subdirectory: "Scenes")
        else { throw Rejection.invalidFile }
        return try read(from: url)
    }

    /// Reads the caller-selected local regular file, without following its final symlink.
    public static func read(from url: URL, limits: Limits = .lab) throws -> Asset {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw Rejection.invalidFile }
        let descriptor = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { throw Rejection.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        else { throw Rejection.invalidFile }
        guard metadata.st_size <= limits.maximumBytes else { throw Rejection.tooLarge }
        var data = Data()
        while data.count <= limits.maximumBytes {
            let readSize = min(64 * 1024, limits.maximumBytes + 1 - data.count)
            guard let part = try handle.read(upToCount: readSize), !part.isEmpty else { break }
            data.append(part)
        }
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
        catch { throw Rejection.malformed }
        guard pack.version == 1 else { throw Rejection.unsupportedVersion(pack.version) }
        guard (1...limits.maximumJoints).contains(pack.joints.count) else { throw Rejection.invalidRig }
        guard pack.mesh.utf8.count <= ((StaticMeshPack.maximumBytes + 2) / 3) * 4,
              let meshData = Data(base64Encoded: pack.mesh), meshData.count <= StaticMeshPack.maximumBytes
        else { throw Rejection.invalidMesh }
        if !meshData.starts(with: BinaryStaticMeshPack.signature) {
            guard !meshData.contains(0) else { throw Rejection.invalidMesh }
            do { try JSONPackShape.validate(meshData, maximumTokens: limits.maximumJSONTokens) }
            catch { throw Rejection.invalidMesh }
        }
        guard let mesh = try? StaticMeshPack.decode(meshData) else { throw Rejection.invalidMesh }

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

        var remaining = limits.maximumKeyframes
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
        return Asset(binding: binding, clip: clip)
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

    private struct Pack: Decodable {
        struct Joint: Decodable {
            let id: UInt32
            let parent: Int?
            let rest: [Float]
        }

        struct Influence: Decodable {
            let joints: [UInt16]
            let weights: [Float]
        }

        struct Clip: Decodable {
            struct Track: Decodable {
                struct Key: Decodable {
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
    }
}
