import AegisCore
import AegisMetal
import Foundation
import simd

typealias HomePoint = SIMD3<Float>

enum HomeFinish: UInt16, CaseIterable {
    case lawn, brick, paving, plaster, limestone, concrete, oak, walnut, charcoal, brass, linen, cream, rust, teal
    case ceramic, marble, steel, light, soil, grass, leaf, sage, bark, water, tile, glass, skin, hair, denim

    private var color: HomePoint {
        switch self {
        case .brick: [0.57,0.205,0.094]
        case .plaster: [0.79,0.74,0.64]
        case .paving,.limestone: [0.66,0.54,0.39]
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
        case .leaf: [0.036,0.14,0.037]
        case .sage: [0.19,0.31,0.083]
        case .bark: [0.16,0.083,0.037]
        case .water: [0.018,0.29,0.34]
        case .tile: [0.07,0.31,0.32]
        case .glass: [0.23,0.41,0.44]
        case .skin: [0.54,0.256,0.141]
        case .hair: [0.034,0.016,0.012]
        case .denim: [0.034,0.069,0.135]
        }
    }

    // Original grain, mineral strata and fabric weave. Keep the sampler within the
    // mesh contract's normalized UV range, including the borders of each face.
    private func texture(_ contacts: [HomeSolid]) -> SceneMesh.BaseColor? {
        guard [.lawn,.brick,.paving,.oak,.walnut,.marble,.concrete,.plaster,.limestone,.linen,.grass,.bark,.tile].contains(self)
        else { return nil }
        var bytes = [UInt8]()
        var seed: UInt32 = 891
        for j in 0..<256 {
            for i in 0..<256 {
                seed = seed &* 1664525 &+ 1013904223
                let x = Float(i), y = Float(j), noise = Float(seed >> 24)/255
                let band = y + 3*sin(0.064*x + 0.04*y) + 5*cos(0.021*x)
                var value: Float = 0.93 + noise * 0.07
                switch self {
                case .oak,.walnut,.bark:
                    let grain = x + 0.75*sin(y*0.037+x*0.068) + 0.22*cos(y*0.074)
                    value -= 0.12 * abs(sin(grain*0.71)) + 0.065*cos(grain*0.23)
                    if self == .walnut && i%32 == 0 { value *= 0.76 }
                case .brick:
                    let row = j/4
                    let u = i + (row%2)*16
                    let tint = Float((row*47+u/32*31)%13)*0.018
                    value -= tint + noise*0.07
                    if j%4 == 0 || u%32 == 0 { value *= 0.66 }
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
                case .marble,.limestone:
                    value -= 0.22 * exp(-abs(sin(band*0.085+x*0.03))*12) + 0.035*cos(band*0.15)
                case .lawn:
                    let px = abs((x/255-0.5)*24), pz = 15-y/255*10
                    let border = max(0,px-1.22,5.6-pz,pz-12.2)
                    let patch = max(0,abs(px-3.4)-1.5,abs(pz-8.1)-0.46)
                    value -= 0.27*noise + 0.04*cos(x*0.35)*sin(y*0.27)
                    value *= 1-0.46*exp(-patch*1.75)-0.16*exp(-border*5)
                case .grass: value -= 0.4 * noise
                case .linen: value -= (i+j)%2 == 0 ? 0.12 : 0
                case .tile: if i%16 == 0 || j%16 == 0 { value = 0.63 }
                default: break
                }
                let c = UInt8(clamping: Int(value*255))
                bytes += [c,c,c,255]
            }
        }
        return .init(width: 256, height: 256, rgba: bytes)
    }

    func material(sheltered: Bool, contacts: [HomeSolid]) -> SceneMesh.Material? {
        let metal: Float = [.brass,.steel].contains(self) ? 0.94 : 0
        let roughness: Float = [.water,.glass].contains(self) ? 0.065 :
            [.ceramic,.marble,.steel,.brass,.tile].contains(self) ? 0.24 : 0.76
        return SceneMesh.Material(handle: .init(rawValue: rawValue), linearColor: color,
            baseColor: texture(contacts), metallicRoughness: .init(metallic: metal, roughness: roughness),
            metallicRoughnessMap: sheltered ? .init(width: 1,height: 1,rgba: [255,255,255,0]) : nil,
            emissiveFactor: self == .light ? [1,0.65,0.32] : .zero)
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
    private static let cube = SnapshotLabScene.makeBox()!
    private var faces = [HomeFinish: [SceneMesh.Vertex]]()
    private(set) var blockers = [SceneSunBlocker]()
    private(set) var cameraBlocks = [HomeSolid]()
    private(set) var solids = [HomeSolid]()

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
            faces[finish, default: []].append(.init(position: center + v.position*size*0.5,
                                                    normal: v.normal, uv: v.uv))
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
            faces[finish, default: []].append(.init(position:p,normal:normal))
        }
    }

    // Whole triangles only. Material grouping also bounds draw calls for articulated poses.
    func append(to registry: inout [SceneRenderMesh], sheltered: Bool = false) throws -> [SceneRenderIdentifier] {
        var ids = [SceneRenderIdentifier]()
        var vertices = [SceneMesh.Vertex](), materials = [SceneMesh.Material](), parts = [SceneMesh.Submesh]()
        func flush() throws {
            guard !vertices.isEmpty else { return }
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
            guard let material = finish.material(sheltered: sheltered,contacts: contacts) else { throw HomeCheckError.failed("mesh group \(registry.count)") }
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
