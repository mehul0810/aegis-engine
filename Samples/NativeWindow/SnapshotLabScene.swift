import AegisCore
import AegisMetal
import AegisPlatform
import simd

enum SnapshotLabSceneError: Error {
    case invalidFixture
}

@MainActor
enum SnapshotLabScene {
    static let viewID = SceneRenderIdentifier(rawValue: 1)!
    private static let floorMeshID = SceneRenderIdentifier(rawValue: 2)!
    private static let sphereMeshID = SceneRenderIdentifier(rawValue: 3)!
    private static let boxMeshID = SceneRenderIdentifier(rawValue: 4)!
    private static let keyLight = SceneRenderDirectionalLight(
        directionTowardLight: [-0.45, 0.8, 0.4], linearColor: [1, 0.88, 0.72], intensity: 3
    )!

    private static let weatherOrigin = WorldPosition(meters: [-8, -1.25, -10])!

    static func run(weather: Bool = false) throws {
        let meshes = try makeMeshes(weather: weather)
        let workingSet: NativeSceneSnapshotWorkingSet?
        if weather { workingSet = try makeWeatherWorkingSet() } else { workingSet = nil }
        if let failure = NativeSceneSnapshotApp.runReportingStartupFailure(
            meshes: meshes, viewIdentifier: viewID,
            title: weather ? "AEGIS Weather Lab · Synthetic Content" : "AEGIS Generic Scene Lab · Synthetic Content",
            cadence: .adaptive(maximum: .oneTwenty), workingSet: workingSet,
            snapshotProvider: { aspect, frame, elapsed in
                makeSnapshot(aspectRatio: aspect, frameIdentifier: frame, elapsedSeconds: elapsed, weather: weather)
            }
        ) {
            presentNativeHostStartupFailure(failure)
            throw failure
        }
    }

    static func makeSnapshot(aspectRatio: Float, frameIdentifier: UInt64,
                             elapsedSeconds: Double, weather: Bool = false,
                             interactivePose: SceneRenderPose? = nil) -> RenderSceneSnapshot? {
        guard !weather || (elapsedSeconds.isFinite && elapsedSeconds >= 0) else { return nil }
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

        let spin = weather ? 0 : elapsedSeconds * 0.45
        let spherePose = SceneRenderPose(
            position: WorldPosition(meters: [-1.25, 0.05, -5.5])!,
            orientation: orientationY(spin), scale: SIMD3(repeating: 1.25)
        )!
        let boxPose = interactivePose ?? SceneRenderPose(
            position: WorldPosition(meters: [1.35, -0.35, -5.7])!,
            orientation: orientationY(-spin * 0.55), scale: SIMD3(repeating: 0.86)
        )!
        let floorPosition = weather ? weatherOrigin : origin
        let floorPose = SceneRenderPose(position: floorPosition, orientation: .identity)!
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
        if !weather {
            return RenderSceneSnapshot(frameIdentifier: frameIdentifier, interpolationAlpha: 1,
                                       views: [view], instances: instances, budget: budget)
        }
        guard let atmosphere = weatherAtmosphere(elapsedSeconds), let lights = weatherLights else { return nil }
        return RenderSceneSnapshot(frameIdentifier: frameIdentifier, interpolationAlpha: 1,
                                   views: [view], instances: instances, budget: budget,
                                   localLights: lights, atmospheres: [viewID: atmosphere])
    }

