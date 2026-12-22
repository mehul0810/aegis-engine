import AegisCore
import Foundation

private enum SceneCheckError: Error { case mismatch }

func checkScenes() throws {
    let source = """
    {"schemaVersion":1,"views":[{"identifier":1,"camera":{"positionMeters":[0,0,0],"orientationXYZW":[0,0,0,1]},
    "projection":{"verticalFieldOfViewRadians":1,"aspectRatio":1,"nearPlaneMeters":0.1,"farPlaneMeters":1000},
    "worldOriginMeters":[0,0,0],"maximumAxisOffsetMeters":100,"visibilityMask":1}],
    "instances":[{"identifier":2,"entityIdentifier":22,"meshIdentifier":8,"positionMeters":[1,0,0],
    "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1},
    {"identifier":1,"entityIdentifier":11,"meshIdentifier":7,"positionMeters":[0,0,-4],
    "orientationXYZW":[0,0,0,1],"scale":[2,2,2],"visibilityMask":1}]}
    """
    let doc = try SceneDocument.decode(Data(source.utf8))
    let prefab = try ScenePrefabV1(document: doc, parents: [2:1], meshes: [7,8,9])
    guard let origin = WorldPosition(meters: .zero),
          let root = SceneRenderPose(position: origin, orientation: .identity),
          let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 128, maximumLogicalBytes: 131072)
    else { throw SceneCheckError.mismatch }
    let copies = (1...64).map { SeededSceneV1.Placement(copy: UInt32($0), root: root, jitterCentimeters: 100) }
    let result = try SeededSceneV1(prefab: prefab, sourceRevision: 1, seed: 42, placements: copies, maximumInstances: 128)
    let replay = try SeededSceneV1(prefab: prefab, sourceRevision: 1, seed: 42, placements: copies.reversed(), maximumInstances: 128)
    let updated = try prefab.instantiate(copy: 1, root: root, meshOverrides: [2:9])
    let digest = result.sha256.map { String(format: "%02x", $0) }.joined()
    guard digest == "ce00c5f52b1a3c992dff483d830cb46671aed8bede03f8b8299055053a5de040",
          result.sha256 == replay.sha256, result.instances == replay.instances,
          updated.last?.meshIdentifier.rawValue == 9,
          let snapshot = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0, views: doc.views,
                                              instances: result.instances, budget: budget),
          snapshot.instances.count == 128 else { throw SceneCheckError.mismatch }
    print("Scene instances=\(snapshot.instances.count) logicalBytes=\(result.logicalInstanceBytes) sha256=\(digest)")

    // Update one copy through the public recipe and submit the resulting instances.
    guard let local = WorldPosition(meters: [0,1,-4]),
          let parent = SceneRenderPose(position: local, orientation: .identity) else { throw SceneCheckError.mismatch }
    var edited = copies
    edited[0] = try .init(copy: 1, root: root, jitterCentimeters: 100,
                          meshOverrides: [2:9], poseOverrides: [1:parent])
    let change = try SeededSceneV1(prefab: prefab, sourceRevision: 1, seed: 42, placements: edited,
                                   maximumInstances: 128, previous: result)
    let restored = try SeededSceneV1(prefab: prefab, sourceRevision: 1, seed: 42, placements: copies,
                                     maximumInstances: 128, previous: change)
    guard change.rebuiltCopies == 1, change.sha256 != result.sha256,
          change.instances.dropFirst(2) == result.instances.dropFirst(2),
          let next = RenderSceneSnapshot(frameIdentifier: 2, interpolationAlpha: 0, views: doc.views,
                                          instances: change.instances, budget: budget),
          next.instances[1].meshIdentifier.rawValue == 9,
          next.instances[1].currentPose.position.meters.y == 1,
          next.instances[1].entityIdentifier == snapshot.instances[1].entityIdentifier,
          restored.rebuiltCopies == 1, restored.sha256 == result.sha256, restored.instances == result.instances
    else { throw SceneCheckError.mismatch }
    print("Scene override rebuilt=\(change.rebuiltCopies) restored=\(restored.rebuiltCopies) baseline recovered")
}
