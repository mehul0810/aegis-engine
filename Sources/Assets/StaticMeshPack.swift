import AegisCore
import Foundation

public enum StaticMeshPackError: Error, Equatable {
    case tooLarge, malformed, unsupportedVersion(Int), invalidMesh
}

/// Data-only bootstrap mesh format: no external filenames, imports, or executable material code.
public enum StaticMeshPack {
    public static let maximumBytes = 768 * 1024

    /// The caller supplies a trusted local file location, normally a bundle resource.
    public static func read(from url: URL) throws -> SceneMesh {
        guard url.isFileURL else { throw StaticMeshPackError.malformed }
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { throw StaticMeshPackError.malformed }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maximumBytes {
            guard let part = try handle.read(upToCount: maximumBytes + 1 - data.count), !part.isEmpty else { break }
            data.append(part)
        }
        return try decode(data)
    }

    public static func decode(_ data: Data) throws -> SceneMesh {
        guard data.count <= maximumBytes else { throw StaticMeshPackError.tooLarge }
        let raw: Pack
        do { raw = try JSONDecoder().decode(Pack.self, from: data) }
        catch { throw StaticMeshPackError.malformed }
        guard (1...5).contains(raw.version) else { throw StaticMeshPackError.unsupportedVersion(raw.version) }
        if raw.version == 5 { return try decodeMultiMaterial(raw) }
        guard let linearColor = raw.linearColor, raw.materials == nil, raw.submeshes == nil else {
            throw StaticMeshPackError.invalidMesh
        }
        guard raw.vertices.count <= SceneMesh.vertexLimit, raw.indices.count <= SceneMesh.indexLimit,
              linearColor.count == 3
        else { throw StaticMeshPackError.invalidMesh }
        // Versions 1 and 2 keep their legacy shading; newer versions require factors.
        let metallicRoughness: SceneMesh.MetallicRoughness?
        if raw.version >= 3 {
            guard let packed = raw.metallicRoughness,
                  let material = SceneMesh.MetallicRoughness(metallic: packed.metallic, roughness: packed.roughness)
            else { throw StaticMeshPackError.invalidMesh }
            metallicRoughness = material
        } else {
            guard raw.metallicRoughness == nil else { throw StaticMeshPackError.invalidMesh }
            metallicRoughness = nil
        }
        guard !(raw.version == 1 && raw.baseColor != nil), !(raw.version == 2 && raw.baseColor == nil)
        else { throw StaticMeshPackError.invalidMesh }
        let baseColor: SceneMesh.BaseColor?
        if let packed = raw.baseColor {
            let maximum = SceneMesh.BaseColor.maximumDimension
            guard (1...maximum).contains(packed.width), (1...maximum).contains(packed.height)
            else { throw StaticMeshPackError.invalidMesh }
            let expected = packed.width * packed.height * 4
            guard packed.srgbRGBA.utf8.count == ((expected + 2) / 3) * 4,
                  let data = Data(base64Encoded: packed.srgbRGBA), data.count == expected,
                  let image = SceneMesh.BaseColor(width: packed.width, height: packed.height, rgba: Array(data))
            else { throw StaticMeshPackError.invalidMesh }
            baseColor = image
        } else {
            baseColor = nil
        }
        if raw.version < 4 && (raw.metallicRoughnessMap != nil || raw.normalMap != nil) {
            throw StaticMeshPackError.invalidMesh
        }
        func linearTexture(_ packed: PackedLinearTexture?) throws -> SceneMesh.LinearTexture? {
            guard let packed else { return nil }
            let maximum = SceneMesh.LinearTexture.maximumDimension
            guard (1...maximum).contains(packed.width), (1...maximum).contains(packed.height)
            else { throw StaticMeshPackError.invalidMesh }
            let expected = packed.width * packed.height * 4
          