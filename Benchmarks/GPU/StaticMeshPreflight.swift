import AegisAssets
import AegisCore
import Darwin
import Foundation

private enum MeshPreflightError: Error, CustomStringConvertible {
    case openFile, notRegular, fileSizeChanged
    case overBudget(Int)
    case rejected(StaticMeshPackError)

    var description: String {
        switch self {
        case .openFile:
            "Could not open the pack. Supply a readable local file rather than a symbolic link."
        case .notRegular: "The pack must be a regular file."
        case .fileSizeChanged:
            "The pack size changed during inspection. Run the preflight again after export finishes."
        case .overBudget(let bytes):
            "Pack exceeds the runtime limit by \(bytes) \(bytes == 1 ? "byte" : "bytes"). Re-export a smaller pack."
        case .rejected(.tooLarge): "Pack exceeds the runtime byte limit."
        case .rejected(.malformed):
            "The runtime decoder could not parse the pack JSON or its required field types."
        case .rejected(.unsupportedVersion(let version)):
            "The runtime decoder does not support pack version \(version)."
        case .rejected(.invalidMesh):
            "The runtime decoder rejected the mesh or its material data. Check the static mesh format."
        }
    }
}

/// Only the fields needed to attribute byte usage are decoded here. The
/// actual mesh and material validation always uses StaticMeshPack.
private struct PackPayloads: Decodable {
    struct Image: Decodable {
        let width: Int
        let height: Int
        let srgbRGBA: String?
        let linearRGBA: String?
    }

    struct Material: Decodable {
        let baseColor: Image?
        let metallicRoughnessMap: Image?
        let normalMap: Image?
    }

    let baseColor: Image?
    let metallicRoughnessMap: Image?
    let normalMap: Image?
    let materials: [Material]?

    func describe(fileBytes: Int) {
        var maps: [(String, Image?, String?, Int)] = [
            ("baseColor", baseColor, baseColor?.srgbRGBA, SceneMesh.BaseColor.maximumDimension),
            (
                "metallicRoughnessMap", metallicRoughnessMap, metallicRoughnessMap?.linearRGBA,
                SceneMesh.LinearTexture.maximumDimension
            ),
            (
                "normalMap", normalMap, normalMap?.linearRGBA,
                SceneMesh.LinearTexture.maximumDimension
            ),
        ]
        for (index, material) in (materials ?? []).enumerated() {
            maps.append((
                "materials[\(index)].baseColor", material.baseColor,
                material.baseColor?.srgbRGBA, SceneMesh.BaseColor.maximumDimension
            ))
            maps.append((
                "materials[\(index)].metallicRoughnessMap", material.metallicRoughnessMap,
                material.metallicRoughnessMap?.linearRGBA, SceneMesh.LinearTexture.maximumDimension
            ))
            maps.append((
                "materials[\(index)].normalMap", material.normalMap,
                material.normalMap?.linearRGBA, SceneMesh.LinearTexture.maximumDimension
            ))
        }
        var payloadBytes = 0
        for (name, image, payload, maximumDimension) in maps {
            guard let image else { continue }
            let count = payload?.utf8.count ?? 0
            payloadBytes += count
            guard (1...maximumDimension).contains(image.width),
                (1...maximumDimension).contains(image.height)
            else {
                print(
                    "  \(name): \(image.width)×\(image.height), \(count) payload bytes. Each dimension must be 1…\(maximumDimension)."
                )
                continue
            }
            let rgbaBytes = image.width * image.height * 4
            let expected = ((rgbaBytes + 2) / 3) * 4
            print(
                "  \(name): \(image.width)×\(image.height), \(rgbaBytes) RGBA8 bytes, \(count) embedded payload bytes."
            )
            if count != expected {
                print("    Expected \(expected) Base64 bytes for these dimensions.")
            }
        }
        if payloadBytes <= fileBytes {
            print(
                "Embedded map payloads: \(payloadBytes) bytes. Other file bytes (geometry, JSON, and escaping): \(fileBytes - payloadBytes)."
            )
            let excess = payloadBytes - StaticMeshPack.maximumBytes
            if excess > 0 {
                print(
                    "Map payloads alone exceed the runtime limit by \(excess) \(excess == 1 ? "byte" : "bytes"). Reduce one or more map dimensions before export."
                )
            }
        } else {
            print(
                "Map payload lengths are shown as UTF-8. A file-byte breakdown is unavailable for these strings."
            )
        }
    }
}

func runStaticMeshPreflight(path: String) throws {
    let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw MeshPreflightError.openFile }
    defer { _ = close(file) }

    var metadata = stat()
    guard fstat(file, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
        let fileBytes = Int(exactly: metadata.st_size), fileBytes >= 0
    else { throw MeshPreflightError.notRegular }

    let budget = StaticMeshPack.maximumBytes
    let inspectionLimit = budget * 2
    print("Static mesh JSON: \(fileBytes) bytes. Runtime limit: \(budget) bytes.")
    if fileBytes > inspectionLimit {
        print("Texture breakdown skipped above the \(inspectionLimit)-byte inspection limit.")
        throw MeshPreflightError.overBudget(fileBytes - budget)
    }

    // The descriptor came from open(O_NOFOLLOW) and fstat rather than a
    // second path lookup. Cap reads even if a concurrent export grows it.
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
    var data = Data()
    data.reserveCapacity(fileBytes)
    while data.count <= fileBytes {
        guard let part = try handle.read(upToCount: fileBytes + 1 - data.count),
            !part.isEmpty
        else { break }
        data.append(part)
    }
    guard data.count == fileBytes else { throw MeshPreflightError.fileSizeChanged }

    if let maps = try? JSONDecoder().decode(PackPayloads.self, from: data) {
        maps.describe(fileBytes: fileBytes)
    } else {
        print("Texture breakdown unavailable for this JSON.")
    }
    guard fileBytes <= budget else {
        print("Mesh validation requires an export within the runtime limit.")
        throw MeshPreflightError.overBudget(fileBytes - budget)
    }
    do {
        let mesh = try StaticMeshPack.decode(data)
        let triangles = mesh.indices.count / 3
        let unit = triangles == 1 ? "triangle" : "triangles"
        print(
            "Accepted by the runtime decoder: \(mesh.vertices.count) vertices, \(triangles) \(unit), \(budget - fileBytes) bytes remaining."
        )
    } catch let error as StaticMeshPackError {
        throw MeshPreflightError.rejected(error)
    }
}
