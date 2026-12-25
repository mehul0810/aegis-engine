import AegisAssets
import AegisCore
import CryptoKit
import Foundation
import simd

/// Sample-only pose controls. The bounded file reader belongs to AegisAssets.
struct CharacterLabAsset {
    typealias V = SIMD3<Float>
    enum Failure: Error { case invalidPack, invalidPose, invalidCapture, checkpointUnavailable }
    let name: String
    let detailed: Bool
    let height: Float
    let joints: [V]
    let rig: Skeleton
    let bindings: [(SceneRenderIdentifier, SkinBinding)]
    let motorBody: SkeletalBody?
    let motorPalm: V?
    // One locomotion loop, then the three conversation roles.
    var tissueLoops: [[SIMD2<Float>]] = []

    init(name: String, detailed: Bool, height: Float, joints: [V], rig: Skeleton,
         bindings: [(SceneRenderIdentifier, SkinBinding)]) {
        self.name = name
        self.detailed = detailed
        self.height = height
        self.joints = joints
        self.rig = rig
        self.bindings = bindings
        motorBody = try? Self.motorBody(rig: rig, joints: joints, height: height)
        motorPalm = try? Self.findMotorPalm(joints: joints, bindings: bindings)
    }

    init(pack: CharacterAssetPack) {
        self.init(name: pack.name, detailed: pack.detailed, height: pack.height, joints: pack.joints,
                  rig: pack.rig, bindings: pack.bindings)
    }
}
