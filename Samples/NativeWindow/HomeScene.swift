import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import simd

@MainActor
final class HomeScene {
    typealias ID = SceneRenderIdentifier
    var meshes = [SceneRenderMesh]()
    let walk: HomeWalk
    var localLightShadows = false
    private let surroundings, vault, shell, front, left, right: [ID]
    private let broadleaf: ID
    private let understory: [ID]
    private let car, glazingMesh, cockpit, decor: [ID]
    private let succulent, haworthia: ID
    static let parking = HomePoint(4.1,0.012,10.6)
    static let vehicle = HomeSolid(low: parking - HomePoint(1.07,0,2.28),
                                   high: parking + HomePoint(1.07,1.48,2.28))
    private let planter, palmNear, palmFar: ID
    private static let palms: [(Float, Float, Float)] = [
        (-7.8, -12.8, 4.2), (7.8, -10.8, 5.7), (-6.7, 9.3, 4.4), (6.95, 9.9, 4.8)
    ]
    private static let placements: [HomePoint] = [
        [-2.54,0,5.94], [2.54,0,6.32], [-3.68,0,-5.78], [3.68,0,-5.78]
    ]
    private var waves = [[ID]]()
    private var figures = [[ID]]()
    private var sockets = [HomeHeadAttachment]()
    private var portraits = [(near: ID, greeting: ID, reference: ID)]()
    private static let panes: [SceneGlazing] = [
        (-7.98,-3.16,0.0),(-7.62,1.76,3.4),(3.46,7.72,0),(3.46,7.72,3.4)
    ].map { (x: (Double,Double,Double)) in
        SceneGlazing(minimum: WorldPosition(meters: [x.0,x.2+0.8,5.045])!,
                     maximum: WorldPosition(meters: [x.1,x.2+2.71,5.045])!,
                     absorption: 0.24,upper: [0.46,0.67,0.88],lower: [0.12,0.19,0.09])!
    }
    private let blockers, localBlockers: [SceneSunBlocker]
    private let solids: [HomeSolid]
    // Upper bounds include the near/far switch and the adjoining garden.
    var repeatedMeshCounts: [ID: Int] {
        [palmNear: Self.palms.count + 2, palmFar: Self.palms.count,
         broadleaf: HomeBorder.bushes.count + 3, succulent: HomeBorder.succulents.count,
         planter: Self.placements.count, haworthia: 2]
    }

    var vaultIdentifier: [ID] { vault }
    var waveIdentifiers: Set<ID> { Set(waves.flatMap { $0 }) }
    var portraitIdentifiers: Set<ID> { Set(portraits.flatMap { [$0.near, $0.greeting, $0.reference] }) }
    var indoorGroupIdentifiers: Set<ID> { Set(shell + decor + cockpit) }
    var outdoorMeshIdentifiers: Set<ID> {
        Set([planter, palmNear, palmFar, broadleaf, succulent, haworthia] + surroundings + understory + car + front + left + right + waves.flatMap { $0 })
    }

