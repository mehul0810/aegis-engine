import AegisAssets
import AegisMetal
import AegisPlatform
import Foundation

/// Local, caller-selected mesh packs. The demo arranges them in front of a fixed camera.
func makeMeshGallery(left: String, right: String) throws -> NativeStreetScene {
    let leftHandle = SceneMeshResourceTable.Handle(rawValue: 1)
    let rightHandle = SceneMeshResourceTable.Handle(rawValue: 2)
    let leftMesh = try StaticMeshPack.read(from: URL(fileURLWithPath: left))
    let rightMesh = try StaticMeshPack.read(from: URL(fileURLWithPath: right))
    guard let table = SceneMeshResourceTable([.init(handle: leftHandle, mesh: leftMesh),
                                            .init(handle: rightHandle, mesh: rightMesh)]),
          let leftPlacement = BoxSceneSnapshot.MeshPlacement(translation: [-2, 0, 0], resource: leftHandle),
          let rightPlacement = BoxSceneSnapshot.MeshPlacement(translation: [2, 0, 0], resource: rightHandle),
          let snapshot = BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [],
                                          meshPlacements: [leftPlacement, rightPlacement]),
          let scene = NativeStreetScene(meshTable: table, snapshot: snapshot) else {
        throw RenderError.badCommand("Could not bind both gallery meshes within the native scene budget")
    }
    return scene
}
