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
    private static let fittings = SceneRenderIdentifier(rawValue: 22)!
    private static let ground = SceneRenderIdentifier(rawValue: 21)!

    static let leaves = SceneRenderIdentifier(rawValue: 43)!
    static let panes = SceneRenderIdentifier(rawValue: 42)!

    // The raster fixture and its opt-in sunlight blockers must agree at the
    // rear wall and at the step from the ceiling to the lower canopy.
    private struct Slab {
        let center, size: SIMD3<Float>
        var blocker: SceneSunBlocker? {
            let half = size * 0.5
            guard let low = WorldPosition(meters: SIMD3<Double>(center - half)),
                  let high = WorldPosition(meters: SIMD3<Double>(center + half)) else { return nil }
            return SceneSunBlocker(minimum: low, maximum: high)
        }
    }

    private static let ceiling = Slab(center: [0, 3.05, -3.5], size: [16, 0.14, 3])
    private static let canopy = Slab(center: [0, 2.93, -1.32], size: [16, 0.12, 1.9])
    static let roofBlockers: [SceneSunBlocker]? = {
        guard let back = ceiling.blocker, let front = canopy.blocker else { return nil }
        return [back, front]
    }()

    static func meshes(complete: Bool = false, detailed: Bool = false, planters: Bool = false) throws -> [SceneRenderMesh] {
        guard !detailed || complete, let cube = SnapshotLabScene.makeBox(),
              let facade = facade(cube, complete: complete, detailed: detailed, planters: planters),
              let pavement = pavement(detailed: detailed) else { throw SnapshotLabSceneError.invalidFixture }
        var meshes = facade + [SceneRenderMesh(identifier: ground, mesh: pavement)]
        if detailed {
            guard let windows = windowGlass(), let foliage = plants() else { throw SnapshotLabSceneError.invalidFixture }
            meshes += [.init(identifier: panes, mesh: windows), .init(identifier: leaves, mesh: foliage)]
        }
        return meshes
    }

    private static func facade(_ cube: SceneMesh, complete: Bool, detailed: Bool, planters: Bool) -> [SceneRenderMesh]? {
        typealias V = SIMD3<Float>
        enum Finish: Int, CaseIterable {
            case plaster, enamel, frame, oak, walnut, brass, pearl, lamp, stone, clay, shelf, backing
        }
        let colors: [V] = [[0.56,0.47,0.36], [0.025,0.12,0.11], [0.025,0.032,0.036],
                           [0.45,0.20,0.072], [0.16,0.058,0.02], [0.77,0.46,0.16],
                           [0.78,0.73,0.62], [0.22,0.15,0.08], [0.15,0.16,0.17], [0.39,0.095,0.045],
                           [0.45,0.20,0.072], [0.31,0.115,0.04]]
        var parts: [Finish: [(V,V)]] = [:]
        func block(_ finish: Finish, _ center: V, _ size: V) {
            parts[finish, default: []].append((center, size))
        }
        block(.plaster, [0,2,-5.1], [16,4,0.2])
        for x: Float in [-5.95, 5.95] {
            block(.walnut, [x,1.55,-3.55], [0.15,3,2.85])
        }
        block(.stone, [0,0.045,-3.5], [16,0.09,3])
        block(.walnut, ceiling.center, ceiling.size)
        block(.enamel, [0,3.65,-2.1], [16,1.45,0.28])
        // Inset bays and raised molding on the fascia above the canopy.
        for bay in -3...3 {
            let axis = Float(bay) * 1.55
            block(.frame, [axis,3.64,-1.943], [1.46,0.96,0.042])
            block(.enamel, [axis,3.64,-1.913], [1.40,0.90,0.028])
            block(.brass, [axis,3.22,-1.894], [1.32,0.015,0.014])
        }
        block(.brass, [0,3.08,-1.95], [16,0.025,0.04])
        block(.frame, canopy.center, canopy.size)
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
        // Continuous recessed entry trim, with a low kick plate and door stops.
        for sign: Float in [-1,1] {
            block(.frame, [sign*1.76,1.43,-2.05], [0.095,1.82,0.15])
            block(.brass, [sign*1.70,1.43,-1.96], [0.025,1.82,0.035])
            block(.stone, [sign*1.70,0.305,-2.05], [0.18,0.43,0.22])
        }
        block(.brass, [0,0.086,-1.987], [3.35,0.015,0.045])
        var backingBoxes: [[(V,V)]] = []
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
            backingBoxes.append([])
            block(.backing, [x,1.4,-4.87], [3.55,2.6,0.12])
            for y: Float in [1.16,1.68,2.2] {
                let shelfCenter = V(x,y,-4.65)
                block(.shelf, shelfCenter, ShelfContacts.size)
                var parcels: [AxisAlignedDiffuseBlocker] = []
                block(.lamp, [x,y-0.036,-4.47], [3.36,0.016,0.028])
                for i in -2...2 {
                    parcelIndex += 1
                    let h = Float(3 + (parcelIndex * 7 + parcelIndex / 3) % 8) * 0.039
                    let w = Float(4 + (parcelIndex * 3) % 8) * 0.037
                    let depth = Float(6 + parcelIndex % 3) * 0.042
                    let shift = Float((parcelIndex * 3 + parcelIndex / 5) % 5 - 2) * 0.032
                    let center = V(x + Float(i)*0.56 + shift, y + 0.028 + h/2, -4.62)
                    let size = V(w,h,depth)
                    guard let parcel = AxisAlignedDiffuseBlocker(center: center, halfExtent: size * 0.5)
                    else { return nil }
                    backingBoxes[backingBoxes.count-1].append((center - V(x,0,0), size))
                    parcels.append(parcel)
                    block(parcelIndex.isMultiple(of: 3) ? .clay : .pearl, center, size)
                }
                guard complete || shelfContacts.append(center: shelfCenter, parcels: parcels) else { return nil }
            }
            if x == 0 {
                // Recessed cabinet fronts and inset brass pulls below the pickup shelves.
                block(.frame, [0,0.60,-4.695], [3.54,0.98,0.23])
                block(.walnut, [0,1.10,-4.59], [3.54,0.065,0.34])
                for door in 0..<6 {
                    let axis = Float(door) * 0.58 - 1.45
                    block(.walnut, [axis,0.625,-4.565], [0.563,0.85,0.05])
                    block(.oak, [axis,0.625,-4.535], [0.48,0.76,0.018])
                    let handle = axis + (door.isMultiple(of: 2) ? 0.185 : -0.185)
                    block(.frame, [handle,0.85,-4.506], [0.043,0.14,0.045])
                    block(.brass, [handle,0.85,-4.474], [0.022,0.16,0.028])
                }
                continue
            }
            // A narrow service hatch to the left, broad display panes to the right.
            let divider: Float = x < 0 ? 0.84 : -0.32
            block(.frame, [x+divider,1.70,-2.04], [0.065,1.28,0.092])
            block(.brass, [x+divider,1.70,-1.99], [0.016,1.28,0.012])
            if x < 0 {
                block(.frame, [x+1.28,1.67,-2.04], [0.88,0.055,0.1])
                block(.oak, [x+1.27,1.12,-1.91], [0.9,0.072,0.43])
            } else {
                block(.enamel, [x+0.66,1.30,-1.99], [1.12,0.31,0.048])
                for i in -2...2 {
                    block(.brass, [x+0.66+Float(i)*0.16,1.30,-1.958], [0.045,0.18-Float(abs(i))*0.05,0.02])
                }
            }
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
        if detailed {
            // Return walls close the street corners. A row of recessed evening
            // windows across the street appears only in secondary rays.
            for sign: Float in [-1,1] {
                block(.plaster, [sign*7.12,1.45,-2.23], [1.94,2.9,0.38])
                block(.stone, [sign*7.12,0.27,-2], [1.94,0.54,0.12])
                block(.walnut, [sign*7.12,0.57,-1.97], [1.94,0.05,0.1])
                block(.frame, [sign*6.38,1.72,-2.01], [0.075,2.25,0.08])
                block(.plaster, [sign*10,3.1,8.1], [19.95,6.2,0.22])
                for bay in 0..<5 {
                    let x = sign * (4.0 + Float(bay)*3.35)
                    block(.frame, [x,2,7.94], [2.45,3.8,0.13])
                    block(.stone, [x,0.76,7.82], [2.55,0.10,0.25])
                    let width: Float = bay.isMultiple(of: 2) ? 2.15 : 0.62
                    block(.lamp, [x,2.48,7.845], [width,1.18,0.05])
                }
            }
        }
        if detailed || planters {
            for x in planterAxes {
                block(.stone, [x,0.17,-1.57], [0.78,0.34,0.45])
                block(.frame, [x,0.35,-1.57], [0.82,0.04,0.49])
                block(.walnut, [x,0.37,-1.57], [0.73,0.015,0.4])
            }
        }
        // Bake correlated variation at setup. Reuse the same bounded lattice at
        // different scales instead of repeating a diagonal or sinusoidal print.
        var timber = [UInt8](), plaster = [UInt8](), kraft = [UInt8]()
        var random: UInt32 = 17
        let lattice = (0..<128*256).map { _ -> Float in
            random = random &* 1664525 &+ 1013904223
            return Float(random >> 16) / 32768 - 1
        }
        func noise(_ u: Float, _ v: Float) -> Float {
            let x = Int(floor(u)), y = Int(floor(v))
            func sample(_ i: Int, _ j: Int) -> Float { lattice[(j & 255) * 128 + (i & 127)] }
            let a = u - Float(x), b = v - Float(y)
            let s = a*a*(3-2*a), t = b*b*(3-2*b)
            let low = sample(x,y)*(1-s) + sample(x+1,y)*s
            let high = sample(x,y+1)*(1-s) + sample(x+1,y+1)*s
            return low*(1-t) + high*t
        }
        func byte(_ value: Float) -> UInt8 { UInt8(clamping: Int(value.rounded())) }
        // The varnish follows the grain. Worn edges and open pores scatter
        // more light. Alpha remains zero so rain never wets sheltered fittings.
        var varnish = [UInt8](), wrapping = [UInt8]()
        for y in 0..<384 {
            for x in 0..<256 {
                let u = Float(x), v = Float(y)
                let grain = lattice[(y*256+x) % lattice.count]
                let clouds = noise(u/62, v/71)
                let flecks = noise(u/8, v/7)
                let edge = min(x,255-x,y,383-y)
                let wear: Float = edge < 3 ? 18 + 6*flecks : 0
                let fiber = u + 10*clouds + 2.8*noise(u/22, v/40)
                let band = noise(fiber/16, v/156)
                let pore = max(0, noise(fiber/3, v/31))
                let ring = sin(fiber*0.82 + band*4) * (6 + 4*flecks)
                var wood = 207 + 20*band - 45*pore*pore + 6*grain + wear + ring
                if detailed {
                    let knot = simd_length(SIMD2((u-89)/11, (v-123)/28))
                    let veins = noise(fiber/5, v/175)
                    wood += 24*veins - max(0, 1-knot/3) * (42 + 20*sin(12*knot))
                }
                timber += [byte(wood), byte(wood+5*band), byte(wood+9*band), 255]
                let roughness = 140 + 54*pore + 16*flecks + wear + 8*grain
                varnish += [0,byte(roughness),0,0]
            }
        }
        for y in 0..<256 {
            for x in 0..<256 {
                let u = Float(x)/2, v = Float(y)
                let grain = lattice[(y*256+x) % lattice.count]
                let clouds = noise(u/31, v/47)
                let flecks = noise(u/4, v/5)
                let edge = min(x,255-x,y,255-y)
                let wear: Float = edge < 3 ? 12 + 6*flecks : 0
                if x.isMultiple(of: 2) {
                    let pits = max(0, -flecks - 0.43)
                    let mineral = byte(216 + 16*clouds + 10*grain - 85*pits*pits + wear)
                    plaster += [mineral, mineral, mineral, 255]
                }
                // Original abstract routing marks, with no address or encoded data.
                let row = y + (x-190)/21
                if (137...239).contains(x) && (28...104).contains(row) {
                    let bar = (144...231).contains(x) && (35...56).contains(row)
                    let rule = (144...231).contains(x) && (62...63).contains(row)
                    let stamp = (210...231).contains(x) && (71...94).contains(row)
                    let line = (145...202).contains(x) && (70...95).contains(row)
                    let ink = (bar && lattice[x/2] > 0) || rule ||
                        (stamp && (x < 214 || row > 90 || lattice[x/4 + (row/4)*128] > 0)) ||
                        (line && row%7 < 3 && lattice[x/5 + (row/7)*128] > -0.6)
                    let value: UInt8 = ink ? 35 : byte(245 + 5*grain)
                    kraft += [value, value, value, 255]
                    wrapping += [0,220,0,0]
                } else {
                    let paper = 199 + 10*clouds + 13*grain + 5*flecks + wear
                    let seam = abs(u - 54 + 0.7*clouds)
                    let tape = seam <= 10
                    let shade: Float = seam < 0.8 ? 79 : (tape ? 26 : 0)
                    let tone = paper - shade
                    kraft += [byte(tone), byte(tone-33), byte(tone-68), 255]
                    let wrinkle = noise(u/1.7, v/17)
                    let roughness = tape ? 95 + 32*wrinkle : 241 + 11*grain
                    wrapping += [0,byte(roughness),0,0]
                }
            }
        }
        // Bake each rear panel from its own measured shelf and carton extents.
        // Approximate short-range contact only, with a soft 8 cm penumbra.
        var backing = [UInt8]()
        for boxes in backingBoxes {
            for row in 0..<192 {
                let y = 0.10 + (Float(row)+0.5) * 2.6 / 192
                for col in 0..<256 {
                    let x = ((Float(col)+0.5) / 256 - 0.5) * 3.55
                    var distance: Float = 0.08
                    for shelf: Float in [1.16,1.68,2.2] {
                        distance = min(distance, max(0, abs(y-shelf)-0.0275))
                    }
                    for (center,size) in boxes {
                        let dx = max(0,abs(x-center.x)-size.x/2)
                        let dy = max(0,abs(y-center.y)-size.y/2)
                        // The backing front is at -4.81 m. A gap weakens contact.
                        let dz = max(0, center.z - size.z/2 + 4.81)
                        distance = min(distance, sqrt(dx*dx+dy*dy+dz*dz))
                    }
                    let shade = 1 - 0.64 * pow(1-distance/0.08,2)
                    let seam = (col % 32 == 0) ? Float(0.63) : 1
                    let tone = byte(Float(timber[(row*2*256+col)*4]) * shade * seam)
                    backing += [tone,tone,tone,255]
                }
            }
        }
        // One 16 × 3 m terrazzo floor, sampled at 64 texels per metre.
        // Reserve the lower band of this atlas for the smaller stone fittings.
        var terrazzo = [UInt8]()
        for row in 0..<256 {
            for col in 0..<1024 {
                let u = Float(col), v = Float(row)
                let fleck = lattice[(row*128 + col) % lattice.count]
                var value = 193 + 11 * noise(u/26, v/16) + 15 * fleck
                if row < 192 {
                    let joint = (col+16)%48 == 0 || row%48 == 0
                    let edge = min(row,191-row)
                    let block = noise(Float((col+16)/48), Float(row/48))
                    value += block * 23 + (fleck > 0.82 ? 25 : 0)
                    if joint { value *= 0.50 }
                    if (7...10).contains(edge) { value *= 0.36 }
                    if edge == 5 || edge == 12 { value *= 1.18 }
                    // Darken next to the plinth at the back of the room.
                    value *= 0.50 + 0.50 * min(1, max(0, (191-v-23)/18))
                }
                terrazzo += [byte(value),byte(value*0.96),byte(value*0.88),255]
            }
        }
        guard let woodMap = SceneMesh.BaseColor(width: 256, height: 384, rgba: timber),
              let woodFinish = SceneMesh.LinearTexture(width: 256, height: 384, rgba: varnish),
              let parcelMap = SceneMesh.BaseColor(width: 256, height: 256, rgba: kraft),
              let parcelFinish = SceneMesh.LinearTexture(width: 256, height: 256, rgba: wrapping),
              let dry = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0,255,255,0]) else { return nil }
        let wallMap = SceneMesh.BaseColor(width: 128, height: 256, rgba: plaster)
        // Partition by finish so each material still has a single draw.
        func assemble(_ finishes: [Finish]) -> SceneMesh? {
            var vertices: [SceneMesh.Vertex] = []
            var indices: [UInt16] = []
            var materials: [SceneMesh.Material] = []
            var ranges: [SceneMesh.Submesh] = []
            for finish in finishes {
                guard let boxes = parts[finish] else { continue }
                let start = indices.count
                for (index, box) in boxes.enumerated() {
                    let (center, size) = box
                    // The pickup shelves face +Z throughout the approach. Round
                    // their exposed rims without growing the contact boxes.
                    let radius: Float
                    switch finish {
                    case .pearl, .clay: radius = 0.009
                    case .shelf: radius = 0.008
                    case .oak, .walnut, .brass:
                        let board = detailed && size.x == 0.145 && size.y == 0.78
                        radius = board ? 0.005 : center.z < -4 ? min(0.010, min(size.x, size.y, size.z) * 0.25) : 0
                    default: radius = 0
                    }
                    // This lab moves on one straight line. A flat face behind
                    // both endpoint half-spaces is invisible for the entire walk.
                    guard cube.vertices.count == 24 else { return nil }
                    for first in stride(from: 0, to: 24, by: 4) {
                        let normal = cube.vertices[first].normal
                        let face = center + normal * size * 0.5
                        guard complete || simd_dot(streetEye - face, normal) > 0 ||
                              simd_dot(insideEye - face, normal) > 0 else { continue }
                        let rounded = normal.z == 1 && radius > 0
                        guard vertices.count + (rounded ? 20 : 4) <= SceneMesh.vertexLimit else { return nil }
                        let offset = UInt16(vertices.count)
                        func mapped(_ source: SIMD2<Float>) -> SIMD2<Float> {
                            var uv = source
                            if finish == .shelf { uv = ShelfContacts.uv(uv, row: normal.y > 0 ? index : 9) }
                            if finish == .stone {
                                if index == 0 && normal.y > 0 { uv.y *= 0.75 }
                                else { uv = uv * SIMD2<Float>(0.10,0.20) + SIMD2<Float>(0,0.78) }
                            }
                            if finish == .backing { uv.y = (Float(index) + 0.01 + 0.98*uv.y) / 3 }
                            // Cut boards from different regions of the same stock.
                            // The color and roughness maps share the resulting coordinates.
                            if finish == .oak || finish == .walnut {
                                let width = min(1, max(0.25, size.x / 0.68))
                                let height = min(1, max(0.25, size.y / 0.92))
                                if index.isMultiple(of: 2) { uv.y = 1 - uv.y }
                                uv.x = uv.x * width + (1 - width) * Float(index*7 % 17) / 16
                                uv.y = uv.y * height + (1 - height) * Float(index*5 % 13) / 12
                                uv = simd_clamp(uv, .zero, .one)
                            }
                            if finish == .pearl || finish == .clay {
                                if index.isMultiple(of: 3) { uv = 1 - uv }
                                if index % 5 == 1 { uv.x = 0.10 + 0.88 * uv.x }
                                if index % 5 == 2 { uv.y = 0.45 + 0.55 * uv.y }
                                // Tape continues over the top. Labels belong on one face only.
                                if normal.z != 1 { uv.y = 0.48 + 0.5 * uv.y }
                                if normal.x != 0 { uv.x *= 0.30 }
                            }
                            return uv
                        }
                        let half = size * 0.5
                        for corner in cube.vertices[first..<(first+4)] {
                            var extent = half
                            if rounded { extent -= V(radius, radius, 0) }
                            else if corner.position.z > 0 { extent.z -= radius }
                            let local = corner.position * extent
                            let uv = rounded ? SIMD2(local.x / size.x + 0.5, local.y / size.y + 0.5) : corner.uv
                            vertices.append(.init(position: center + local, normal: normal, uv: mapped(uv)))
                        }
                        indices += [offset, offset+1, offset+2, offset, offset+2, offset+3]
                        guard rounded else { continue }
                        // Two segments per edge meet at the box mitres. Each strip
                        // shares its inner edge with the front and ends tangent
                        // to the shortened flank at the original box extent.
                        for edge in 0..<4 {
                            let next = (edge + 1) % 4
                            let a = cube.vertices[first + edge].position
                            let b = cube.vertices[first + next].position
                            let outward = V(a.x + b.x, a.y + b.y, 0) * 0.5
                            var left = offset + UInt16(edge), right = offset + UInt16(next)
                            for step in 1...2 {
                                let diagonal = Float(0.5).squareRoot()
                                let inset = step == 1 ? radius * (1 - diagonal) : 0
                                let depth = step == 1 ? inset : radius
                                let direction = step == 1 ? (normal + outward) * diagonal : outward
                                let start = UInt16(vertices.count)
                                for corner in [a, b] {
                                    let local = corner * (half - V(inset, inset, depth))
                                    let uv = SIMD2(local.x / size.x + 0.5, local.y / size.y + 0.5)
                                    vertices.append(.init(position: center + local, normal: direction, uv: mapped(uv)))
                                }
                                indices += [left, start, start+1, left, start+1, right]
                                left = start
                                right = start + 1
                            }
                        }
                    }
                }
                let handle = SceneMesh.MaterialHandle(rawValue: UInt16(finish.rawValue))
                let albedo: SceneMesh.BaseColor?
                switch finish {
                case .backing:
                    guard let map = SceneMesh.BaseColor(width: 256, height: 576, rgba: backing) else { return nil }
                    albedo = map
                case .shelf:
                    // In the traced scene the parcels already occlude the shelf.
                    guard let atlas = complete
                        ? SceneMesh.BaseColor(width: 1, height: 1, rgba: [215,215,215,255])
                        : shelfContacts.texture() else { return nil }
                    albedo = atlas
                case .oak, .walnut: albedo = woodMap
                case .enamel, .plaster: albedo = wallMap
                case .stone:
                    guard let map = SceneMesh.BaseColor(width: 1024, height: 256, rgba: terrazzo) else { return nil }
                    albedo = map
                case .pearl, .clay: albedo = parcelMap
                default: albedo = nil
                }
                let surface: SceneMesh.LinearTexture
                switch finish {
                case .oak, .walnut: surface = woodFinish
                case .pearl, .clay: surface = parcelFinish
                default: surface = dry
                }
                guard let factors = SceneMesh.MetallicRoughness(metallic: finish == .brass ? 0.9 : 0,
                        roughness: finish == .brass || finish == .enamel ? 0.32 : 0.76),
                      let material = SceneMesh.Material(handle: handle, linearColor: colors[finish.rawValue], baseColor: albedo,
                        metallicRoughness: factors, metallicRoughnessMap: surface,
                        emissiveFactor: finish == .lamp ? [1,0.64,0.29] : .zero),
                      let range = SceneMesh.Submesh(indexRange: start..<indices.count, material: handle)
                else { return nil }
                materials.append(material)
                ranges.append(range)
            }
            return SceneMesh(vertices: vertices, indices: indices, materials: materials, submeshes: ranges)
        }
        // Secondary rays can see faces hidden from both camera endpoints.
        if complete {
            var meshes = [SceneRenderMesh]()
            for finish in Finish.allCases {
                guard let mesh = assemble([finish]),
                      let id = SceneRenderIdentifier(rawValue: UInt64(30 + finish.rawValue)) else { return nil }
                meshes.append(.init(identifier: id, mesh: mesh))
            }
            return meshes
        }
        let trim: [Finish] = [.frame, .brass, .lamp]
        guard let shell = assemble(Finish.allCases.filter { !trim.contains($0) }),
              let fittings = assemble(trim) else { return nil }
        return [.init(identifier: building, mesh: shell), .init(identifier: Self.fittings, mesh: fittings)]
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

    private static func pavement(detailed: Bool) -> SceneMesh? {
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
                if detailed {
                    // Mineral banding, isolated aggregate, and moisture in the
                    // recessed joints break up the machine-cut slab pattern.
                    let ridge = sin(17*z + 3*sin(4*x+z) + 0.14*Float(grain))
                    let mineral = 5*ridge + 4*sin(7*x-z + 3*ridge)
                    let pit: Float = grain < 2 ? 11 : 0
                    let edge: Float = min(row%26,26-row%26,stagger%51,51-stagger%51) <= 1 ? 14 : 0
                    let ash = Int((tone + (15.5-Float(grain))*0.64 + mineral - pit - edge) * min(1, 0.4 + (z+2)*0.9))
                    let warmth = (slab - 11) / 2
                    color += [UInt8(clamping: ash + warmth), UInt8(clamping: ash),
                              UInt8(clamping: ash + 3 - warmth), 255]
                } else {
                    let value = UInt8(tone * min(1, 0.4 + (z+2)*0.9))
                    color += [value, value, value + 3, 255]
                }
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
        // Concealed warm shelf lighting. Keep each pool local to its own bay.
        var taskLights = [SceneLocalLight]()
        for x: Double in [-4,0,4] {
            for y: Double in [1.60,2.12,2.74] {
                let id = SceneRenderIdentifier(rawValue: UInt64(131 + taskLights.count))!
                let cone = SceneSpotCone(direction: [0,-0.78,-0.63], innerCosine: 0.80, outerCosine: 0.18)!
                taskLights.append(SceneLocalLight(identifier: id, position: WorldPosition(meters: [x,y,-4.16])!,
                    linearColor: [1,0.68,0.36], intensity: 2.7, rangeMeters: 1.52, spotCone: cone)!)
            }
        }
        return SceneLocalLightSet(strips + sconces + taskLights)
    }

    // Coarse diffuse surfaces coincident with the facade, counters and back wall.
    private static let bouncePanels: [SceneBouncePanel] = {
        var panels: [SceneBouncePanel] = []
        func add(_ center: SIMD3<Double>, _ half: SIMD2<Float>, _ color: SIMD3<Float>) {
            panels.append(SceneBouncePanel(center: WorldPosition(meters: center)!,
                                            halfSizeMeters: half, albedo: color)!)
        }
        for x: Double in [-4,0,4] {
            add([x,1.4,-4.81], [1.775,1.3], [0.28,0.105,0.04])
            if x != 0 { add([x,0.58,-1.9675], [1.75,0.39], [0.34,0.14,0.045]) }
        }
        for x: Double in [-2,2] {
            for y: Double in [1.04,2.12] {
                add([x,y,-1.86], [0.21,0.51], [0.48,0.40,0.31])
            }
        }
        return panels
    }()

    static func snapshot(viewID: SceneRenderIdentifier, aspect: Float, frame: UInt64,
                         sky: SceneAtmosphere, masked: Bool, night: Bool, approach: Double,
                         rain: SceneRainVolume?, panels: Bool, glazed: Bool, bounce: Bool,
                         meshIDs: [SceneRenderIdentifier]? = nil,
                         poses: [SceneRenderIdentifier: SceneRenderPose] = [:],
                         foliageBlend: Float = 0, trackingCamera: SceneCameraPose? = nil, actor: SceneRenderInstance? = nil) -> RenderSceneSnapshot? {
        guard (0...1).contains(approach) else { return nil }
        let z = Double(streetEye.z) + Double(insideEye.z - streetEye.z) * approach
        let camera = trackingCamera ?? SceneCameraPose(position: WorldPosition(meters: [0,Double(streetEye.y),z])!,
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
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: (meshIDs?.count ?? 3) + (actor == nil ? 0 : 1),
                maximumLogicalBytes: 65536),
              let pose = SceneRenderPose(position: origin, orientation: .identity) else { return nil }
        var instances = (meshIDs ?? [building, fittings, ground]).map {
            SceneRenderInstance(identifier: $0, entityIdentifier: $0, meshIdentifier: $0,
                                previousPose: poses[$0] ?? pose, currentPose: poses[$0] ?? pose)
        }
        if foliageBlend != 0 {
            guard let index = instances.firstIndex(where: { $0.meshIdentifier == leaves }),
                  let bent = instances[index].blendingVertices(by: foliageBlend) else { return nil }
            instances[index] = bent
        }
        if let actor { instances.append(actor) }
        guard let sheet = SceneGlazing(minimum: WorldPosition(meters: [-5.80,1.07,-2.04])!,
            maximum: WorldPosition(meters: [5.80,2.34,-2.04])!, openingFraction: 2.20/5.80,
            absorption: 0.085, upper: night ? [0.13,0.23,0.39] : [0.63,0.76,0.94],
            lower: [0.035,0.032,0.028]) else { return nil }
        return RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1, views: [view],
            instances: instances, budget: budget, localLights: lighting, atmospheres: [viewID: atmosphere], rain: rain, glazing: glazed ? sheet : nil,
            bouncePanels: bounce ? bouncePanels : [])
    }
}

