import AegisCore
import CryptoKit
import Foundation

/// V1 cutout envelope. All primitives share one straight sRGB texture,
/// linear opacity factor and cutoff. Use only with a mask-aware renderer.
public struct StaticMaskPack: Sendable {
    public let mesh: SceneMesh
    public let cutoff: Double
    public let factor: Double

    private static let magic = Data("AEGISMK1".utf8)
    private static let headerBytes = 24
    public static let maximumBytes = StaticMeshBinaryPack.maximumBytes + headerBytes + SHA256.Digest.byteCount

    static func encode(_ mesh: SceneMesh, cutoff: Double, factor: Double) throws -> Data {
        guard mesh.materials.count == 1, mesh.baseColor != nil,
              mesh.normalMap == nil, mesh.metallicRoughnessMap == nil else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        var output = magic
        for value in [cutoff, factor] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { output.append(contentsOf: $0) }
        }
        output.append(try StaticMeshBinaryPack.encode(mesh))
        let digest = SHA256.hash(data: output)
        output.append(contentsOf: digest)
        return output
    }

    /// SHA-256 detects accidental corruption. It does not authenticate a publisher.
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw GLTFStaticMeshCompilerError.tooLarge }
        guard data.count > headerBytes + SHA256.Digest.byteCount, data.starts(with: magic) else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        let body = data.dropLast(SHA256.Digest.byteCount)
        guard SHA256.hash(data: body).elementsEqual(data.suffix(SHA256.Digest.byteCount)) else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        func scalar(_ offset: Int) -> Double {
            let raw = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
            return Double(bitPattern: UInt64(littleEndian: raw))
        }
        let cutoff = scalar(8), factor = scalar(16)
        _ = try StaticMaterialAlphaV1(mode: "MASK", cutoff: cutoff, factor: factor)
        let mesh = try StaticMeshBinaryPack.decode(Data(body.dropFirst(headerBytes)))
        guard mesh.materials.count == 1, mesh.baseColor != nil,
              mesh.normalMap == nil, mesh.metallicRoughnessMap == nil else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        return Self(mesh: mesh, cutoff: cutoff, factor: factor)
    }
}
