import AegisCore
import AegisMetal
import Foundation
import simd

/// Original, metre-scale sample. The opening faces +Z, the pavement lies at Y=0.
/// Only this fixture authors a shelter mask. Games supply their own material maps.
@MainActor
enum WeatherStorefront {
    static let enabled = ProcessInfo.processInfo.environment["AEGIS_STOREFRONT"] == "1"
    private static let origin = WorldPosition(meters: .zero)!
    private static let streetEye = SIMD3<Float>(0,1.6,4.3)
    private static let insideEye = SIMD3<Float>(0,1.6,-2.75)
    private static let building = SceneRenderIdentifier(rawValue: 20)!
    private static let ground = SceneRenderIdentifier(rawValue: 21)!

    static func meshes() throws -> [SceneRenderMesh] {
        guard let cube = SnapshotLabScene.makeBox(), let facade = facade(cube),
              let pavement = pavement() else { throw SnapshotLabSceneError.invalidFixture }
        return [.init(identifier: building, mesh: facade), .init(identifier: ground, mesh: pavement)]
    }

    private static func facade(_ cube: SceneMesh) -> SceneMesh? {
        typealias V = SIMD3<Float>
        enum Finish: Int, CaseIterable {
            case plaster, enamel, frame, oak, walnut, brass, pearl, lamp, stone, clay, shelf
        }
        let colors: [V] = [[0.56,0.47,0.36], [0.025,0.12,0.11], [0.025,0.032,0.036],
                           [0.45,0.20,0.072], [0.16,0.058,0.02], [0.77,0.46,0.16],
                           [0.78,0.73,0.62], [0.22,0.15,0.08], [0.15,0.16,0.17], [0.39,0.095,0.045],
                           [0.45,0.20,0.072]]
        var parts: [Finish: [(V,V)]] = [:]
        func block(_ finish: Finish, _ center: V, _ size: V) {
            parts[finish, default: []].append((center, size))
        }
        block(.plaster, [0,2,-5.1], [16,4,0.2])
        for x: Float in [-5.95, 5.95] {
            block(.walnut, [x,1.55,-3.55], [0.15,3,2.85])
        }
        block(.stone, [0,0.045,-3.5], [16,0.09,3])
        block(.walnut, [0,3.05,-3.5], [16,0.14,3])
        block(.enamel, [0,3.65,-2.1], [16,1.45,0.28])
        block(.brass, [0,3.08,-1.95], [16,0.025,0.04])
        block(.frame, [0,2.93,-1.32], [16,0.12,1.9])
        block(.enamel, [0,2.82,-0.4], [16,0.22,0.12])
        block(.brass, [0,2.72,-0.33], [16,0.025,0.02])
        // Folded fascia, standing seams and separate soffit ribs catch grazing light.
        block(.brass, [0,2.91,-0.33], [16,0.012,0.02])
        for seam in -6...6 {
            let x = Float(seam) * 0.8
            block(.frame, [x,2.82,-0.33], [0.016,0.17,0.024])
            block(.walnut, [x,2.86,-1.53], [0.047,0.02,1.74])
        }
        for x: Float in [-6,-2,2,6] {
            block(.plaster, [x,1.45,-2.1], [0.42,2.9,0.48])
            block(.stone, [x,0.24,-2.1], [0.49,0.48,0.56])
            block(.frame, [x,0.052,-2.1], [0.56,0.104,0.63])
            block(.stone, [x,0.49,-2.1], [0.53,0.044,0.60])
            block(.brass, [x,0.52,-2.1], [0.46,0.016,0.52])
            block(.stone, [x,2.75,-2.1], [0.52,0.18,0.58])
            block(.walnut, [x,2.64,-2.1], [0.48,0.04,0.54])
            for side: Float in [-1,1] {
                block(.oak, [x+0.184*side,1.58,-1.855], [0.034,2.08,0.04])
                block(.brass, [x+0.081*side,1.56,-1.751], [0.014,0.50,0.02])
                block(.frame, [x,1.56+0.243*side,-1.776], [0.216,0.032,0.115])
            }
            block(.frame, [x,1.56,-1.83], [0.18,0.54,0.09])
            block(.lamp, [x,1.56,-1.77], [0.13,0.45,0.05])
        }
        var parcelIndex = 0
        var shelfContacts = ShelfContacts()
        for x: Float in [-4,0,4] {
            block(.frame, [x,2.36,-2], [3.6,0.06,0.12])
            for i in -3...3 {
                block(.frame, [x+Float(i)*0.46,2.64,-2], [0.04,0.52,0.1])
            }
            block(.brass, [x,2.862,-1.036], [2.78,0.016,0.025])
            block(.oak, [x,2.31,-1.98], [3.56,0.042,0.18])
            for i in -3...3 {
                block(.brass, [x+Float(i)*0.46,2.38,-1.94], [0.067,0.064,0.032])
            }
            block(.lamp, [x,2.85,-1.1], [2.7,0.04,0.09])
            block(.walnut, [x,1.4,-4.87], [3.55,2.6,0.12])
            for y: Float in [1.16,1.68,2.2] {
                let shelfCenter = V(x,y,-4.65)
                block(.shelf, shelfCenter, ShelfContacts.size)
                var parcels: [AxisAlignedDiffuseBlocker] = []
                block(.lamp, [x,y-0.036,-4.47], [3.36,0.016,0.028])
                for i in -2...2 {
                    parcelIndex += 1
                    let h = Float(4 + (parcelIndex * 7) % 5) * 0.042
                    let w = Float(5 + (parcelIndex * 3) % 7) * 0.036
                    let depth = Float(6 + parcelIndex % 3) * 0.042
                    let shift = Float((parcelIndex * 3) % 5 - 2) * 0.02
                    let center = V(x + Float(i)*0.56 + shift, y + 0.028 + h/2, -4.62)
                    let size = V(w,h,depth)
                    guard let parcel = AxisAlignedDiffuseBlocker(center: center, halfExtent: size * 0.5)
                    else { return nil }
                    parcels.append(parcel)
                    block(parcelIndex.isMultiple(of: 3) ? .clay : .pearl, center, size)
                }
                guard shelfContacts.append(center: shelfCenter, parcels: parcels) else { return nil }
            }
            if x == 0 { continue }
            block(.enamel, [x,0.52,-2.45], [3.6,0.98,0.83])
            block(.stone, [x,1.04,-2.45], [3.65,0.075,0.97])
            block(.walnut, [x,0.968,-1.97], [3.53,0.065,0.11])
            block(.brass, [x,1.03,-1.961], [3.58,0.017,0.018])
            block(.brass, [x,0.14,-2.02], [3.6,0.06,0.035])
            for i in -9...9 {
                block(i.isMultiple(of: 3) ? .walnut : .oak,
                      [x+Float(i)*0.18,0.58,-2], [0.145,0.78,0.065])
            }
        }
        // Small reusable linear-grain and aggregate studies, baked only at setup.
        var timber = [UInt8](), plaster = [UInt8](), kraft = [UInt8]()
        var random: UInt32 = 17
        for y in 0..<256 {
            for x in 0..<128 {
                random = random &* 1664525 &+ 1013904223
                let grain = Float(random >> 27)
                let ring = Float(x) * 0.75 + 2 * sin(Float(y)*0.035 + Float(x)*0.1)
                let wood = UInt8(197 + 19 * sin(ring) + grain)
                timber += [wood, wood, wood, 255]
                let mineral = UInt8(203 + grain + 12 * sin(Float(x + y)*0.6))
                plaster += [mineral, mineral, mineral, 255]
                let paper = UInt8(184 + grain)
                let tape = (56...71).contains(x) || (115...139).contains(y)
                let label = (79...116).contains(x) && (35...92).contains(y)
                let ink = label && ((49...65).contains(y) && (x * 17) % 11 < 5 || y == 78 || y == 83)
                if label {
                    let value: UInt8 = ink ? 42 : 245
                    kraft += [value, value, value, 255]
                } else if tape {
                    kraft += [120, 94, 67, 255]
                } else {
                    kraft += [paper, paper - 31, paper - 66, 255]
                }
            }
        }
        let woodMap = SceneMesh.BaseColor(width: 128, height: 256, rgba: timber)
        let wallMap = SceneMesh.BaseColor(width: 128, height: 256, rgba: plaster)
        let parcelMap = SceneMesh.BaseColor(width: 128, height: 256, rgba: kraft)
        var vertices: [SceneMesh.Vertex] = []
        var indices: [UInt16] = []
        var materials: [SceneMesh.Material] = []
        var ranges: [SceneMesh.Submesh] = []
        for finish in Finish.allCases {
            guard let boxes = parts[finish] else { continue }
            let start = indices.count
            for (index, box) in boxes.enumerated() {
                let (center, size) = box
                // This lab moves on one straight line. A flat face behind
                // both endpoint half-spaces is invisible for the entire walk.
                guard cube.vertices.count == 24 else { return nil }
                for first in stride(from: 0, to: 24, by: 4) {
                    let normal = cube.vertices[first].normal
                    let face = center + normal * size * 0.5
                    guard simd_dot(streetEye - face, normal) > 0 ||
                          simd_dot(insideEye - face, normal) > 0 else { continue }
                    guard vertices.count + 4 <= SceneMesh.vertexLimit else { return nil }
                    let offset = UInt16(vertices.count)
                    for corner in cube.vertices[first..<(first+4)] {
                        let uv = finish == .shelf ? ShelfContacts.uv(corner.uv, row: normal.y > 0 ? index : 9) : corner.uv
                        vertices.append(.init(position: center + corner.position * size * 0.5, normal: normal, uv: uv))
                    }
                    indices += [offset, offset+1, offset+2, offset, offset+2, offset+3]
                }
            }
            let handle = SceneMesh.MaterialHandle(rawValue: UInt16(finish.rawValue))
            let albedo: SceneMesh.BaseColor?
            switch finish {
            case .shelf:
                guard let atlas = shelfContacts.texture() else { return nil }
                albedo = atlas
            case .oak, .walnut: albedo = woodMap
            case .plaster, .stone: albedo = wallMap
            case .pearl, .clay: albedo = parcelMap
            default: albedo = nil
            }
            guard let factors = SceneMesh.MetallicRoughness(metallic: finish == .brass ? 0.9 : 0,
                    roughness: finish == .brass || finish == .enamel ? 0.32 : 0.76),
                  let dry = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0,255,255,0]),
                  let material = SceneMesh.Material(handle: handle, linearColor: colors[finish.rawValue], baseColor: albedo,
                    metallicRoughness: factors, metallicRoughnessMap: dry,
                    emissiveFactor: finish == .lamp ? [1,0.64,0.29] : .zero),
                  let range = SceneMesh.Submesh(indexRange: start..<indices.count, material: handle)
            else { return nil }
            materials.append(material)
            ranges.append(range)
        }
        return SceneMesh(vertices: vertices, indices: indices, materials: materials, submeshes: ranges)
    }

    // Nine fixed receiver strips and one unoccluded strip for vertical faces.
    // Four guard rows at each edge reduce mip bleed on this camera path.
    private struct ShelfContacts {
        static let size = SIMD3<Float>(3.54,0.055,0.48)
        private var rgba: [UInt8] = []

        static func uv(_ uv: SIMD2<Float>, row: Int) -> SIMD2<Float> {
            [uv.x, (Float(row * 48 + 4) + 40 * uv.y) / 480]
        }

        mutating func append(center: SIMD3<Float>, parcels: [AxisAlignedDiffuseBlocker]) -> Bool {
            guard parcels.count == 5, rgba.count < 9 * 48 * 256 * 4 else { return false }
            for row in 0..<48 {
                let v = min(1, max(0, (Float(row) - 3.5) / 40))
                for column in 0..<256 {
                    let u = (Float(column) + 0.5) / 256
                    let receiver = center + Self.size * SIMD3(u-0.5, 0.5, 0.5-v)
                    var blocked: Float = 0
                    for parcel in parcels {
                        guard let amount = parcel.occlusion(at: receiver, normal: [0,1,0]) else { return false }
                        // Angular coverage may overlap. Use the strongest single
                        // blocker as a lower bound rather than summing shadows.
                        blocked = max(blocked, amount)
                    }
                    let tone = UInt8(215 * pow(1 - blocked * 0.96, 1/2.2))
                    rgba += [tone, tone, tone, 255]
                }
            }
            return true
        }

        func texture() -> SceneMesh.BaseColor? {
            guard rgba.count == 9 * 48 * 256 * 4 else { return nil }
            return SceneMesh.BaseColor(width: 256, height: 480,
                rgba: rgba + Array(repeating: [215,215,215,255] as [UInt8], count: 48 * 256).flatMap { $0 })
        }
    }

    private static func pavement() -> SceneMesh? {
        // 64 texels per metre. The awning ends at z=-0.34. An irregular
        // transition beyond the drip line represents partial surface drainage.
        var color = [UInt8](), map = [UInt8](), normals = [UInt8]()
        color.reserveCapacity(1024 * 512 * 4)
        map.reserveCapacity(1024 * 512 * 4)
        normals.reserveCapacity(1024 * 512 * 4)
        var seed: UInt32 = 791
        for row in 0..<512 {
            let z = Float(row) / 64 - 2
            for column in 0..<1024 {
                let x = Float(column) / 64 - 8
                let stagger = column + 25 * ((row / 26) % 2)
                let slab = (stagger / 51 * 13 + row / 26 * 7) % 23
                let joint = row % 26 == 0 || stagger % 51 == 0
                seed = seed &* 1664525 &+ 1013904223
                let grain = Int(seed >> 27)
                let tone = Float(118 + slab + grain - (joint ? 60 : 0))
                let value = UInt8(tone * min(1, 0.4 + (z+2)*0.9))
                color += [value, value, value + 3, 255]
                let contour = sin(2*x + cos(4*z)) + sin(5*z + cos(3*x)) + 0.23*sin(13*x+7*z)
                let exposure = min(1, max(0, (z + 0.55) * 3))
                let retention = min(1, max(0.1, 0.6 + contour * 0.55 + Float(grain) / 210))
                let slopeX = stagger % 51 == 1 ? -28 : (stagger % 51 == 50 ? 28 : 0)
                let slopeY = row % 26 == 1 ? -28 : (row % 26 == 25 ? 28 : 0)
                normals += [UInt8(128 + slopeX + grain % 7 - 3), UInt8(128 + slopeY + grain / 4 - 4), 255, 255]
                map += [0, 255, 0, UInt8(255 * exposure * (joint ? 0.12 : retention))]
            }
        }
        let up: SIMD3<Float> = [0,1,0]
        guard let stone = SceneMesh.BaseColor(width: 1024, height: 512, rgba: color),
              let mask = SceneMesh.LinearTexture(width: 1024, height: 512, rgba: map),
              let bumps = SceneMesh.LinearTexture(width: 1024, height: 512, rgba: normals),
              let surface = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.83) else { return nil }
        let tangent: SIMD4<Float> = [1,0,0,-1]
        return SceneMesh(vertices: [
            .init(position: [-8,0,-2], normal: up, uv: [0,0], tangent: tangent),
            .init(position: [-8,0,6], normal: up, uv: [0,1], tangent: tangent),
            .init(position: [8,0,6], normal: up, uv: [1,1], tangent: tangent),
            .init(position: [8,0,-2], normal: up, uv: [1,0], tangent: tangent)
        ], indices: [0,1,2,0,2,3], linearColor: [1,1,1], baseColor: stone,
           metallicRoughness: surface, metallicRoughnessMap: mask, normalMap: bumps)
    }

    private static let lighting = makeLighting(panels: true)
    private static let pointLighting = makeLighting(panels: false)

    private static func makeLighting(panels: Bool) -> SceneLocalLightSet? {
        let sconce = SceneLightPanel(plane: .xy, halfSizeMeters: [0.065, 0.225])!
        let strip = SceneLightPanel(plane: .xz, halfSizeMeters: [1.35, 0.045])!
        let sconces = [-2.0, 2].enumerated().map { index, x in
            SceneLocalLight(identifier: .init(rawValue: UInt64(121 + index))!,
                position: WorldPosition(meters: [x,1.56,-1.745])!,
                linearColor: [1,0.52,0.18], intensity: 14, rangeMeters: 6,
                reflectionPanel: panels ? sconce : nil)!
        }
        let strips = [-4.0, 0, 4].enumerated().flatMap { index, x in
            [SceneLocalLight(identifier: .init(rawValue: UInt64(101 + index))!,
                position: WorldPosition(meters: [x,2.83,-1.1])!,
                linearColor: [1,0.58,0.26], intensity: 18, rangeMeters: 6,
                reflectionPanel: panels ? strip : nil)!,
             SceneLocalLight(identifier: .init(rawValue: UInt64(111 + index))!,
                position: WorldPosition(meters: [x,2.1,-3.55])!,
                linearColor: [1,0.56,0.23], intensity: 5, rangeMeters: 3)!]
        }
        return SceneLocalLightSet(strips + sconces)
    }

    static func snapshot(viewID: SceneRenderIdentifier, aspect: Float, frame: UInt64,
                         sky: SceneAtmosphere, masked: Bool, night: Bool, approach: Double,
                         rain: SceneRainVolume?, panels: Bool) -> RenderSceneSnapshot? {
        guard (0...1).contains(approach) else { return nil }
        let z = Double(streetEye.z) + Double(insideEye.z - streetEye.z) * approach
        let camera = SceneCameraPose(position: WorldPosition(meters: [0,Double(streetEye.y),z])!,
            orientation: SceneRenderOrientation(xyzw: [Float(sin(-0.065)),0,0,Float(cos(-0.065))])!)
        guard let lighting = panels ? Self.lighting : pointLighting, let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1.0472,
                aspectRatio: aspect, nearPlaneMeters: 0.1, farPlaneMeters: 100),
              let sun = SceneRenderDirectionalLight(directionTowardLight: [-0.6,0.8,0.35],
                linearColor: [0.7,0.83,1], intensity: night ? 0.24 : 2.5 - sky.wetness * 1.5),
              let view = SceneRenderView(identifier: viewID, previousCameraPose: camera,
                currentCameraPose: camera, projection: projection, worldOrigin: origin,
                maximumAxisOffsetMeters: 128, directionalLight: sun),
              let atmosphere = SceneAtmosphere(linearHazeColor: sky.linearHazeColor * (night ? 0.1 : 1),
                extinctionPerMeter: sky.extinctionPerMeter * 0.23, wetness: sky.wetness,
                reflectsWetSurfaces: sky.reflectsWetSurfaces, usesHazeBackground: true,
                usesWetnessMask: masked),
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 2,
                maximumLogicalBytes: 65536),
              let pose = SceneRenderPose(position: origin, orientation: .identity) else { return nil }
        let instances = [building, ground].map {
            SceneRenderInstance(identifier: $0, entityIdentifier: $0, meshIdentifier: $0,
                                previousPose: pose, currentPose: pose)
        }
        return RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1, views: [view],
            instances: instances, budget: budget, localLights: lighting, atmospheres: [viewID: atmosphere], rain: rain)
    }
}