    init() throws {
        var house = HomeBuilder()
        house.house()
        var garden = HomeBuilder()
        garden.garden()
        for base: Float in [0,3.4] {
            for i in 0..<17 {
                let h = base + Float(i+1)*0.2
                house.box(.oak, [6.8,h-0.1,3-(Float(i)+0.5)*6/17], [1.6,0.2,6/17])
            }
        }
        guard let url = try demoResources.require().url(forResource: "planter", withExtension: "mesh.json",
                                          subdirectory: "HouseFixtures") else { throw HomeCheckError.failed("missing planter") }
        let asset = try StaticMeshPack.read(from: url)
        guard asset.materials.count == 7, asset.submeshes.count == 7,
              asset.vertices.allSatisfy({ abs($0.position.x) <= 0.7 && abs($0.position.z) <= 0.7 &&
                  (0...1.7).contains($0.position.y) }) else { throw HomeCheckError.failed("planter envelope") }
        let pots = Self.placements.map {
            HomeSolid(low: $0 - HomePoint(0.28,0,0.28), high: $0 + HomePoint(0.28,0.54,0.28))
        }
        let trunks = Self.palms.map { x, z, height in
            HomeSolid(low: [x-0.14,0,z-0.14], high: [x+0.14,height,z+0.14])
        }
        let vehicle = Self.vehicle
        localBlockers = house.blockers
        blockers = house.blockers.map {
            SceneSunBlocker(minimum: $0.minimum, maximum: $0.maximum, visibilityMask: $0.visibilityMask)!
        }
        solids = house.cameraBlocks + garden.cameraBlocks + trunks + [vehicle] + pots + Self.panes.map {
            HomeSolid(low: HomePoint($0.minimum.meters), high: HomePoint($0.maximum.meters))
        }
        // Decorative meshes clip the camera only. Keep the saved walking space compatible.
        walk = try HomeWalk(solids: house.solids + garden.solids + trunks + [vehicle])
        shell = try house.append(to: &meshes,sheltered: true) + garden.append(to: &meshes)
        // The draw planner sorts by mesh ID. Register the foreground
        // leaf clusters ahead of the car and drive for repeatable cut input.
        guard let file = try demoResources.require().url(forResource:"succulent",withExtension:"mesh.json",subdirectory:"HouseFixtures")
        else { throw HomeCheckError.failed("missing succulent") }
        let plant = try StaticMeshPack.read(from:file)
        guard plant.vertices.count == 1933, plant.indices.count == 7698, plant.materials.count == 1,
              plant.vertices.allSatisfy({ simd_length($0.position) < 3.84 && $0.position.y >= 0 })
        else { throw HomeCheckError.failed("succulent envelope") }
        succulent = ID(rawValue: UInt64(meshes.count+10))!
        meshes.append(.init(identifier:succulent,mesh:plant))
        guard let scanURL = try demoResources.require().url(forResource:"haworthia",withExtension:"mesh.json",subdirectory:"HouseFixtures")
        else { throw HomeCheckError.failed("missing haworthia") }
        let scan = try StaticMeshPack.read(from:scanURL)
        guard scan.vertices.count == 3171, scan.indices.count == 4029*3, scan.materials.count == 1,
              scan.vertices.allSatisfy({ abs($0.position.x)<10 && abs($0.position.z)<11 &&
                  (-0.01...27).contains($0.position.y) }) else { throw HomeCheckError.failed("haworthia envelope") }
        haworthia = ID(rawValue: UInt64(meshes.count+10))!
        meshes.append(.init(identifier:haworthia,mesh:scan))
        var coupe = HomeBuilder()
        // Keep tire contact and body shading with the raster vehicle.
        coupe.box(.drive,[0,-0.06,1.4],[3.8,0.12,10])
        coupe.parkedCoupe(glassOnly:false)
        car = try coupe.append(to: &meshes)
        var windows = HomeBuilder()
        windows.parkedCoupe(glassOnly:true)
        glazingMesh = try windows.append(to:&meshes)
        guard glazingMesh.count == 1 else { throw HomeCheckError.failed("vehicle shell") }
        meshes[meshes.count-1].surface = .glazing(absorption:0.32)
        var interior = HomeBuilder()
        interior.cabin()
        cockpit = try interior.append(to:&meshes,sheltered:true)
        var details = HomeBuilder()
        details.dressInterior()
        details.facadeDetail()
        decor = try details.append(to:&meshes,sheltered:true)
        var street = HomeBuilder()
        street.neighborhood()
        surroundings = try street.append(to: &meshes)
        var background = HomeBuilder()
        background.daylightVault()
        vault = try background.append(to: &meshes)
        var bush = HomeBuilder()
        bush.broadleaf()
        let shrub = try bush.append(to:&meshes)
        guard shrub.count == 1 else { throw HomeCheckError.failed("broadleaf mesh budget") }
        broadleaf = shrub[0]
        // Batch fixed beds once. The moving heads need independent instances.
        var beds = HomeBuilder()
        for (i, bed) in HomeBorder.plants.enumerated() {
            beds.understory(tall:!i.isMultiple(of:2),origin:bed.root,radius:bed.radius,yaw:bed.seed*1.31)
        }
        understory = try beds.append(to:&meshes)
        planter = ID(rawValue: UInt64(meshes.count+10))!
        meshes.append(.init(identifier: planter, mesh: asset))
        func palm(_ name: String, triangles: Int) throws -> SceneMesh {
            guard let url = try demoResources.require().url(forResource: name, withExtension: "mesh.json",
                                              subdirectory: "HouseFixtures") else { throw HomeCheckError.failed(name) }
            let mesh = try StaticMeshPack.read(from: url)
            guard mesh.materials.count == 5, mesh.submeshes.count == 5, mesh.indices.count == triangles * 3,
                  mesh.vertices.allSatisfy({ abs($0.position.x) <= 3 && abs($0.position.z) <= 3 &&
                      (0...6).contains($0.position.y) }) else { throw HomeCheckError.failed(name) }
            return mesh
        }
        palmNear = ID(rawValue: UInt64(meshes.count+10))!
        meshes.append(.init(identifier: palmNear, mesh: try palm("palm-near", triangles: 1000)))
        palmFar = ID(rawValue: UInt64(meshes.count+10))!
        meshes.append(.init(identifier: palmFar, mesh: try palm("palm-far", triangles: 200)))
        for step in 0..<8 {
            var pool = HomeBuilder()
            pool.poolSurface(phase: Float(step)*(.pi/4))
            waves.append(try pool.append(to: &meshes))
        }
        var entry = HomeBuilder()
        entry.box(.walnut,[0,1.4,5],[2,2.8,0.08])
        entry.box(.brass,[0.83,1.23,4.92],[0.04,0.52,0.08])
        entry.box(.brass,[0.83,1.23,5.08],[0.052,0.68,0.09])
        entry.box(.steel,[0,0.011,5.04],[2,0.022,0.2])
        for i in 1..<8 {
            entry.box(.charcoal,[-1+Float(i)*0.25,1.4,5.042],[0.007,2.8,0.004])
        }
        front = try entry.append(to: &meshes)
        func panel(_ side: Float) -> HomeBuilder {
            var builder = HomeBuilder()
            for x: Float in [0.025,1.38,2.77] {
                builder.box(.charcoal,[x*side,1.4,-5],[0.05,2.8,0.084])
            }
            for y: Float in [0.035,2.765] {
                builder.box(.charcoal,[1.4*side,y,-5],[2.8,0.07,0.084])
            }
            builder.box(.brass,[0.094*side,1.2,-4.93],[0.032,0.48,0.08])
            return builder
        }
        left = try panel(-1).append(to: &meshes)
        right = try panel(1).append(to: &meshes)
        func portrait(_ name: String) throws -> ID {
            try Self.appendPortrait(name, to: &meshes)
        }
        for female in [false,true] {
            let name = female ? "female" : "male"
            portraits.append((try portrait(name+"-portrait"),try portrait(name+"-greeting"),try portrait(name+"-distant")))
            for pose in 0..<21 {
                var actor = HomeBuilder()
                let index = (pose-1)%8
                sockets.append(actor.person(female: female, phase: Float(index)*(.pi/4),
                             walking: (1...8).contains(pose), swimming: (9...16).contains(pose),
                             greeting: pose > 16))
                figures.append(try actor.append(to: &meshes))
            }
        }
    }

