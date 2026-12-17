import AegisAssets
import AegisCore
import Darwin
import Foundation

/// The route owns its lane, destination and catalog mapping. No scene-supplied paths.
enum RouteGoal {
    enum Failure: Error {
        case invalidSceneFile, invalidDestination, invalidMarker
    }

    static func load() throws -> Float {
        guard let bundle = Bundle.module.resourceURL else { throw Failure.invalidSceneFile }
        let scene = bundle.appendingPathComponent("scene.json")
        let descriptor = open(scene.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw Failure.invalidSceneFile }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...4096).contains(info.st_size),
              let bytes = try file.read(upToCount: 4097), bytes.count == info.st_size else {
            throw Failure.invalidSceneFile
        }
        let sceneDocument = try SceneDocument.decode(bytes)
        guard sceneDocument.views.count == 1, let view = sceneDocument.views.first,
              sceneDocument.instances.count == 1, let marker = sceneDocument.instances.first,
              marker.identifier.rawValue == 3, marker.entityIdentifier.rawValue == 7,
              marker.meshIdentifier.rawValue == 9, marker.isVisible(in: view),
              let p = marker.localPosition(in: view, at: 1),
              p.x == 0, p.y == 0, p.z.rounded() == p.z, (-22 ... -9).contains(p.z) else {
            throw Failure.invalidDestination
        }
        guard let budget = SceneMeshAssetCatalogBudget(maximumUniqueMeshes: 1,
                                                       maximumAggregateSourceBytes: 4096,
                                                       maximumAggregateLogicalBytes: 4096) else {
            throw Failure.invalidMarker
        }
        _ = try SceneMeshAssetCatalog.load(for: sceneDocument, budget: budget, resolveURL: { identifier in
            identifier.rawValue == 9 ? bundle.appendingPathComponent("mesh-9.json") : nil
        })
        return p.z
    }
}
