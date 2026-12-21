import AegisCore
import simd

extension RegionalDrive {
    /// One bounded decorative mesh. Facades are outside the playable lane.
    /// The original layout, motion and save identities remain unchanged.
    static func streetscape(border: Int) throws -> SceneMesh {
        typealias V = SIMD3<Float>
        let colors: [V] = [
            [0.095, 0.10, 0.11], [0.42, 0.38, 0.32], [0.24, 0.115, 0.07],
            [0.62, 0.53, 0.39], [0.045, 0.095, 0.12], [0.12, 0.20, 0.22],
            [0.95, 0.44, 0.055], [0.08, 0.28, 0.26], [0.35, 0.405, 0.43]
        ]
        var vertices: [SceneMesh.Vertex] = []
        var groups = Array(repeating: [UInt16](), count: colors.count)
        func face(_ material: Int, _ center: V, _ width: V, _ height: V) {
            let base = UInt16(vertices.count)
            let normal = simd_normalize(simd_cross(width, height))
            let corner = center - (width + height) * 0.5
            for point in [corner, corner + width, corner + width + height, corner + height] {
                vertices.append(.init(position: point, normal: normal))
            }
            groups[material] += [base, base+1, base+2, base, base+2, base+3]
        }
        func ground(_ material: Int, _ center: V, _ width: Float, _ length: Float) {
            face(material, center, [width,0,0], [0,0,-length])
        }
        // Continue the surface beneath the host's outer lamps.
        ground(0, [0,-0.025,-12], 100, 96)
        for sign: Float in [-1,1] {
            ground(1, [sign*10,0.02,-12], 4, 96)
            for index in 0..<9 {
                let z = Float(20 - index * 8)
                let floors = 2 + (sign < 0 ? index % 2 : (index * 5 + 1) % 3)
                let h = 3.4 + Float(floors) * 3
                func panel(_ color: Int, _ y: Float, _ offset: Float, _ w: Float, _ height: Float, _ inset: Float) {
                    face(color, [sign*(12.5-inset),y,z+offset], [0,0,sign*w], [0,height,0])
                }
                panel(2 + index % 2, h/2, 0, 8, h, 0)
                panel(5, h, 0, 8, 0.25, 0.13)
                panel(4, 1.45, 0, 7.4, 2.7, 0.04)
                for offset: Float in [-2.4, 0, 2.4] {
                    panel(1, 1.45, offset, 0.12, 2.7, 0.08)
                    for floor in 0..<floors {
                        let y = 4.8 + Float(floor)*3
                        panel(4 + (index+floor)%2, y, offset, 1.5, 1.85, 0.05)
                        panel(1, y-0.94, offset, 1.72, 0.12, 0.12)
                    }
                }
                ground(5, [sign*11.95,3,z], 1.1, 7.6)
                panel(index % 3 == 1 ? 7 : 2, 2.92, 0, 7.6, 0.24, 1.1)
            }
            for x: Float in [1, 3, 5, 7] {
                ground(6, [sign*x,0.052,Float(border)], 1.55, 0.25)
            }
        }
        for index in -5...5 {
            let h = Float(9 + abs(index*7 + 4) % 15)
            let x = Float(index*8)
            face(8, [x,h/2,-56], [8,0,0], [0,h,0])
            for row in 0..<Int(h/3) {
                face(5, [x,1.6+Float(row)*3,-55.9], [6.8,0,0], [0,1.1,0])
            }
        }
        return try assemble(vertices, groups, colors)
    }

    static func assemble(_ vertices: [SceneMesh.Vertex], _ groups: [[UInt16]],
                         _ colors: [SIMD3<Float>], roughness: [Float]? = nil) throws -> SceneMesh {
        guard groups.count == colors.count, roughness == nil || roughness?.count == colors.count
        else { throw Failure.resources }
        var materials = [SceneMesh.Material]()
        var indices = [UInt16]()
        var parts = [SceneMesh.Submesh]()
        for (index, group) in groups.enumerated() {
            let handle = SceneMesh.MaterialHandle(rawValue: UInt16(index + 1))
            let start = indices.count
            indices += group
            let factors = roughness.flatMap { SceneMesh.MetallicRoughness(metallic: 0, roughness: $0[index]) }
            guard roughness == nil || factors != nil,
                  let material = SceneMesh.Material(handle: handle, linearColor: colors[index], metallicRoughness: factors),
                  let part = SceneMesh.Submesh(indexRange: start..<indices.count, material: handle)
            else { throw Failure.resources }
            materials.append(material)
            parts.append(part)
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: indices, materials: materials, submeshes: parts)
        else { throw Failure.resources }
        return mesh
    }
}
