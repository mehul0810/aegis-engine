import AegisCore
import Foundation

public enum StaticMeshPackError: Error, Equatable {
    case tooLarge, malformed, unsupportedVersion(Int), invalidMesh
}

/// Data-only bootstrap mesh format: no external filenames, imports, or executable material code.
public enum StaticMeshPack {
    public static let maximumBytes = 384 * 1024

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
        guard raw.version == 1 else { throw StaticMeshPackError.unsupportedVersion(raw.version) }
        guard raw.vertices.count <= SceneMesh.vertexLimit, raw.indices.count <= SceneMesh.indexLimit,
              raw.linearColor.count == 3
        else { throw StaticMeshPackError.invalidMesh }
        let vertices = try raw.vertices.map { item -> SceneMesh.Vertex in
            guard item.count == 6 else { throw StaticMeshPackError.invalidMesh }
            return SceneMesh.Vertex(position: [item[0], item[1], item[2]], normal: [item[3], item[4], item[5]])
        }
        guard let result = SceneMesh(vertices: vertices, indices: raw.indices,
                                     linearColor: [raw.linearColor[0], raw.linearColor[1], raw.linearColor[2]])
        else { throw StaticMeshPackError.invalidMesh }
        return result
    }

    private struct Pack: Decodable {
        let version: Int
        let vertices: [[Float]]
        let indices: [UInt16]
        let linearColor: [Float]
    }
}
