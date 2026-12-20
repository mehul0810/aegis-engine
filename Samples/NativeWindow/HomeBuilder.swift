import AegisCore
import AegisMetal
import Foundation
import simd

typealias HomePoint = SIMD3<Float>

enum HomeFinish: UInt16, CaseIterable {
    case daylight, lawn, brick, paving, plaster, limestone, concrete, oak, walnut, charcoal, brass, linen, cream, rust, teal
    case ceramic, marble, steel, light, soil, grass, leaf, sage, bark, water, tile, glass, skin, hair, denim, fern, reed, straw, aggregate, asphalt

    case moss, drive, paint, tire, windscreen, chrome, tailLamp, headlamp

    private var color: HomePoint {
        switch self {
        case .drive: [0.32,0.31,0.28]
        case .paint: [0.014,0.085,0.24]
        case .tire: [0.015,0.015,0.017]
        case .windscreen: [0.014,0.032,0.047]
        case .chrome: [0.72,0.75,0.8]
        case .tailLamp: [0.58,0.014,0.006]
        case .headlamp: [0.72,0.82,0.95]
        case .daylight,.aggregate,.moss: [1,1,1]
        case .brick: [0.47,0.148,0.064]
        case .plaster: [0.79,0.74,0.64]
        case .paving,.limestone: [0.66,0.54,0.39]
        case .asphalt: [0.108,0.101,0.096]
        case .concrete: [0.35,0.33,0.30]
        case .oak: [0.53,0.28,0.12]
        case .walnut: [0.19,0.076,0.034]
        case .charcoal: [0.036,0.04,0.042]
        case .brass: [0.83,0.48,0.17]
        case .linen: [0.55,0.46,0.35]
        case .cream: [0.85,0.79,0.66]
        case .rust: [0.48,0.12,0.048]
        case .teal: [0.025,0.19,0.17]
        case .ceramic: [0.88,0.84,0.78]
        case .marble: [0.75,0.73,0.68]
        case .steel: [0.54,0.57,0.61]
        case .light: [1,0.84,0.54]
        case .soil: [0.08,0.04,0.018]
        case .grass,.lawn: [0.13,0.23,0.043]
        case .fern: [0.047,0.105,0.018]
        case .reed: [0.118,0.205,0.028]
        case .straw: [0.29,0.33,0.083]
        case .leaf: [0.036,0.14,0.037]
        case .sage: [0.19,0.31,0.083]
        case .bark: [0.16,0.083,0.037]
        case .water: [0.012,0.32,0.37]
        case .tile: [0.07,0.31,0.32]
        case .glass: [0.23,0.41,0.44]
        case .skin: [0.54,0.256,0.141]
        case .hair: [0.034,0.016,0.012]
        case .denim: [0.034,0.069,0.135]
        }
    }