    static func makeMeshes(weather: Bool = false) throws -> [SceneRenderMesh] {
        let floorMaterial = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.92)!
        let floor: SceneMesh?
        if weather {
            var halo: [Float] = []
            halo.reserveCapacity(17 * 19)
            for z in -1...15 {
                let rowScale: Double = cos(Double(z) * 0.3)
                for x in -1...17 {
                    let height: Double = 0.035 * sin(Double(x) * 0.4) * rowScale
                    halo.append(Float(height))
                }
            }
            floor = HeightfieldTile(origin: weatherOrigin, cellsX: 16, cellsZ: 14, spacing: [1, 1], haloHeights: halo)?
                .mesh(linearColor: [0.24, 0.27, 0.29], metallicRoughness: floorMaterial)
        } else {
            floor = SceneMesh(
                vertices: [
                    .init(position: [-8, -1.25, -10], normal: [0, 1, 0], uv: [0, 0]),
                    .init(position: [-8, -1.25, 4], normal: [0, 1, 0], uv: [0, 1]),
                    .init(position: [8, -1.25, 4], normal: [0, 1, 0], uv: [1, 1]),
                    .init(position: [8, -1.25, -10], normal: [0, 1, 0], uv: [1, 0])
                ],
                indices: [0, 1, 2, 0, 2, 3], linearColor: [0.24, 0.27, 0.29],
                metallicRoughness: floorMaterial
            )
        }
        guard let floor, let sphere = makeSphere(), let box = makeBox() else {
            throw SnapshotLabSceneError.invalidFixture
        }
        return [SceneRenderMesh(identifier: floorMeshID, mesh: floor),
                SceneRenderMesh(identifier: sphereMeshID, mesh: sphere),
                SceneRenderMesh(identifier: boxMeshID, mesh: box)]
    }

    private static let weatherTransitions: (toStorm: EnvironmentTransition, toClear: EnvironmentTransition) = {
        let clear = EnvironmentWeather(windXCentimetersPerSecond: 50, windZCentimetersPerSecond: 0,
                                       rainPermille: 0, wetnessPermille: 0)!
        let storm = EnvironmentWeather(windXCentimetersPerSecond: 800, windZCentimetersPerSecond: 300,
                                       rainPermille: 1000, wetnessPermille: 1000)!
        return (EnvironmentTransition(startMillisecondOfDay: 43_200_000, durationMilliseconds: 8_000,
                                      from: clear, to: storm)!,
                EnvironmentTransition(startMillisecondOfDay: 43_208_000, durationMilliseconds: 8_000,
                                      from: storm, to: clear)!)
    }()

    private static let weatherProfile: SceneAtmosphereProfile = {
        let clearEndpoint = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.66, 0.75, 0.84],
            nightHazeColor: [0.16, 0.19, 0.25], extinctionPerMeter: 0.005)!
        let stormEndpoint = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.32, 0.38, 0.46],
            nightHazeColor: [0.08, 0.1, 0.15], extinctionPerMeter: 0.085)!
        return SceneAtmosphereProfile(clear: clearEndpoint, storm: stormEndpoint)
    }()

    /// Sample the 16-second cycle from elapsed time so rounding never accumulates between frames.
    private static func weatherAtmosphere(_ elapsed: Double) -> SceneAtmosphere? {
        let phase = elapsed.truncatingRemainder(dividingBy: 16)
        let transition = phase < 8 ? weatherTransitions.toStorm : weatherTransitions.toClear
        let local = phase < 8 ? phase : phase - 8
        let state = transition.sample(elapsedMilliseconds: UInt64((local * 1000).rounded(.down)))
        return weatherProfile.sample(state: state, outdoorExposure: 1, daylight: 1)
    }

    private static let weatherLights: SceneLocalLightSet? = {
        let point = SceneLocalLight(identifier: identifier(201), position: WorldPosition(meters: [-2, 1.2, -4])!,
                                    linearColor: [1, 0.55, 0.24], intensity: 8, rangeMeters: 9)!
        let cone = SceneSpotCone(direction: [-0.2, -1, -0.6], innerCosine: 0.96, outerCosine: 0.82)!
        let spot = SceneLocalLight(identifier: identifier(202), position: WorldPosition(meters: [2, 3, -3])!,
                                   linearColor: [0.45, 0.65, 1], intensity: 12, rangeMeters: 12, spotCone: cone)!
        return SceneLocalLightSet([point, spot])
    }()

    static func makeWeatherWorkingSet() throws -> NativeSceneSnapshotWorkingSet {
        let mib = 1_024 * 1_024
        guard let renderer = SceneSnapshotRendererBudget(maximumMeshes: 3, maximumInstances: 3,
            maximumResourceBytes: 16 * mib, maximumTextures: 8, maximumDrawCalls: 3),
              let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
                maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: 272 * mib,
                maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: 272 * mib,
                maximumTotalLogicalBytes: 16 * mib, maximumLiveLeaseCount: 4) else {
            throw SnapshotLabSceneError.invalidFixture
        }
        return try NativeSceneSnapshotWorkingSet(rendererBudget: renderer,
            maximumTargetAllocationBytes: 128 * mib, maximumTargetResidencyBytes: 256 * mib,
            sharedBudget: ResourceResidencyBudget(limits: limits))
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
