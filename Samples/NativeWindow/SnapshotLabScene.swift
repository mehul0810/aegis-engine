import AegisCore
import AegisMetal
import AegisPlatform
import simd

enum SnapshotLabSceneError: Error {
    case invalidFixture
}

@MainActor
enum SnapshotLabScene {
    private static let viewID = SceneRenderIdentifier(rawValue: 1)!
    private static let floorMeshID = SceneRenderIdentifier(rawValue: 2)!
    private static let sphereMeshID = SceneRenderIdentifier(rawValue: 3)!
    private static let boxMeshID = SceneRenderIdentifier(rawValue: 4)!
    private static let keyLight = SceneRenderDirectionalLight(
        directionTowardLight: [-0.45, 0.8, 0.4], linearColor: [1, 0.88, 0.72], intensity: 3
    )!

    static func run() throws {
        let meshes = try makeMeshes()
        if let failure = NativeSceneSnapshotApp.runReportingStartupFailure(
            meshes: meshes, viewIdentifier: viewID,
            title: "AEGIS Generic Scene Lab · Synthetic Content",
            cadence: .adaptive(maximum: .oneTwenty), snapshotProvider: makeSnapshot
        ) {
            presentNativeHostStartupFailure(failure)
            throw failure
        }
    }

    private static func makeSnapshot(aspectRatio: Float, frameIdentifier: UInt64,
                                     elapsedSeconds: Double) -> RenderSceneSnapshot? {
        let origin = WorldPosition(meters: .zero)!
        let halfPitch = -0.065
        let cameraOrientation = SceneRenderOrientation(
            xyzw: [Float(sin(halfPitch)), 0, 0, Float(cos(halfPitch))]
        )!
        let camera = SceneCameraPose(position: WorldPosition(meters: [0, 1.45, 7.4])!,
                                     orientation: cameraOrientation)
        guard let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1.0472,
                                                          aspectRatio: aspectRatio,
                                                          nearPlaneMeters: 0.1,
                                                          farPlaneMeters: 100),
              let view = SceneRenderView(identifier: viewID,
                                         previousCameraPose: camera, currentCameraPose: camera,
                                         projection: projection, worldOrigin: origin,
                                         maximumAxisOffsetMeters: 128,
                                         directionalLight: keyLight) else { return nil }