    // Original grain, mineral strata and fabric weave. Keep the sampler within the
    // mesh contract's normalized UV range, including the borders of each face.
    private func texture(_ contacts: [HomeSolid], singleTexel: Bool = false) -> SceneMesh.BaseColor? {
        guard [.drive,.asphalt,.lawn,.brick,.paving,.oak,.walnut,.marble,.concrete,.plaster,.limestone,.linen,.grass,.bark,.tile].contains(self)
        else { return nil }
        var bytes = [UInt8]()
        var seed: UInt32 = 891
        let roots: [(root: HomePoint, radius: Float)] = self == .lawn ? HomeBorder.bushes + HomeBorder.plants.map { ($0.root, $0.radius) } : []
        let width = singleTexel ? 1 : self == .asphalt ? 1024 : 256
        let rows = singleTexel ? 1 : self == .brick ? 1024 : 256
        for j in 0..<rows {
            for i in 0..<width {
                seed = seed &* 1664525 &+ 1013904223
                let x = Float(i), y = Float(j), noise = Float(seed >> 24)/255
                let band = y + 3*sin(0.064*x + 0.04*y) + 5*cos(0.021*x)
                var value: Float = 0.93 + noise * 0.07
                switch self {
                case .drive:
                    // Slab UVs in metres relative to the parked coupe. Soft chassis
                    // occlusion and four tighter contacts at the tire patches.
                    let dx = abs((x/255-0.5)*3.8)
                    let dz = abs(6.4-y/255*10)
                    let body = hypot(max(0,dx-0.68),max(0,dz-1.86))
                    let tire = hypot((dx-0.84)*8,(dz-1.34)*6)
                    value *= 1 - 0.64*exp(-body*body*6) - 0.29*exp(-tire*tire)
                    if i%51 == 0 || j%17 == 0 { value *= 0.65 }
                case .asphalt:
                    let edge = abs(y-127.5)
                    let tire = abs(abs(edge-63)-29)
                    let wear = 0.16*exp(-tire*tire*0.018)
                    let grit = 0.14*(noise-0.5) + 0.041*sin(x*0.29+band*0.04)
                    value = 0.93 + grit - wear - 0.27*exp((edge-128)*0.14)
                case .oak,.walnut,.bark:
                    let grain = x + 0.75*sin(y*0.037+x*0.068) + 0.22*cos(y*0.074)
                    value -= 0.12 * abs(sin(grain*0.71)) + 0.065*cos(grain*0.23)
                    if self == .walnut && i%32 == 0 { value *= 0.76 }
                case .brick:
                    // 1.7 x 7.08 m pier. A running bond with 236 x 83 mm courses.
                    let row = j/12
                    let u = i + (row%2)*18
                    let tint = Float((row*47+u/36*31)%13)*0.018
                    let fired = sin(x*0.13 + band*0.36) * cos(y*0.63)
                    value -= tint + noise*0.07 + 0.045*fired
                    // Water staining at the plinth of the projecting brick pier.
                    value *= 1 - 0.23*exp(-Float(min(j,rows-1-j))*0.045)*(0.7+0.3*cos(x*0.27))
                    if j%12 == 0 || u%36 == 0 { value *= 0.76 }
                case .plaster:
                    let floatMarks = sin(x*0.047+sin(y*0.1))*cos(y*0.06+x*0.013)
                    value -= 0.035 + 0.031*floatMarks + 0.009*cos(band*0.93)
                case .paving:
                    // Top-face UVs cover the entire ground floor, with +Z at v=0.
                    let px = (x/255-0.5)*16.2, pz = (0.5-y/255)*10.2
                    var nearest: Float = 1
                    for box in contacts {
                        let dx = max(0,box.low.x-px,px-box.high.x)
                        let dz = max(0,box.low.z-pz,pz-box.high.z)
                        nearest = min(nearest,dx*dx+dz*dz)
                    }
                    value *= 1-0.46*exp(-sqrt(nearest)*6)
                    if i%24 == 0 || j%38 == 0 { value *= 0.93 }
                case .limestone:
                    let vein = sin(0.12*band + 0.034*x + 0.34*sin(x*0.14))
                    value -= 0.087*exp(-abs(vein)*9) + 0.046*cos(band*0.11+x*0.018)
                    if noise < 0.037 { value *= 0.78 }
                case .marble:
                    value -= 0.22 * exp(-abs(sin(band*0.085+x*0.03))*12) + 0.035*cos(band*0.15)
                case .lawn:
                    // Match the top-face UV orientation. A soft root footprint follows
                    // each planting, including the offset between opposite beds.
                    let px = (x/255-0.5)*24, pz = 15-y/255*10
                    var shade: Float = 0
                    for bed in roots {
                        let dx = px-bed.root.x, dz = pz-bed.root.z
                        let d2 = (dx*dx+dz*dz)/(bed.radius*bed.radius)
                        shade = max(shade, max(0,1-d2)*max(0,1-d2))
                    }
                    let path = max(0,abs(px)-1.17,5.6-pz,pz-15)
                    value = 0.98 + 0.02*cos(x*0.35)*sin(y*0.27)
                    value *= (1-0.60*shade)*(1-0.18*exp(-path*6))
                case .grass: value -= 0.4 * noise
                case .linen: value -= (i+j)%2 == 0 ? 0.12 : 0
                case .tile: if i%16 == 0 || j%16 == 0 { value = 0.63 }
                default: break
                }
                let c = UInt8(clamping: Int(value*255))
                bytes += [c,c,c,255]
            }
        }
        return .init(width: width, height: rows, rgba: bytes)
    }

    // Sub-grid slopes for the eight authored pool phases. Each frequency completes
    // a whole number of cycles so the last-to-first transition has no extra jump.
    private func poolDetail(phase: Float) -> SceneMesh.LinearTexture? {
        let size = 192
        var bytes = [UInt8]()
        bytes.reserveCapacity(size*size*4)
        for j in 0..<size {
            for i in 0..<size {
                let x = 6 * (Float(i)+0.5)/Float(size)
                let v = 5 * (Float(j)+0.5)/Float(size)
                let a = 0.0018 * cos(18*x + 11*v + phase)
                let b = 0.0015 * cos(7*x - 24*v - phase)
                let c = 0.0008 * cos(36*x - 16*v + 2*phase)
                // Interference from the return wall, travelling against the main train.
                let reflected = 0.0011 * cos(18*(6-x) + 11*v + phase)
                let dx = 18*a + 7*b + 36*c - 18*reflected
                let dv = 11*a - 24*b - 16*c + 11*reflected
                bytes += [UInt8(clamping: Int((127.5-127.5*dx).rounded())),
                          UInt8(clamping: Int((127.5-127.5*dv).rounded())),255,255]
            }
        }
        return .init(width:size,height:size,rgba:bytes)
    }