extension WeatherStorefront {
    private static let planterAxes: [Float] = [-2.64, 4.96]

    // Each glazed bay has a slight rake and two leaves meeting at its existing
    // mullion. Keep the opening clear and the sill edge inside its rebate.
    private static func windowGlass() -> SceneMesh? {
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        for x: Float in [-4,4] {
            let divider = x < 0 ? x + 0.84 : x - 0.32
            for (left, right) in [(x-1.79,divider), (divider,x+1.79)] {
                let offset = UInt16(vertices.count)
                let normal = simd_normalize(SIMD3<Float>(0,0.032,1.24))
                for point in [SIMD3<Float>(left,1.07,-2.024), [right,1.07,-2.024],
                              [right,2.31,-2.056], [left,2.31,-2.056]] {
                    vertices.append(.init(position: point, normal: normal))
                }
                indices += [offset,offset+1,offset+2,offset,offset+2,offset+3]
            }
        }
        return SceneMesh(vertices: vertices, indices: indices, linearColor: [0.82,0.92,0.95],
                         metallicRoughness: .init(metallic: 0, roughness: 0.09))
    }

    // Four triangles per blade. The bent tips and raised midribs catch
    // different parts of the canopy light without cutout textures.
    static func plants(windTarget: Bool = false) -> SceneMesh? {
        typealias V = SIMD3<Float>
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        for x in planterAxes {
            for i in 0..<24 {
                let angle = Float(i)*2.39996 + x
                let reach = Float(i*7 % 13)/12
                let root = V(x + Float(i%3-1)*0.22,0.37,-1.57)
                let radial = V(cos(angle),0,sin(angle))
                let width = V(-radial.z,0,radial.x) * 0.038
                let height: Float = 0.46 - reach*0.21
                let bend = root + radial*(0.045 + reach*0.072) + V(0,height*0.62,0)
                let spine = bend - radial*0.014
                let tip = root + radial*(0.084 + reach*0.185) + V(0,height,0)
                // A taller blade is more compliant. Rotate about the planted
                // base so the endpoint preserves lengths and the crease.
                let tilt = simd_quatf(angle: -0.12 + reach * 0.04, axis: [0,0,1])
                func posed(_ point: V) -> V {
                    windTarget ? root + tilt.act(point - root) : point
                }
                for side: Float in [-1,1] {
                    let rim = bend + width*side
                    for point in [root,tip] {
                        let normal = simd_normalize(simd_cross(posed(spine)-posed(point), posed(rim)-posed(point)))
                        for v in [posed(point),posed(spine),posed(rim)] {
                            indices.append(UInt16(vertices.count))
                            vertices.append(.init(position: v, normal: normal))
                        }
                    }
                }
            }
        }
        return SceneMesh(vertices: vertices, indices: indices, linearColor: [0.09,0.23,0.052],
                         metallicRoughness: .init(metallic: 0, roughness: 0.54))
    }
}