        let spin = elapsedSeconds * 0.45
        let spherePose = SceneRenderPose(
            position: WorldPosition(meters: [-1.25, 0.05, -5.5])!,
            orientation: orientationY(spin), scale: SIMD3(repeating: 1.25)
        )!
        let boxPose = SceneRenderPose(
            position: WorldPosition(meters: [1.35, -0.35, -5.7])!,
            orientation: orientationY(-spin * 0.55), scale: SIMD3(repeating: 0.86)
        )!
        let floorPose = SceneRenderPose(position: origin, orientation: .identity)!
        let instances = [
            SceneRenderInstance(identifier: identifier(11), entityIdentifier: identifier(101),
                                meshIdentifier: floorMeshID,
                                previousPose: floorPose, currentPose: floorPose),
            SceneRenderInstance(identifier: identifier(12), entityIdentifier: identifier(102),
                                meshIdentifier: sphereMeshID,
                                previousPose: spherePose, currentPose: spherePose),
            SceneRenderInstance(identifier: identifier(13), entityIdentifier: identifier(103),
                                meshIdentifier: boxMeshID,
                                previousPose: boxPose, currentPose: boxPose)
        ]
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 3,
                                               maximumLogicalBytes: 64 * 1_024)!
        return RenderSceneSnapshot(frameIdentifier: frameIdentifier, interpolationAlpha: 1,
                                   views: [view], instances: instances, budget: budget)
    }

    private static func makeMeshes() throws -> [SceneRenderMesh] {
        let floorMaterial = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.92)!
        guard let floor = SceneMesh(
            vertices: [
                .init(position: [-8, -1.25, -10], normal: [0, 1, 0], uv: [0, 0]),
                .init(position: [-8, -1.25, 4], normal: [0, 1, 0], uv: [0, 1]),
                .init(position: [8, -1.25, 4], normal: [0, 1, 0], uv: [1, 1]),
                .init(position: [8, -1.25, -10], normal: [0, 1, 0], uv: [1, 0])
            ],
            indices: [0, 1, 2, 0, 2, 3], linearColor: [0.24, 0.27, 0.29],
            metallicRoughness: floorMaterial
        ), let sphere = makeSphere(), let box = makeBox() else {
            throw SnapshotLabSceneError.invalidFixture
        }
        return [SceneRenderMesh(identifier: floorMeshID, mesh: floor),
                SceneRenderMesh(identifier: sphereMeshID, mesh: sphere),
                SceneRenderMesh(identifier: boxMeshID, mesh: box)]
    }

    private static func makeSphere() -> SceneMesh? {
        let stacks = 18
        let slices = 32
        var vertices: [SceneMesh.Vertex] = [
            .init(position: [0, 1, 0], normal: [0, 1, 0], uv: [0.5, 0])
        ]
        for stack in 1..<stacks {
            let v = Float(stack) / Float(stacks)
            let theta = Float.pi * v
            for slice in 0...slices {
                let u = Float(slice) / Float(slices)
                let phi = 2 * Float.pi * u
                let normal = SIMD3<Float>(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
                vertices.append(.init(position: normal, normal: normal, uv: [u, v]))
            }
        }
        let bottomIndex = UInt16(vertices.count)
        vertices.append(.init(position: [0, -1, 0], normal: [0, -1, 0], uv: [0.5, 1]))

        var indices: [UInt16] = []
        indices.reserveCapacity((stacks - 2) * slices * 6 + slices * 6)
        let firstRing = 1
        for slice in 0..<slices {
            let current = UInt16(firstRing + slice)
            let next = current + 1
            indices.append(contentsOf: [0, next, current])
        }
        let ringCount = stacks - 1
        for ring in 0..<(ringCount - 1) {
            let upper = firstRing + ring * (slices + 1)
            let lower = upper + slices + 1
            for slice in 0..<slices {
                let a = UInt16(upper + slice)
                let d = a + 1
                let b = UInt16(lower + slice)
                let c = b + 1
                indices.append(contentsOf: [a, c, b, a, d, c])
            }
        }
        let lastRing = firstRing + (ringCount - 1) * (slices + 1)
        for slice in 0..<slices {
            let current = UInt16(lastRing + slice)
            indices.append(contentsOf: [current, current + 1, bottomIndex])
        }

        guard let color = SceneMesh.BaseColor(width: 32, height: 16, rgba: copperPattern()),
              let factors = SceneMesh.MetallicRoughness(metallic: 0.28, roughness: 0.32) else { return nil }
        return SceneMesh(vertices: vertices, indices: indices, linearColor: [1, 1, 1],
                         baseColor: color, metallicRoughness: factors)
    }

    private static func makeBox() -> SceneMesh? {
        let faces: [(SIMD3<Float>, [SIMD3<Float>])] = [
            ([0, 0, 1], [[-1, -1, 1], [1, -1, 1], [1, 1, 1], [-1, 1, 1]]),
            ([0, 0, -1], [[1, -1, -1], [-1, -1, -1], [-1, 1, -1], [1, 1, -1]]),
            ([1, 0, 0], [[1, -1, 1], [1, -1, -1], [1, 1, -1], [1, 1, 1]]),
            ([-1, 0, 0], [[-1, -1, -1], [-1, -1, 1], [-1, 1, 1], [-1, 1, -1]]),
            ([0, 1, 0], [[-1, 1, 1], [1, 1, 1], [1, 1, -1], [-1, 1, -1]]),
            ([0, -1, 0], [[-1, -1, -1], [1, -1, -1], [1, -1, 1], [-1, -1, 1]])
        ]
        var vertices: [SceneMesh.Vertex] = []
        var indices: [UInt16] = []
        for (normal, corners) in faces {
            let start = UInt16(vertices.count)
            vertices.append(.init(position: corners[0], normal: normal, uv: [0, 0]))
            vertices.append(.init(position: corners[1], normal: normal, uv: [1, 0]))
            vertices.append(.init(position: corners[2], normal: normal, uv: [1, 1]))
            vertices.append(.init(position: corners[3], normal: normal, uv: [0, 1]))
            indices.append(contentsOf: [start, start + 1, start + 2,
                                        start, start + 2, start + 3])
        }
        guard let factors = SceneMesh.MetallicRoughness(metallic: 0.06, roughness: 0.68) else { return nil }
        return SceneMesh(vertices: vertices, indices: indices, linearColor: [0.62, 0.31, 0.12],
                         metallicRoughness: factors)
    }

    private static func copperPattern() -> [UInt8] {
        var pixels: [UInt8] = []
        pixels.reserveCapacity(32 * 16 * 4)
        for y in 0..<16 {
            for x in 0..<32 {
                let stripe: Float = x % 8 < 6 ? 1 : 0.72
                let grain = Float((x * 17 + y * 29 + (x * y) % 13) % 17) / 16
                let red = 150 * stripe + 18 * grain
                let green = 66 * stripe + 16 * grain
                let blue = 27 * stripe + 10 * grain
                pixels.append(UInt8(red))
                pixels.append(UInt8(green))
                pixels.append(UInt8(blue))
                pixels.append(255)
            }
        }
        return pixels
    }

    private static func orientationY(_ radians: Double) -> SceneRenderOrientation {
        SceneRenderOrientation(xyzw: [0, Float(sin(radians * 0.5)), 0,
                                      Float(cos(radians * 0.5))])!
    }

    private static func identifier(_ rawValue: UInt64) -> SceneRenderIdentifier {
        SceneRenderIdentifier(rawValue: rawValue)!
    }
}
