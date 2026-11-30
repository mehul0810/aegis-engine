import AegisAssets
import AegisMetal
import AegisPlatform
import Foundation

/// Local, caller-selected mesh packs. The demo arranges them in front of a fixed camera.
func makeMeshGallery(left: String, right: String, controls: Bool) throws -> NativeStreetScene {
    let leftHandle = SceneMeshResourceTable.Handle(rawValue: 1)
    let rightHandle = SceneMeshResourceTable.Handle(rawValue: 2)
    let leftMesh = try StaticMeshPack.read(from: URL(fileURLWithPath: left))
    let rightMesh = try StaticMeshPack.read(from: URL(fileURLWithPath: right))
    guard let table = SceneMeshResourceTable([.init(handle: leftHandle, mesh: leftMesh),
                                            .init(handle: rightHandle, mesh: rightMesh)]),
          let leftPlacement = BoxSceneSnapshot.MeshPlacement(translation: [-2, 0, 0], resource: leftHandle),
          let rightPlacement = BoxSceneSnapshot.MeshPlacement(translation: [2, 0, 0], resource: rightHandle),
          let snapshot = BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [],
                                          meshPlacements: [leftPlacement, rightPlacement]) else {
        throw RenderError.badCommand("Could not bind both gallery meshes within the native scene budget")
    }
    let update: NativeStreetScene.Update?
    if controls {
        update = { current, input in
            if input.reset { return snapshot }
            let distance = Float(input.elapsedSeconds) * 3
            var eye = current.eye
            eye.x = min(5, max(-5, eye.x + input.horizontal * distance))
            eye.z = min(11, max(4, eye.z - input.vertical * distance))
            if input.action { eye.x = eye.x > 0 ? -3 : 3 }
            guard eye != current.eye else { return nil }
            return BoxSceneSnapshot(eye: eye, target: current.target, boxes: current.boxes,
                                    meshPlacements: current.meshPlacements)
        }
    } else {
        update = nil
    }
    guard let scene = NativeStreetScene(meshTable: table, snapshot: snapshot, update: update) else {
        throw RenderError.badCommand("The gallery scene references an unavailable mesh")
    }
    return scene
}
