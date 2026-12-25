import AegisCore
import CryptoKit
import Foundation
import simd

/// Experimental ACL2/ACL3 reader for fitted, multipart characters. File coordinates are cm to retain sub-millimetre facial
/// triangles. One common instance scale converts the deformed mesh to metres.
public struct CharacterAssetPack: Sendable {
    public typealias V = SIMD3<Float>
    public enum Failure: Error { case invalidPack }
    public static let maximumBytes = 32 << 20
    public let sha256: [UInt8]
    public let name: String
    public let detailed: Bool
    public let height: Float
    public let joints: [V]
    public let rig: Skeleton
    public let bindings: [(SceneRenderIdentifier, SkinBinding)]

    private struct Reader {
        let data: Data
        var cursor = 0

        mutating func bytes(_ count: Int) throws -> Data {
            guard count <= data.count - cursor else { throw Failure.invalidPack }
            defer { cursor += count }
            return data[cursor..<cursor + count]
        }

        mutating func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard size <= data.count - cursor else { throw Failure.invalidPack }
            defer { cursor += size }
            return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: cursor, as: T.self)) }
        }

        mutating func scalar() throws -> Float { Float(bitPattern: try read(UInt32.self)) }
        mutating func vector() throws -> V { try V(scalar(), scalar(), scalar()) }
        mutating func count() throws -> Int { Int(try read(UInt32.self)) }

        mutating func material(slot: Int, edge: Int) throws -> SceneMesh.Material {
            guard try count() == edge else { throw Failure.invalidPack }
            let tint = try vector()
            guard let factors = try SceneMesh.MetallicRoughness(metallic: 0, roughness: scalar())
            else { throw Failure.invalidPack }
            let image =
                edge == 0
                ? nil
                : try SceneMesh.BaseColor(
                    width: edge, height: edge,
                    rgba: Array(bytes(edge * edge * 4)))
            guard
                let material = SceneMesh.Material(
                    handle: .init(rawValue: UInt16(slot)), linearColor: tint,
                    baseColor: image, metallicRoughness: factors, clearcoatFactor: slot == 4 ? 0.9 : 0,
                    clearcoatRoughnessFactor: slot == 4 ? 0.17 : 0)
            else { throw Failure.invalidPack }
            return material
        }

        mutating func part(_ rig: Skeleton, _ materials: [SceneMesh.Material]) throws -> SkinBinding {
            let slot = try count()
            let vertices = try count()
            let indices = try count()
            guard materials.indices.contains(slot), (3...SceneMesh.vertexLimit).contains(vertices),
                (3...SceneMesh.indexLimit).contains(indices), indices.isMultiple(of: 3),
                vertices * 52 + indices * 2 <= data.count - cursor
            else { throw Failure.invalidPack }
            var points = [SceneMesh.Vertex]()
            var rows = [SkinBinding.Influences]()
            for _ in 0..<vertices {
                let p = try vector()
                let n = try vector()
                var ids = SIMD4<UInt16>()
                for i in 0..<4 { ids[i] = UInt16(try read(UInt8.self)) }
                let w = try SIMD4<Float>(scalar(), scalar(), scalar(), scalar())
                guard let row = SkinBinding.Influences(jointIndices: ids, weights: w),
                    simd_reduce_max(simd_abs(p)) <= 230
                else { throw Failure.invalidPack }
                rows.append(row)
                points.append(try .init(position: p, normal: n, uv: [scalar(), scalar()]))
            }
            let triangles = try (0..<indices).map { _ in try read(UInt16.self) }
            let material = materials[slot]
            guard let submesh = SceneMesh.Submesh(indexRange: 0..<indices, material: material.handle),
                let mesh = SceneMesh(
                    vertices: points, indices: triangles, materials: [material], submeshes: [submesh]),
                let binding = SkinBinding(skeleton: rig, mesh: mesh, influences: rows)
            else { throw Failure.invalidPack }
            return binding
        }
    }

    public init(url: URL) throws {
        try self.init(data: BoundedAssetFile.read(url, maximumBytes: Self.maximumBytes))
    }

    /// The embedded checksum detects corruption. Verify sha256 against the caller's
    /// trusted manifest separately before installing a replacement.
    public init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw Failure.invalidPack }
        let file = data.startIndex == 0 ? data : Data(data)
        guard file.count >= 344, file.suffix(32).elementsEqual(SHA256.hash(data: file.dropLast(32))) else {
            throw Failure.invalidPack
        }
        sha256 = Array(SHA256.hash(data: file))
        var reader = Reader(data: file.dropLast(32))
        let magic = try reader.bytes(4)
        detailed = magic.elementsEqual("ACL3".utf8)
        guard detailed || magic.elementsEqual("ACL2".utf8),
            let code = String(data: try reader.bytes(3), encoding: .ascii),
            ["M", "F"].contains(String(code.prefix(1))), let n = Int(code.suffix(2)),
            (0...10).contains(n), code.suffix(2) == String(format: "%02d", n)
        else { throw Failure.invalidPack }
        name = code
        let count = Int(try reader.read(UInt8.self))
        height = try reader.scalar()
        // ACL3 has two original close-up fits and one additional 185 cm
        // wardrobe fit. An M00 file relabelled M01 is not a supported fit.
        guard (7...24).contains(count), (145...205).contains(height),
              !detailed || n == 0 || (code == "M01" && height == 185)
        else { throw Failure.invalidPack }
        var parents: [Int?] = [nil, 0, 1, 2, 3]
        for i in [5, 15] { parents += [0, i, i + 1, 2, i + 3, i + 4, 4, 4, 4, 4] }
        parents += [4, 4]
        var rest = [V]()
        var bones = [Skeleton.Joint]()
        for (index, parent) in parents.enumerated() {
            let p = try reader.vector()
            let offset = p - (parent.map { rest[$0] } ?? .zero)
            guard p.indices.allSatisfy({ p[$0].isFinite }), simd_reduce_max(simd_abs(p)) <= 220, simd_length(offset) > 0.01,
                let transform = Skeleton.Transform(translation: offset)
            else { throw Failure.invalidPack }
            rest.append(p)
            bones.append(.init(id: UInt32(index + 1), parentIndex: parent, restLocal: transform))
        }
        joints = rest
        let id = file.suffix(32).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let skeleton = Skeleton(id: id, joints: bones, maximumJoints: 27) else { throw Failure.invalidPack }
        rig = skeleton
        let sizes = detailed ? [1024, 512, 1024, 512, 512, 1024, 512, 1024, 0] : [1024, 512, 1024, 512, 256, 512, 0]
        let materials = try sizes.enumerated().map {
            try reader.material(slot: $0.offset, edge: $0.element)
        }
        bindings = try (1...count).map {
            (
                SceneRenderIdentifier(rawValue: UInt64($0))!,
                try reader.part(skeleton, materials)
            )
        }
        guard reader.cursor == reader.data.count,
            Set(bindings.map { $0.1.mesh.materials[0].handle }).count == materials.count
        else { throw Failure.invalidPack }
    }

    /// A wardrobe change can reuse the pose locals only on identical rest chains.
    public func acceptsWardrobe(_ other: Self) -> Bool {
        name == other.name && detailed == other.detailed && height == other.height
            && rig.joints == other.rig.joints && joints == other.joints
    }
}
