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
        guard raw.version == 1 || raw.version == 2 else { throw StaticMeshPackError.unsupportedVersion(raw.version) }
        guard raw.vertices.count <= SceneMesh.vertexLimit, raw.indices.count <= SceneMesh.indexLimit,
              raw.linearColor.count == 3
        else { throw StaticMeshPackError.invalidMesh }
        let baseColor: SceneMesh.BaseColor?
        switch (raw.version, raw.baseColor) {
        case (1, nil):
            baseColor = nil
        case (2, let packed?):
            let maximum = SceneMesh.BaseColor.maximumDimension
            guard (1...maximum).contains(packed.width), (1...maximum).contains(packed.height)
            else { throw StaticMeshPackError.invalidMesh }
            let expected = packed.width * packed.height * 4
            guard packed.srgbRGBA.utf8.count == ((expected + 2) / 3) * 4,
                  let data = Data(base64Encoded: packed.srgbRGBA), data.count == expected,
                  let image = SceneMesh.BaseColor(width: packed.width, height: packed.height, rgba: Array(data))
            else { throw StaticMeshPackError.invalidMesh }
            baseColor = image
        default:
            throw StaticMeshPackError.invalidMesh
        }
        let vertices = try raw.vertices.map { item -> SceneMesh.Vertex in
            guard item.count == (raw.version == 1 ? 6 : 8) else { throw StaticMeshPackError.invalidMesh }
            return SceneMesh.Vertex(position: [item[0], item[1], item[2]], normal: [item[3], item[4], item[5]],
                                    uv: raw.version == 1 ? .zero : [item[6], item[7]])
        }
        guard let result = SceneMesh(vertices: vertices, indices: raw.indices,
                                     linearColor: [raw.linearColor[0], raw.linearColor[1], raw.linearColor[2]],
                                     baseColor: baseColor)
        else { throw StaticMeshPackError.invalidMesh }
        return result
    }

    private struct PackedColor: Decodable {
        let width: Int
        let height: Int
        let srgbRGBA: String
    }

    private struct Pack: Decodable {
        let version: Int
        let vertices: [[Float]]
        let indices: [UInt16]
        let linearColor: [Float]
        let baseColor: PackedColor?
    }
}