    static func appendPortrait(_ name: String, to meshes: inout [SceneRenderMesh]) throws -> ID {
        // Millimetres, using the convex-patch approximation only on skin.
        guard let diffusion = SkinDiffuseProfile(material:.init(rawValue:0), radius:22, lengths:[2.45,1.05,0.56])
        else { throw HomeCheckError.failed("diffusion profile") }
        guard let url = try demoResources.require().url(forResource:name,withExtension:"mesh.json",subdirectory:"HouseFixtures")
        else { throw HomeCheckError.failed("missing portrait") }
        let mesh = try StaticMeshPack.read(from:url)
        guard mesh.materials.count == 4, mesh.submeshes.count == 4,
              mesh.vertices.allSatisfy({ abs($0.position.x) < 13 && abs($0.position.z) < 15 &&
                  (-6...25).contains($0.position.y) })
        else { throw HomeCheckError.failed("portrait envelope") }
        let id = ID(rawValue:UInt64(meshes.count+10))!
        meshes.append(.init(identifier:id,mesh:mesh))
        meshes[meshes.count-1].surface = .skin(diffusion)
        return id
    }

    func verifyFigures() throws {
        func shirtUVs(_ pose: Int) -> [SIMD2<Float>] {
            var uv = [SIMD2<Float>]()
            for entry in meshes where figures[pose].contains(entry.identifier) {
                let mesh = entry.mesh
                for part in mesh.submeshes where part.material.rawValue == HomeFinish.clay.rawValue ||
                    part.material.rawValue == HomeFinish.indigo.rawValue {
                    for i in part.indexRange { uv.append(mesh.vertices[Int(mesh.indices[i])].uv) }
                }
            }
            return uv
        }
        func soles(_ pose: Int) -> [HomePoint] {
            meshes.filter { figures[pose].contains($0.identifier) }
                .flatMap { $0.mesh.vertices }.map(\.position).filter { $0.y < 0.02 }
        }
        for base in [0,21] {
            let garment = shirtUVs(base)
            guard garment.contains([1,1]), (1...20).allSatisfy({ shirtUVs(base+$0) == garment })
            else { throw HomeCheckError.failed("garment coordinates changed between poses") }
            let idle = soles(base)
            guard !idle.isEmpty, (17...20).allSatisfy({ soles(base+$0) == idle })
            else { throw HomeCheckError.failed("greeting shifted feet") }
        }
    }

