import AegisCore
import AegisMetal
import simd

extension RegionalDrive {
    /// Original silhouettes for inspecting the trip at gameplay distance.
    /// The shapes and palette are owned by this example, outside simulation.
    static func actorSetup(slots: Int) throws -> (SceneMeshResourceTable, StreetMeshSkin) {
        let car = SceneMeshResourceTable.Handle(rawValue: 1)
        let person = SceneMeshResourceTable.Handle(rawValue: 2)
        let binding = try courier()
        guard let table = try SceneMeshResourceTable([
            .init(handle: car, mesh: coupe()), .init(handle: person, mesh: binding.mesh)
        ], shareMaterialPipelines: true)?.bindingStreetActors(vehicle: car, pedestrian: person)
        else { throw Failure.resources }
        return (table, StreetMeshSkin(handle: person, binding: binding, framesInFlight: slots, budgetBytes: 1024 * 1024))
    }

    private typealias V = SIMD3<Float>
    private struct Shell {
        let colors: [V]
        var vertices = [SceneMesh.Vertex]()
        var groups: [[UInt16]]

        init(_ colors: [V]) {
            self.colors = colors
            groups = Array(repeating: [], count: colors.count)
        }

        // Join two equal, counterclockwise profiles as seen from above.
        mutating func band(_ material: Int, _ lower: [V], _ upper: [V]) {
            for i in lower.indices {
                let j = (i + 1) % lower.count
                let base = UInt16(vertices.count)
                let n = simd_normalize(simd_cross(lower[j] - lower[i], upper[i] - lower[i]))
                for p in [lower[i], lower[j], upper[j], upper[i]] {
                    vertices.append(.init(position: p, normal: n))
                }
                groups[material] += [base, base+1, base+2, base, base+2, base+3]
            }
        }

        mutating func cap(_ material: Int, _ ring: [V], _ center: V) {
            for i in ring.indices {
                let a = ring[i], b = ring[(i+1) % ring.count]
                let n = simd_normalize(simd_cross(b-a, center-a))
                for point in [a, b, center] {
                    groups[material].append(UInt16(vertices.count))
                    vertices.append(.init(position: point, normal: n))
                }
            }
        }

        mutating func oval(_ material: Int, _ center: V, _ radii: V, wheel: Bool = false) {
            let sides = wheel ? 12 : 8
            func ring(_ angle: Float) -> [V] {
                (0..<sides).map { i in
                    let a = Float(i) * 2 * .pi / Float(sides)
                    let r = cos(angle)
                    let p = V(r * cos(a), sin(angle), -r * sin(a))
                    return center + radii * (wheel ? V(p.y, -p.x, p.z) : p)
                }
            }
            let pole = wheel ? V(radii.x,0,0) : V(0,radii.y,0)
            var last = ring(-1.17)
            cap(material, Array(last.reversed()), center-pole)
            for angle: Float in [-0.76, 0, 0.76, 1.17] {
                let next = ring(angle)
                band(material, last, next)
                last = next
            }
            cap(material, last, center+pole)
        }

        func finish() throws -> SceneMesh {
            try RegionalDrive.assemble(vertices, groups, colors)
        }
    }

