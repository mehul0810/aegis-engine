import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Darwin
import Foundation

private struct SceneFile: Decodable {
    enum Asset: String, Decodable {
        case left, right
    }

    struct Resource: Decodable {
        let id: UInt16
        let asset: Asset
    }

    struct Placement: Decodable {
        let id: UInt16
        let translation: [Float]
        let uniformScale: Float
        let headingRadians: Float
    }

    let version: Int
    let eye: [Float]
    let target: [Float]
    let resources: [Resource]
    let placements: [Placement]
}

private struct Inspection: Encodable {
    let schemaVersion: Int
    let registeredMeshes: Int
    let placedMeshes: Int
    let logicalMeshBytes: Int
}

private struct SceneError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func fixture(_ name: String, extension ext: String) throws -> URL {
    guard let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures") else {
        throw SceneError("Missing bundled fixture \(name).\(ext)")
    }
    return url
}

private func vector(_ values: [Float], named name: String) throws -> SIMD3<Float> {
    guard values.count == 3, values.allSatisfy(\.isFinite) else {
        throw SceneError("\(name) must contain three finite numbers")
    }
    return SIMD3(values[0], values[1], values[2])
}

private func loadScene() throws -> (NativeStreetScene, Inspection) {
    let handle = try FileHandle(forReadingFrom: fixture("scene", extension: "json"))
    defer { try? handle.close() }
    let limit = 8 * 1024
    var data = Data()
    while data.count <= limit,
          let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
        data.append(chunk)
    }
    guard !data.isEmpty, data.count <= limit else { throw SceneError("Scene fixture must be 1 to 8192 bytes") }
    let source = try JSONDecoder().decode(SceneFile.self, from: data)
    guard source.version == 1 else { throw SceneError("Unsupported scene version \(source.version)") }
    guard (1...SceneMeshResourceTable.maximumEntries).contains(source.resources.count),
          source.placements.count <= BoxSceneSnapshot.maximumMeshPlacements else {
        throw SceneError("Scene exceeds the registered mesh or placement limit")
    }
    let entries = try source.resources.map { resource in
        let url = try fixture(resource.asset.rawValue, extension: "mesh.json")
        return SceneMeshResourceTable.Entry(handle: .init(rawValue: resource.id), mesh: try StaticMeshPack.read(from: url))
    }
    guard let table = SceneMeshResourceTable(entries) else {
        throw SceneError("Mesh IDs must be unique and the table must fit the engine upload budget")
    }
    let placements = try source.placements.map { source in
        let translation = try vector(source.translation, named: "placement.translation")
        guard let placement = BoxSceneSnapshot.MeshPlacement(translation: translation,
                                                             uniformScale: source.uniformScale,
                                                             headingRadians: source.headingRadians,
                                                             resource: .init(rawValue: source.id)) else {
            throw SceneError("Placement for mesh \(source.id) is out of range")
        }
        return placement
    }
    let eye = try vector(source.eye, named: "eye")
    let target = try vector(source.target, named: "target")
    guard let snapshot = BoxSceneSnapshot(eye: eye, target: target, boxes: [], meshPlacements: placements) else {
        throw SceneError("Invalid camera or placement list")
    }
    guard let scene = NativeStreetScene(meshTable: table, snapshot: snapshot) else {
        throw SceneError("A placement references an unregistered mesh ID")
    }
    return (scene, Inspection(schemaVersion: source.version, registeredMeshes: entries.count,
                              placedMeshes: placements.count, logicalMeshBytes: table.estimatedLogicalBytes))
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.isEmpty || args == ["--inspect"] || args == ["--window-smoke"] else {
        throw SceneError("Usage: PinnedScene [--inspect|--window-smoke]")
    }
    let (scene, inspection) = try loadScene()
    if args == ["--inspect"] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(inspection), as: UTF8.self))
    } else {
        let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                                  playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
        if args == ["--window-smoke"] {
            let count = try NativeStreetApp.probeWindow(layout: layout, title: "Pinned AEGIS Scene", explicitScene: scene)
            print("Pinned scene presented \(count) drawables.")
        } else {
            NativeStreetApp.run(layout: layout, title: "Pinned AEGIS Scene", explicitScene: scene)
        }
    }
} catch {
    FileHandle.standardError.write(Data("PinnedScene: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