    func material(sheltered: Bool, contacts: [HomeSolid], poolPhase: Float, singleTexel: Bool) throws -> SceneMesh.Material? {
        let handle = SceneMesh.MaterialHandle(rawValue: rawValue)
        switch self {
        case .moss: return try HomeSurface.moss.material(handle)
        case .daylight: return try HomeSurface.park.material(handle)
        case .lawn: return try HomeSurface.meadow.material(handle,contact:texture(contacts))
        case .aggregate: return try HomeSurface.aggregate.material(handle)
        default: break
        }
        let metal: Float = [.brass,.steel,.chrome].contains(self) ? 0.94 : self == .paint ? 0.48 : 0
        let roughness: Float = self == .skin ? 0.49 : [.water,.glass,.windscreen,.chrome].contains(self) ? 0.065 :
            [.paint,.tailLamp,.headlamp,.ceramic,.marble,.steel,.brass,.tile].contains(self) ? 0.24 : 0.76
        let albedo = texture(contacts, singleTexel: singleTexel)
        var roughMap = sheltered ? SceneMesh.LinearTexture(width: 1,height: 1,rgba: [255,255,255,0]) : nil
        var relief = self == .water ? poolDetail(phase: poolPhase) : nil
        if let albedo, [.brick,.walnut,.oak,.paving,.limestone,.plaster,.marble].contains(self) {
            // Correlate small surface grooves with the finish, retaining the shelter mask.
            let w = albedo.width, h = albedo.height
            func height(_ x: Int, _ y: Int) -> Int {
                Int(albedo.rgba[4 * (min(h-1,max(0,y))*w + min(w-1,max(0,x)))])
            }
            var normals = [UInt8](), factors = [UInt8]()
            normals.reserveCapacity(w*h*4)
            factors.reserveCapacity(w*h*4)
            for y in 0..<h {
                for x in 0..<w {
                    let dx = height(x-1,y)-height(x+1,y)
                    let dy = height(x,y-1)-height(x,y+1)
                    normals += [UInt8(clamping:128+dx/2),UInt8(clamping:128+dy/2),255,255]
                    factors += [255,UInt8(clamping: 350-height(x,y)/2),255,sheltered ? 0 : 255]
                }
            }
            relief = .init(width:w,height:h,rgba:normals)
            roughMap = .init(width:w,height:h,rgba:factors)
        }
        return SceneMesh.Material(handle: .init(rawValue: rawValue), linearColor: color,
            baseColor: albedo, metallicRoughness: .init(metallic: metal, roughness: roughness),
            metallicRoughnessMap: roughMap, normalMap: relief,
            emissiveFactor: self == .light ? [1,0.65,0.32] : .zero,
            clearcoatFactor: [.water,.paint,.windscreen,.headlamp,.tailLamp].contains(self) ? 1 : self == .walnut ? 0.24 : 0,
            clearcoatRoughnessFactor: self == .water ? 0.17 : self == .walnut ? 0.36 : 0.1)
    }
}

struct HomeSolid {
    let low, high: HomePoint
    func intersects(_ p: HomePoint, radius: Float = 0.23, height: Float = 1.78) -> Bool {
        p.y + height > low.y && p.y + 0.04 < high.y &&
        p.x > low.x-radius && p.x < high.x+radius && p.z > low.z-radius && p.z < high.z+radius
    }
}

@MainActor
struct HomeBuilder {
    var poolPhase: Float = 0
    private static let cube = SnapshotLabScene.makeBox()!
    private var faces = [HomeFinish: [SceneMesh.Vertex]]()
    private(set) var blockers = [SceneSunBlocker]()
    private(set) var cameraBlocks = [HomeSolid]()
    private(set) var solids = [HomeSolid]()

    mutating func daylightVault() {
        // Distant raster backdrop only. Traced rays use their own environment.
        func point(_ i: Int, _ j: Int) -> SceneMesh.Vertex {
            let u = Float(i)/48, v = Float(j)/10
            let azimuth = 6.22-u*2*Float.pi, altitude = v*(Float.pi/2+0.12)-0.12
            let radius: Float = j == 10 ? 0 : 74*cos(altitude)
            return .init(position:[radius*cos(azimuth),74*sin(altitude),radius*sin(azimuth)],
                         normal:[0,1,0],uv:[u,0.5-altitude/Float.pi])
        }
        for i in 0..<48 {
            for j in 0..<10 {
                let a = point(i,j), b = point(i+1,j), c = point(i,j+1), d = point(i+1,j+1)
                faces[.daylight,default:[]] += [a,c,b]
                if j < 9 { faces[.daylight,default:[]] += [b,c,d] }
            }
        }
    }