    private static func coupe() throws -> SceneMesh {
        // Teal paint, smoked glazing, rubber, alloys, lamps and registration panel.
        var body = Shell([[0.035,0.235,0.26], [0.026,0.05,0.072], [0.017,0.018,0.02],
                          [0.39,0.43,0.44], [0.8,0.025,0.012], [0.93,0.84,0.64]])
        func contour(_ y: Float, _ w: Float, _ nose: Float, _ rear: Float) -> [V] {
            let side: [V] = [[0.67*w,y,nose], [0.94*w,y,nose+0.13], [w,y,nose+0.35],
                             [w,y,rear-0.3], [0.93*w,y,rear-0.08], [0.76*w,y,rear]]
            return Array(side.reversed()) + side.map { V(-$0.x,y,$0.z) }
        }
        var section = contour(0.21, 0.81, -2.02, 2.02)
        func join(_ material: Int, _ next: [V]) {
            body.band(material, section, next)
            section = next
        }
        join(2, contour(0.32, 0.9, -2.12, 2.1))
        join(0, contour(0.66, 0.92, -2.14, 2.13))
        join(0, contour(0.82, 0.88, -1.94, 2.05))
        join(0, contour(0.91, 0.84, -1.2, 1.73))
        join(1, contour(1.33, 0.69, -0.49, 1.06))
        join(0, contour(1.39, 0.62, -0.38, 0.91))
        join(0, contour(1.415, 0.2, -0.18, 0.62))
        // Close the roof with a shallow ridge.
        body.cap(0, section, [0,1.42,0.2])
        for s: Float in [-1,1] {
            for z: Float in [-1.37,1.38] {
                body.oval(2, [s*0.87,0.33,z], [0.15,0.33,0.33], wheel: true)
                body.oval(3, [s*0.99,0.33,z], [0.04,0.21,0.21], wheel: true)
            }
            body.oval(4, [s*0.56,0.68,2.097], [0.26,0.074,0.06])
            body.oval(5, [s*0.56,0.65,-2.09], [0.23,0.08,0.09])
            body.oval(0, [s*0.91,1.0,-0.78], [0.14,0.065,0.11])
        }
        body.oval(5, [0,0.52,2.122], [0.25,0.09,0.032])
        return try body.finish()
    }

    private static func courier() throws -> SkinBinding {
        var person = Shell([[0.57,0.16,0.04], [0.035,0.065,0.10], [0.32,0.145,0.081],
                            [0.03,0.022,0.019], [0.11,0.21,0.21], [0.82,0.57,0.17]])
        var rows = [SkinBinding.Influences]()
        func part(_ bone: Bone, _ material: Int, _ center: V, _ radii: V) throws {
            let start = person.vertices.count
            person.oval(material, center, radii)
            for vertex in person.vertices[start...] {
                // Share the sleeve across the elbow and the jacket across the waist.
                let parent: Bone
                let weight: Float
                switch bone {
                case .leftElbow, .rightElbow:
                    parent = bone == .leftElbow ? .leftShoulder : .rightShoulder
                    weight = (1.20 - vertex.position.y) / 0.10
                case .chest:
                    parent = .root
                    weight = (vertex.position.y - 0.94) / 0.24
                default:
                    parent = bone
                    weight = 1
                }
                let w = min(1, max(0, weight))
                guard let row = SkinBinding.Influences(
                    jointIndices: [UInt16(bone.rawValue), UInt16(parent.rawValue), 0, 0],
                    weights: [w,1-w,0,0]) else { throw Failure.resources }
                rows.append(row)
            }
        }
        try part(.chest, 0, [0,1.19,0], [0.24,0.4,0.145])
        try part(.head, 2, [0,1.53,0], [0.077,0.11,0.074])
        try part(.head, 2, [0,1.665,-0.02], [0.111,0.145,0.121])
        try part(.head, 3, [0,1.712,0.002], [0.118,0.118,0.128])
        for arm in Bone.arms {
            let left = arm.shoulder == .leftShoulder
            let s: Float = left ? -1 : 1
            try part(left ? .leftHip : .rightHip, 1, [s*0.11,0.72,0], [0.107,0.3,0.11])
            try part(left ? .leftKnee : .rightKnee, 1, [s*0.11,0.31,0], [0.079,0.26,0.087])
            try part(left ? .leftAnkle : .rightAnkle, 3, [s*0.11,0.076,-0.055], [0.086,0.076,0.15])
            try part(arm.shoulder, 0, [s*0.23,1.29,0], [0.085,0.215,0.096])
            try part(arm.elbow, 0, [s*0.25,1.02,-0.04], [0.069,0.178,0.075])
            try part(arm.wrist, 2, [s*0.255,0.84,-0.059], [0.05,0.097,0.057])
        }
        try part(.chest, 4, [0,1.218,0.144], [0.186,0.263,0.113])
        try part(.chest, 5, [0,1.252,0.251], [0.12,0.02,0.012])
        person.vertices = person.vertices.map {
            .init(position: $0.position + V(0, laneHeight, 0), normal: $0.normal)
        }
        guard let binding = try SkinBinding(skeleton: Bone.skeleton(), mesh: person.finish(), influences: rows)
        else { throw Failure.resources }
        return binding
    }
}
