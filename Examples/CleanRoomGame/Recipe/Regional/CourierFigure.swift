import AegisCore
import simd

extension RegionalDrive {
    /// Original clothed figure. Measurements here are authored in millimetres.
    /// Each row is (height, half-width, half-depth, centre x, centre z).
    private struct Figure {
        typealias Row = (Float, Float, Float, Float, Float)
        typealias V = SIMD3<Float>
        enum Surface: Int, CaseIterable {
            case coat, trousers, skin, hair, bag, reflector, boot, rubber, trim, lip
            var color: V {
                switch self {
                case .coat: [0.63,0.155,0.035]
                case .trousers: [0.045,0.07,0.10]
                case .skin: [0.36,0.16,0.09]
                case .hair: [0.028,0.018,0.016]
                case .bag: [0.035,0.155,0.17]
                case .reflector: [0.85,0.56,0.13]
                case .boot: [0.072,0.048,0.036]
                case .rubber: [0.021,0.024,0.026]
                case .trim: [0.085,0.09,0.095]
                case .lip: [0.20,0.054,0.034]
                }
            }
            var roughness: Float {
                switch self {
                case .skin, .lip: 0.56
                case .boot, .reflector: 0.39
                default: 0.8
                }
            }
        }
        var vertices = [SceneMesh.Vertex]()
        var weights = [SkinBinding.Influences]()
        var groups = Array(repeating: [UInt16](), count: Surface.allCases.count)

        // Neighbouring sections share their edge and normal across each bend.
        mutating func shell(_ surface: Surface, _ bone: Bone, _ sides: Int, _ rows: [Row],
                            blend: ((Float) -> (Bone, Float))? = nil) throws {
            guard (3...20).contains(sides), (2...20).contains(rows.count),
                  vertices.count + sides*rows.count + 2 <= SceneMesh.vertexLimit else { throw Failure.resources }
            let base = vertices.count
            let group = surface.rawValue
            func point(_ j: Int, _ i: Int) -> V {
                let (y,w,d,x,z) = rows[j]
                let t = Float(i)*2*Float.pi/Float(sides)
                return V(x+w*cos(t), y, z-d*sin(t))
            }
            for j in rows.indices {
                let (other, amount) = blend?(rows[j].0) ?? (bone, 0)
                let mix = min(1,max(0,amount))
                guard let row = SkinBinding.Influences(
                    jointIndices: [UInt16(bone.rawValue), UInt16(other.rawValue), 0, 0],
                    weights: [1-mix,mix,0,0]) else { throw Failure.resources }
                for i in 0..<sides {
                    let along = point(j,i+1) - point(j,i-1)
                    let up = point(min(j+1,rows.count-1),i) - point(max(j-1,0),i)
                    let normal = simd_clamp(simd_normalize(simd_cross(along,up)), V(repeating: -1), V(repeating: 1))
                    vertices.append(.init(position: point(j,i)*0.001 + V(0,laneHeight,0), normal: normal))
                    weights.append(row)
                    if j > 0 {
                        let a = UInt16(base + (j-1)*sides + i)
                        let b = UInt16(base + (j-1)*sides + (i+1)%sides)
                        let n = UInt16(sides)
                        groups[group] += [a,b,b+n, a,b+n,a+n]
                    }
                }
            }
            for j in [0,rows.count-1] {
                let (y,_,_,x,z) = rows[j]
                let cap = UInt16(vertices.count)
                vertices.append(.init(position: V(x,y,z)*0.001 + V(0,laneHeight,0), normal: [0,j == 0 ? -1 : 1,0]))
                weights.append(weights[base+j*sides])
                for i in 0..<sides {
                    let a = UInt16(base+j*sides+i), b = UInt16(base+j*sides+(i+1)%sides)
                    groups[group] += j == 0 ? [cap,b,a] : [cap,a,b]
                }
            }
        }

        mutating func jacket() throws {
            try shell(.coat, .chest, 16, [
                (973,196,142,0,10),(985,200,145,0,9),(1000,200,141,0,7),
                (1030,192,131,0,3),(1100,182,124,0,0),(1210,198,137,0,-5),
                (1330,221,147,0,-7),(1400,230,130,0,-2),(1440,218,113,0,0),
                (1470,164,90,0,0),(1496,90,78,0,0)
            ]) { (.root, (1180-$0)/240) }
            try shell(.trim,.chest,12,[(1460,107,93,0,0),(1520,94,84,0,-4)])
            try shell(.bag,.chest,12,[(990,125,52,0,165),(1020,166,81,0,164),
                (1140,177,92,0,164),(1350,166,85,0,156),(1400,134,72,0,154),(1424,86,53,0,149)])
            try shell(.trim,.chest,12,[(1030,125,40,0,225),(1050,146,51,0,226),
                (1180,138,51,0,230),(1200,119,40,0,231)])
            try shell(.reflector,.chest,12,[(1140,138,26,0,257),(1160,138,26,0,257)])
            for s: Float in [-1,1] {
                try shell(.bag,.chest,8,[(1110,16,12,s*144,-84),(1310,22,15,s*128,-125),
                    (1410,22,19,s*133,-104),(1460,24,27,s*138,-62),(1480,20,50,s*138,0)])
            }
        }