    mutating func box(_ finish: HomeFinish, _ center: HomePoint, _ size: HomePoint, solid: Bool = false, shade: Bool = false) {
        let block = HomeSolid(low: center-size*0.5,high: center+size*0.5)
        if solid { solids.append(block) }
        cameraBlocks.append(block)
        if shade {
            blockers.append(SceneSunBlocker(minimum: WorldPosition(meters: SIMD3<Double>(block.low))!,
                                           maximum: WorldPosition(meters: SIMD3<Double>(block.high))!)!)
        }
        for index in Self.cube.indices {
            let v = Self.cube.vertices[Int(index)]
            var uv = v.uv
            if finish == .aggregate {
                // Crop distinct portions of a two-metre square for each slab.
                let span = SIMD2<Float>(v.normal.x == 0 ? size.x : size.z,
                                        v.normal.y == 0 ? size.y : size.z)*0.5
                let offset = SIMD2<Float>(sin(center.z*7),cos(center.x*9+center.z))*0.5+0.5
                uv = uv*span + offset*(1-span)
            }
            faces[finish, default: []].append(.init(position: center + v.position*size*0.5,
                                                    normal: v.normal, uv: uv))
        }
    }

    mutating func triangle(_ finish: HomeFinish, _ a: HomePoint, _ b: HomePoint, _ c: HomePoint) {
        let n = simd_clamp(simd_normalize(simd_cross(b-a,c-a)),HomePoint(repeating:-1),HomePoint(repeating:1))
        smooth(finish,a,b,c,n,n,n)
        if finish == .leaf || finish == .sage {
            for point in [a,c,b] { faces[finish, default: []].append(.init(position: point, normal: -n)) }
        }
    }

    mutating func smooth(_ finish: HomeFinish,_ a: HomePoint,_ b: HomePoint,_ c: HomePoint,
                         _ na: HomePoint,_ nb: HomePoint,_ nc: HomePoint) {
        for (p,n) in [(a,na),(b,nb),(c,nc)] {
            let normal = simd_clamp(n,HomePoint(repeating:-1),HomePoint(repeating:1))
            let uv: SIMD2<Float> = finish == .water ? [(p.x+3)/6,(-8-p.z)/5] : .zero
            faces[finish, default: []].append(.init(position:p,normal:normal,uv:uv))
        }
    }

    // Whole triangles only. Material grouping also bounds draw calls for articulated poses.
    func append(to registry: inout [SceneRenderMesh], sheltered: Bool = false) throws -> [SceneRenderIdentifier] {
        var ids = [SceneRenderIdentifier]()
        var vertices = [SceneMesh.Vertex](), materials = [SceneMesh.Material](), parts = [SceneMesh.Submesh]()
        func flush() throws {
            guard !vertices.isEmpty else { return }
            // Box UV +U follows +X on horizontal faces, and up cross normal on walls.
            // Unmapped triangles sharing this batch also need an orthogonal tangent.
            if materials.contains(where: { $0.normalMap != nil }) {
                vertices = vertices.map { v in
                    let n = v.normal
                    let axis: HomePoint = abs(n.y) > 0.99 ? [0,0,-n.y] : [0,1,0]
                    let tangent = simd_normalize(simd_cross(axis,n))
                    return .init(position:v.position, normal:n, uv:v.uv, tangent: SIMD4(tangent,1))
                }
            }
            guard let mesh = SceneMesh(vertices: vertices, indices: vertices.indices.map(UInt16.init),
                                        materials: materials, submeshes: parts),
                  let id = SceneRenderIdentifier(rawValue: UInt64(registry.count+10))
            else { throw HomeCheckError.failed("mesh group \(registry.count)") }
            registry.append(.init(identifier: id, mesh: mesh))
            ids.append(id)
            vertices = []; materials = []; parts = []
        }
        for finish in HomeFinish.allCases {
            guard let list = faces[finish] else { continue }
            let contacts = finish == .paving ? solids.filter { $0.low.y < 0.1 && $0.high.y > 0.05 } : []
            // All 42 collar poses sample exactly the clamped corner texel.
            // Preserve full linen maps on furniture and any future UV-mapped pose.
            let corner = finish == .linen && list.allSatisfy { $0.uv == .zero }
            guard let material = try finish.material(sheltered: sheltered, contacts: contacts,
                poolPhase: poolPhase, singleTexel: corner) else { throw HomeCheckError.failed("mesh group \(registry.count)") }
            var offset = 0
            while offset < list.count {
                if materials.count == SceneMesh.materialLimit || vertices.count + 3 > SceneMesh.vertexLimit {
                    try flush()
                }
                let count = min(list.count-offset,(SceneMesh.vertexLimit-vertices.count)/3*3)
                let start = vertices.count
                vertices.append(contentsOf: list[offset..<(offset+count)])
                materials.append(material)
                parts.append(.init(indexRange: start..<vertices.count, material: material.handle)!)
                offset += count
            }
        }
        try flush()
        return ids
    }
}