    static func limits() throws -> NativeSceneSnapshotWorkingSet {
        let mib = 1_048_576
        guard let renderer = SceneSnapshotRendererBudget(maximumMeshes: 128, maximumInstances: 64,
            maximumResourceBytes: 64*mib, maximumTextures: 2048, maximumDrawCalls: 256,
            maximumRainStreaks: 2048, allowsGlazing: true),
              let budget = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
                maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: 320*mib,
                maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: 320*mib,
                maximumTotalLogicalBytes: 64*mib, maximumLiveLeaseCount: 4)
        else { throw SnapshotLabSceneError.invalidFixture }
        return try .init(rendererBudget: renderer, maximumTargetAllocationBytes: 128*mib,
            maximumTargetResidencyBytes: 256*mib, sharedBudget: ResourceResidencyBudget(limits: budget))
    }

    private func camera() -> (SceneCameraPose,Bool) {
        let s = walk.state
        if let look = walk.seatLook {
            let turn = simd_quatf(angle: -Float.pi-look.x,axis:[0,1,0])
            let pitch = simd_quatf(angle: look.y,axis:[1,0,0])
            let eye = Self.parking + HomePoint(-0.37,1.09,-0.21)
            return (.init(position:WorldPosition(meters:SIMD3<Double>(eye))!,
                          orientation:SceneRenderOrientation(xyzw:(turn*pitch).vector)!),false)
        }
        let rot = simd_quatf(angle: -s.yaw, axis: [0,1,0]) * simd_quatf(angle: s.pitch, axis: [1,0,0])
        let eye = s.player + HomePoint(0,s.swimming ? 0.27 : 1.59,0)
        var position = eye
        if s.thirdPerson {
            for i in 1...32 {
                let q = eye + rot.act([0,0,Float(i)*0.085])
                guard q.y < max(eye.y, s.player.y+2.85), q.y > s.player.y+0.18,
                      !solids.contains(where: { $0.intersects(q,radius: 0.14,height: 0.14) }),
                      !(abs(q.z-5)<0.17 && !s.front && q.y < 3 && abs(q.x)<1.2),
                      !(abs(q.z+5)<0.17 && (!s.rear || abs(q.x)>1.25) && q.y < 3 && abs(q.x)<2.8) else { break }
                position = q
            }
        }
        return (.init(position: WorldPosition(meters: SIMD3<Double>(position))!,
                      orientation: SceneRenderOrientation(xyzw: rot.vector)!),simd_distance(position,eye)>0.64)
    }

    func snapshot(_ aspect: Float, _ frame: UInt64, shadows: Bool = true, windows: Bool = true, skyLighting: Bool = true,
                  indirect: Bool = true, floorReturns: Bool = true, deckSky: Bool = true, plants: Bool = true, distantPalmsOnly: Bool = false, backdrop: Bool = true,
                  grasses: Bool = true, reflectedSky: Bool = true, neighborhood: Bool = true, parked: Bool = true, succulents: Bool = true, vehicleGlass: Bool = true, cabin: Bool = true, expression: Bool = true) -> RenderSceneSnapshot? {
        let viewID = SnapshotLabScene.viewID
        let s = walk.state
        let (eye,showPlayer) = camera()
        let night = s.weather == 2, rain = s.weather == 1
        // Match the incident sheet radiance to the time of day, independent
        // of the optional skylight contribution to opaque materials.
        let upper: HomePoint = night ? [0.092,0.135,0.24] : rain ? [0.42,0.49,0.56] : [1.25,1.68,2.15]
        let lower: HomePoint = night ? [0.018,0.015,0.011] : [0.12,0.17,0.073]
        // The rear sliding doors sit under a two-metre deck. Retain the
        // sheltered daytime horizon here to keep the interior legible.
        let rearSky: HomePoint = night || rain ? upper : [0.49,0.61,0.72]
        let rearGround: HomePoint = night || rain ? lower : [0.07,0.049,0.042]
        let panes = Self.panes.map { pane in
            SceneGlazing(minimum:pane.minimum, maximum:pane.maximum, absorption:pane.absorption,
                         upper:reflectedSky ? upper : .zero, lower:reflectedSky ? lower : .zero)!
        }
        guard let skyLight = SceneAtmosphere.Skylight(
                zenith: night ? [0.059,0.081,0.14] : rain ? [0.33,0.39,0.46] : [0.241,0.312,0.425],
                ground: night ? [0.012,0.011,0.018] : rain ? [0.08,0.085,0.09] : [0.096,0.071,0.049]),
              let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: walk.seatLook == nil ? 1.03 : 1.19, aspectRatio: aspect,
                nearPlaneMeters: 0.07, farPlaneMeters: 120),
              let sun = SceneRenderDirectionalLight(directionTowardLight: [-0.63,0.58,0.51],
                linearColor: night ? [0.48,0.65,1] : [1,0.89,0.73], intensity: night ? 0.18 : rain ? 0.86 : 3.35),
              let view = SceneRenderView(identifier: viewID, previousCameraPose: eye, currentCameraPose: eye,
                projection: projection, worldOrigin: WorldPosition(meters: .zero)!, maximumAxisOffsetMeters: 128,
                directionalLight: sun),
              let sky = SceneAtmosphere(linearHazeColor: night ? [0.018,0.031,0.08] :
                rain ? [0.31,0.36,0.42] : [0.48,0.69,0.91], extinctionPerMeter: rain ? 0.025 : 0.00076,
                wetness: rain ? 1 : 0, reflectsWetSurfaces: rain, usesHazeBackground: true, usesWetnessMask: true,
                skylight: skyLighting ? skyLight : nil),
              let glazing = SceneGlazing(minimum: WorldPosition(meters: [-2.8,0,-5])!,
                maximum: WorldPosition(meters: [2.8,2.8,-5])!, openingFraction: s.rear ? 0.5 : 0,
                absorption: 0.14, upper: rearSky, lower: rearGround),
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 64, maximumLogicalBytes: 65536)
        else { return nil }
        var instances = [SceneRenderInstance]()
        func add(_ ids: [ID], _ p: HomePoint = .zero, _ yaw: Float = 0) {
            let pose = SceneRenderPose(position: WorldPosition(meters: SIMD3<Double>(p))!,
                orientation: SceneRenderOrientation(xyzw: simd_quatf(angle: -yaw,axis: [0,1,0]).vector)!)!
            for id in ids {
                instances.append(.init(identifier: id,entityIdentifier: id,meshIdentifier: id,
                                       previousPose: pose,currentPose: pose))
            }
        }
        add(shell)
        if backdrop { add(decor) }
        if backdrop && neighborhood { add(surroundings) }
        if backdrop && !rain && !night { add(vault) }
        if backdrop && grasses {
            func plant(_ mesh: ID, _ number: Int, _ root: HomePoint, _ radius: Float, _ yaw: Float) {
                let id = ID(rawValue: UInt64(number))!
                let pose = SceneRenderPose(position: WorldPosition(meters: SIMD3<Double>(root))!,
                    orientation: SceneRenderOrientation(xyzw: simd_quatf(angle:yaw,axis:[0,1,0]).vector)!,
                    scale: HomePoint(repeating:radius))!
                instances.append(.init(identifier:id,entityIdentifier:id,meshIdentifier:mesh,
                                       previousPose:pose,currentPose:pose))
            }
            if neighborhood {
                plant(palmNear,780,[-6.48,0,26.25],1.14,1.4)
                plant(palmNear,781,[6.48,0,26.25],1,1.0)
                for i in 0..<3 {
                    plant(broadleaf,782+i,[Float(i)*1.75+0.6,0,27.45],1.24+Float(i)*0.13,Float(i)*1.7)
                }
            }
            for (i, root) in HomeBorder.succulents.enumerated() where succulents {
                plant(succulent,790+i,root,(2.1+0.31*Float(i%3))/16,Float(i)*2.37)
            }
            add(understory)
            for (i, bush) in HomeBorder.bushes.enumerated() {
                plant(broadleaf,750+i,bush.root,bush.radius,Float(i)*2.4)
            }
        }
        if backdrop && parked {
            add(car,Self.parking)
            if cabin { add(cockpit,Self.parking) }
            if walk.seatLook == nil && vehicleGlass { add(glazingMesh,Self.parking) }
        }
        if plants {
            for (index, center) in Self.placements.enumerated() {
                let scanned = backdrop && (index == 0 || index == 3)
                let pose = SceneRenderPose(position: WorldPosition(meters: SIMD3<Double>(center))!,
                    orientation: SceneRenderOrientation(xyzw: simd_quatf(angle: Float(index)*1.87,axis:[0,1,0]).vector)!,
                    scale:HomePoint(repeating:scanned ? 0.033 : 1))!
                let id = ID(rawValue: UInt64(700+index))!
                instances.append(.init(identifier:id,entityIdentifier:id,meshIdentifier:scanned ? haworthia : planter,
                                       previousPose:pose,currentPose:pose))
            }
        }
        for (index, palm) in Self.palms.enumerated() {
            let (x,z,height) = palm
            let center = HomePoint(x,0,z)
            let pose = SceneRenderPose(position: WorldPosition(meters: SIMD3<Double>(center))!,
                orientation: SceneRenderOrientation(xyzw: simd_quatf(angle: Float(index)*1.87,axis:[0,1,0]).vector)!,
                scale: [1,height/4.4,1])!
            let id = ID(rawValue: UInt64(710+index))!
            let near = !distantPalmsOnly && simd_distance(HomePoint(eye.position.meters),center) < 14
            instances.append(.init(identifier:id,entityIdentifier:id,meshIdentifier:near ? palmNear : palmFar,
                                   previousPose:pose,currentPose:pose))
        }
        add(front,[s.front ? -2.08 : 0,0,0])
        add(left,[s.rear ? -1.4 : 0,0,0])
        add(right,[s.rear ? 1.4 : 0,0,0])
        let tick = walk.ticks
        add(waves[(tick/8)%8])
        func figure(_ index: Int, _ position: HomePoint, _ yaw: Float) {
            add(figures[index],position,yaw)
            let attachment = sockets[index]
            let pair = portraits[index/21]
            let id = backdrop ? (expression && index%21 >= 17 ? pair.greeting : pair.near) : pair.reference
            let body = simd_quatf(angle:-yaw,axis:[0,1,0])
            let orientation = body * simd_quatf(angle:attachment.turn,axis:[0,1,0])
            let center = position + body.act(attachment.socket)
            let pose = SceneRenderPose(position:WorldPosition(meters:SIMD3<Double>(center))!,
                orientation:SceneRenderOrientation(xyzw:orientation.vector)!, scale:HomePoint(repeating:attachment.scale))!
            instances.append(.init(identifier:id,entityIdentifier:id,meshIdentifier:id,previousPose:pose,currentPose:pose))
        }
        if showPlayer {
            let pose = s.swimming ? 9+(tick/6)%8 : walk.moving ? 1+Int(walk.distance*5)%8 : 0
            figure((s.female ? 21 : 0)+pose,s.player,s.yaw)
        }
        let pose = walk.wave>0 ? 17+(tick/6)%4 : walk.strolling ? 1+(tick/9)%8 : 0
        figure((s.female ? 0 : 21)+pose,walk.partner,walk.partnerYaw)
        var lights = s.lamps ? Self.interiorLights(night:night, detailed:backdrop) : []
        let field = SceneRainVolume(minimum: WorldPosition(meters: [-10,0,-15])!,
            maximum: WorldPosition(meters: [10,8,-7.1])!, phase: Float(tick%30)/30,
            intensity: 0.92, streaks: 2048, driftMeters: [0.72,-0.14])
        // Keep the established route unchanged unless the local-shadow option
        // is explicitly enabled. Both paths use the same boxes for sun and bounce.
        var shadowsForView = localLightShadows ? localBlockers : blockers
        func cast(_ position: HomePoint) {
            let low = position + HomePoint(-0.16,0.03,-0.13)
            let high = position + HomePoint(0.16,1.53,0.13)
            if let box = SceneSunBlocker(minimum: WorldPosition(meters: SIMD3<Double>(low))!,
                                         maximum: WorldPosition(meters: SIMD3<Double>(high))!) {
                shadowsForView.append(box)
            }
        }
        for (x,z,height) in Self.palms where z > 0 {
            guard let trunk = SceneSunBlocker(minimum: WorldPosition(meters:[Double(x)-0.12,0,Double(z)-0.12])!,
                maximum: WorldPosition(meters:[Double(x)+0.12,Double(height),Double(z)+0.12])!) else { return nil }
            shadowsForView.append(trunk)
        }
        if backdrop && parked && walk.seatLook == nil {
            let center = SIMD3<Double>(Self.parking)
            guard let body = SceneSunBlocker(minimum: WorldPosition(meters:center - [0.83,-0.13,2.06])!,
                                             maximum: WorldPosition(meters:center + [0.83,0.86,2.06])!)
            else { return nil }
            shadowsForView.append(body)
        }
        cast(walk.partner)
        if showPlayer && !s.swimming { cast(s.player) }
        if backdrop && indirect && floorReturns {
            guard let bounced = Self.floorBounce(view:view,sun:sun,zenith:skyLighting ? skyLight.zenith : .zero,
                lamps:lights,blockers:shadows ? shadowsForView : []) else { return nil }
            lights += bounced
        }
        // Approximate the bright opening above the pool hedge. This lobe
        // stays in world space as people move, independent of the porch lamps.
        if backdrop && skyLighting && deckSky && !night {
            guard let opening = SceneSpotCone(direction:[-0.44,-0.48,0.76],innerCosine:0.86,outerCosine:0.42),
                  let skyReturn = SceneLocalLight(identifier:ID(rawValue:650)!,
                    position:WorldPosition(meters:[3.9,3.65,-9.8])!,
                    linearColor:skyLight.zenith, intensity:rain ? 8 : 27,
                    rangeMeters:6.5,spotCone:opening) else { return nil }
            lights.append(skyReturn)
        }
        guard let lightSet = SceneLocalLightSet(lights) else { return nil }
        return RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1, views: [view],
            instances: instances,budget: budget, localLights: lights.isEmpty ? nil : lightSet,
            atmospheres: [viewID:sky],rain: rain && eye.position.meters.z < -5 ? field : nil,glazing: glazing,bouncePanels: indirect ? Self.houseBouncePanels : [],
            sunBlockers: shadows ? shadowsForView : [],rasterPanes: windows ? panes : [])
    }

    static func run(_ arguments: [String]) throws {
        if arguments == ["--v2"] || arguments == ["--v2", "--no-mfx"] {
            try HomeProductionApp.run(scene: HomeScene(), useMetalFX: arguments.count == 1)
            return
        }
        guard arguments.isEmpty || arguments == ["--local-light-shadows"] || (arguments.count == 2 && ["--record","--restore"].contains(arguments[0])
            && !arguments[1].isEmpty && !arguments[1].hasPrefix("-")) else { throw DemoArgumentsError.usage }
        let scene = try HomeScene()
        scene.localLightShadows = arguments == ["--local-light-shadows"]
        let directory = arguments.count == 2 ? arguments.last.map { URL(fileURLWithPath: $0,isDirectory: true) } : nil
        if let directory, arguments.first == "--restore" {
            try scene.walk.restore(from: CheckpointStore(directory: directory))
        }
        if let directory, arguments.first == "--record", FileManager.default.fileExists(atPath: directory.path) {
            throw CheckpointStore.Failure.unavailable
        }
        if let directory, arguments.first == "--record" { scene.walk.enableRecording(directory) }
        let input = NativeSceneInput(), overlay = NativeSceneOverlay()
        if let failure = NativeSceneSnapshotApp.runReportingStartupFailure(meshes: scene.meshes,
            viewIdentifier: SnapshotLabScene.viewID, title: "AEGIS · Courtyard House", workingSet: try Self.limits(),
            input: input, overlay: overlay, snapshotProvider: { aspect,frame,time in
                let walk = scene.walk
                do { try walk.update(input.drain(), time: time) }
                catch {
                    overlay.present(.init(heading: "Input unavailable",hint: "Reopen the house to restart."))
                    return nil
                }
                overlay.present(.init(heading: walk.state.goal,
                    hint: "WASD move · Arrows look · Space run · C view · G swap · L local lights · T sky · R reset  " + walk.saveMessage,
                    caption: walk.interaction.map { "E   " + $0 } ?? walk.companionActivity))
                return scene.snapshot(aspect,frame)
            }) {
            presentNativeHostStartupFailure(failure)
            throw failure
        }
    }
}