        mutating func legs(_ left: Bool, _ s: Float) throws {
            let hip: Bone = left ? .leftHip : .rightHip
            let knee: Bone = left ? .leftKnee : .rightKnee
            let foot: Bone = left ? .leftAnkle : .rightAnkle
            let x = 110*s
            try shell(.trousers,hip,12,[(101,63,69,x,0),(135,68,70,x,1),(168,63,65,x,2),
                (318,74,80,x,12),(415,75,81,x,6),(478,80,89,x,-5),(513,81,92,x,-6),
                (562,84,94,x,0),(735,94,112,x,4),(868,104,132,103*s,8),(957,103,125,93*s,6),(1020,82,98,85*s,6)]) {
                    $0 > 868 ? (.root, ($0-868)/89) : (knee, (565-$0)/145)
                }
            try shell(.rubber,foot,12,[(0,60,131,x,-50),(22,68,140,x,-51),(32,66,139,x,-51)])
            try shell(.boot,foot,12,[(25,66,138,x,-51),(58,65,134,x,-52),(74,64,116,x,-37),
                (100,60,85,x,-12),(135,57,65,x,0)])
        }

        mutating func sleeve(_ arm: (shoulder: Bone, elbow: Bone, wrist: Bone), _ s: Float) throws {
            try shell(.coat,arm.shoulder,12,[(913,47,50,255*s,-40),(950,49,52,255*s,-35),
                (1020,56,66,254*s,-21),(1090,60,68,252*s,-10),(1145,55,62,250*s,0),
                (1180,53,64,249*s,0),(1210,59,68,245*s,0),(1290,72,86,235*s,0),
                (1360,75,91,225*s,0),(1416,78,87,214*s,0),(1450,70,76,204*s,0),
                (1476,45,52,184*s,0),(1484,24,29,164*s,0)]) { y in
                    y > 1360 ? (.chest, (y-1360)/113) : (arm.elbow, (1200-y)/100)
                }
            try shell(.trim,arm.elbow,10,[(895,43,46,255*s,-40),(921,49,52,255*s,-40)])
            try shell(.skin,arm.wrist,10,[(816,18,39,255*s,-44),(839,24,44,255*s,-43),
                (876,23,37,255*s,-40),(910,21,32,255*s,-40)]) { (arm.elbow, ($0-870)/50) }
            let left = s < 0
            for (i, digit) in Bone.fingers(left: left).enumerated() {
                let offset = Bone.knuckle(i, side: s)*1000
                let top = 910 + offset.y
                let length: Float = [56,73,80,74,56][i]
                let x = 255*s + offset.x, z = -40 + offset.z
                let out: Float = i == 0 ? -27 : Float(i-2)*2
                let w: Float = i == 0 ? 12 : 9
                try shell(.skin,digit,6,[(top-length,6,6,x-s*9,z+out),
                    (top-length+9,w-1,w-1,x-s*6,z+out),(top-length*0.45,w,w,x,z+out*0.6),
                    (top+10,w,w,x,z)]) { ($0 >= top ? arm.wrist : digit, 1) }
            }
        }

        mutating func head() throws {
            try shell(.skin,.head,12,[(1470,70,69,0,3),(1575,61,65,0,0)])
            try shell(.skin,.head,16,[(1552,35,33,0,-65),(1565,51,61,0,-43),
                (1597,67,83,0,-25),(1646,81,99,0,-12),(1671,80,95,0,-10),
                (1708,80,100,0,-10),(1742,77,94,0,-6),(1785,53,67,0,-4)])
            try shell(.hair,.head,16,[(1612,60,57,0,42),(1664,85,78,0,23),
                (1711,87,108,0,-5),(1752,88,111,-2,-8),(1787,72,96,-7,-6),
                (1806,49,65,-10,-5),(1815,17,31,-15,-8)])
            try shell(.skin,.head,8,[(1622,14,12,0,-109),(1635,16,18,0,-113),
                (1655,10,12,0,-111),(1680,7,7,0,-101)])
            try shell(.lip,.head,8,[(1593,21,6,0,-106),(1599,24,7,0,-106)])
            for s: Float in [-1,1] {
                try shell(.skin,.head,8,[(1617,8,9,78*s,0),(1650,15,18,80*s,-5),(1678,10,13,78*s,-6)])
                try shell(.hair,.head,8,[(1654,12,6,32*s,-100),(1661,13,7,32*s,-100)])
                try shell(.hair,.head,8,[(1676,21,10,35*s,-94),(1683,18,9,35*s,-95)])
            }
        }
    }

    static func courier() throws -> SkinBinding {
        var figure = Figure()
        try figure.jacket()
        try figure.head()
        for arm in Bone.arms {
            let left = arm.shoulder == .leftShoulder
            try figure.legs(left, left ? -1 : 1)
            try figure.sleeve(arm, left ? -1 : 1)
        }
        let palette = Figure.Surface.allCases
        let mesh = try assemble(figure.vertices, figure.groups, palette.map(\.color), roughness: palette.map(\.roughness))
        guard let binding = try SkinBinding(skeleton: Bone.skeleton(), mesh: mesh, influences: figure.weights)
        else { throw Failure.resources }
        return binding
    }
}
