import Foundation
import simd

extension HomeBuilder {
    mutating func garden() {
        // Leave the pool open down to its tiled bed. The deck meets the sill at y = 0.
        box(.lawn, [0, -0.125, 10], [24, 0.24, 10])
        for side: Float in [-1, 1] {
            box(.grass, [10 * side, -0.125, 0], [4, 0.24, 10])
            box(.grass, [9 * side, -0.125, -10], [6, 0.24, 10])
            box(.limestone, [4.7 * side, -0.12, -10.5], [2.6, 0.24, 5])
            box(.cream, [3.2 * side, -0.076, -10.5], [0.4, 0.16, 5])
            box(.tile, [3.06 * side, -0.83, -10.5], [0.12, 1.34, 5])
            box(.teal, [3.06 * side, -0.118, -10.5], [0.12, 0.084, 5])
            let end: Float = -10.5 + 2.5 * side
            box(.cream, [0, -0.076, end + 0.2 * side], [6.8, 0.16, 0.4])
            box(.tile, [0, -0.83, end + 0.06 * side], [6, 1.34, 0.12])
            box(.teal, [0, -0.118, end + 0.06 * side], [6, 0.084, 0.12])
            for x: Float in [-4.7, 4.7] {
                box(.limestone, [x, -0.12, end + 0.2 * side], [2.6, 0.24, 0.4])
            }
        }
        box(.limestone, [0, -0.123, -6.3], [12, 0.24, 2.6])
        box(.limestone, [0, -0.12, -14.2], [12, 0.24, 1.6])
        box(.tile, [0, -1.56, -10.5], [6, 0.12, 5])
        // Narrow grout channels break up the paving at the scale of individual slabs.
        for i in -6...6 {
            box(.concrete,[Float(i)*0.9,-0.003,-6.35],[0.006,0.002,2.49])
        }
        for z: Float in [-5.7,-6.35,-7] {
            box(.concrete,[0,-0.003,z],[11.98,0.002,0.006])
        }
        // A pair of low teak daybeds. Keep the centerline clear from the gate to the far deck.
        for z: Float in [-9, -11.8] {
            box(.walnut, [-4.65, 0.24, z], [1.94, 0.105, 0.83], solid: true)
            box(.linen, [-4.65, 0.365, z], [1.89, 0.145, 0.81])
            box(.cream, [-5.31, 0.5, z], [0.43, 0.14, 0.74])
            box(.rust, [-4.18, 0.449, z], [0.36, 0.02, 0.82])
            for x: Float in [-5.38, -3.92] {
                box(.walnut, [x, 0.094, z], [0.1, 0.188, 0.72])
            }
        }

        box(.plaster, [0, 1, -15], [24, 2, 0.18], solid: true)
        box(.limestone, [0, 2.04, -15], [24, 0.08, 0.24])
        for i in -10...10 {
            box(.walnut, [Float(i) * 0.21, 1.24, -14.84], [0.16, 2.48, 0.12], solid: true)
        }
        // Offset the sawn-stone joints, with a narrow inset bronze border.
        for i in 0..<10 {
            let z = 6.88 + Float(i) * 0.85
            let seam: Float = i.isMultiple(of: 2) ? -0.28 : 0.28
            for side: Float in [-1,1] {
                let edge = side * 1.08
                let width = abs(edge - seam) - 0.016
                box(.limestone, [(edge + seam) * 0.5, -0.045, z], [width, 0.11, 0.821])
            }
        }
        for side: Float in [-1,1] {
            box(.brass, [side * 1.1, -0.024, 10.72], [0.022, 0.063, 8.54])
        }
        for side: Float in [-1, 1] {
            box(.plaster, [side * 12, 1, 0], [0.18, 2, 30], solid: true)
            box(.limestone, [side * 12, 2.04, 0], [0.24, 0.08, 30])
            box(.concrete, [side * 6.75, 0.6, 14.92], [10.5, 1.2, 0.16], solid: true)
            for z: Float in [7.8, 12.2, -13.95] {
                let x: Float = side * (z < 0 ? 3.3 : 1.48)
                box(.charcoal, [x, 0.27, z], [0.14, 0.54, 0.14], solid: true)
                box(.light, [x, 0.59, z], [0.13, 0.1, 0.13])
            }
            for (index, z) in [Float(-13), -8.2].enumerated() {
                let offset = Float(index % 2) * 1.75
                let x = side * (6.65 + offset)
                crown([x, 0.01, z], radius: 1.15, palm: false)
            }
        }
        // Layered border planting, with a different silhouette from the large palms.
        for side: Float in [-1,1] {
            for i in 0..<8 {
                let x = side*(1.62+Float(i)*0.72)
                let z: Float = -14.35
                let radius = 0.42+Float((i*7)%11)*0.064
                shrub([x,0,z],radius: radius,seed: i)
            }
            for i in 0..<5 {
                let x = side*(2.5+Float(i)*0.48)
                shrub([x,3.97,-6.88],radius: 0.46,seed: 5+i)
            }
            for x: Float in [3.9,6.9] {
                shrub([x*side,0,-5.55],radius: 0.85,seed: 7)
            }
            let beds: [(Float, Float, Float)] = [
                (2.23, 7.62, 0.82), (3.52, 7.92, 1.2), (4.86, 7.93, 1.45),
                (5.9, 8.61, 1.25), (3.7, 8.94, 0.8), (2.32, 9.43, 0.96),
                (1.86, 10.75, 0.62), (2.72, 11.1, 0.82), (3.58, 11.58, 0.91)
            ]
            for (i, bed) in beds.enumerated() {
                let shift: Float = side > 0 ? 0.27 : 0
                let root = HomePoint(side * bed.0, 0, bed.1 + shift)
                flowerBed(root, radius: bed.2, seed: Float(i) + side)
            }
        }
        for i in 0..<11 {
            let x = -7.2+Float(i)*0.83
            shrub([x,3.98,6.44],radius: 0.32+0.18*abs(cos(Float(i)*1.3)),seed: i)
        }
        // Keep a layered skyline behind the parapet when viewed from the terrace.
        box(.grass, [0, -2.1, 0], [160, 0.2, 160])
        for i in -2...2 {
            let x = Float(i) * 11
            let height = Float([5, 7, 3, 6, 4][i + 2])
            let z: Float = i.isMultiple(of: 2) ? -26 : -31
            box(.limestone, [x, height / 2 - 1, z], [9, height + 2, 7])
            box(.charcoal, [x, height - 1.3, z + 3.52], [7, 1.4, 0.08])
            box(.cream, [x, height + 0.14, z], [9.6, 0.28, 7.8])
        }
        let palms: [(Float, Float, Float)] = [
            (-7.8, -12.8, 4.2), (7.8, -10.8, 5.7), (-6.7, 9.3, 4.4), (6.95, 9.9, 4.8)
        ]
        for (x, z, h) in palms {
            box(.bark, [x, h / 2, z], [0.28, h, 0.28], solid: true)
            crown([x, h, z], radius: z > 0 ? 1.83 : 2.6, palm: true)
        }
    }

    private mutating func shrub(_ root: HomePoint, radius: Float, seed: Int) {
        for i in 0..<10 {
            let angle = Float(i)*2.39996+Float(seed)
            let axis = HomePoint(cos(angle),0,sin(angle))
            let width = HomePoint(-axis.z,0,axis.x) * (radius*0.115)
            let height = radius*(0.25+Float((i+seed)%7)*0.148)
            let middle = root + axis*(radius*0.36) + HomePoint(0,height*0.82,0)
            let tip = root + axis*(radius*(0.68+0.12*sin(angle))) + HomePoint(0,height,0)
            let finish: HomeFinish = i%4 == 0 ? .sage : .leaf
            triangle(finish,root,middle-width,middle+width)
            triangle(finish,middle-width,tip,middle+width)
        }
    }

    // Vary the tip droop and heights of the lanceolate leaves around each root.
    // Blossoms are attached at the bend rather than scattered in world space.
    private mutating func flowerBed(_ root: HomePoint, radius: Float, seed: Float) {
        let up = HomePoint(0,1,0)
        for i in 0..<10 {
            let angle = seed * 1.31 + Float(i) * 2.399963
            let radial = HomePoint(cos(angle),0,sin(angle))
            let tangent = HomePoint(-radial.z,0,radial.x)
            let reach = radius * (0.56 + 0.22 * cos(2.15 * angle))
            let height = radius * (0.61 + 0.34 * sin(3.3 * angle))
            let width = tangent * (radius * 0.105)
            let a = root + radial * (reach * 0.22) + up * (height * 0.53)
            let b = root + radial * (reach * 0.56) + up * (height * 0.91)
            let c = root + radial * (reach * 0.83) + up * height
            let tip = root + radial * reach + up * (height * 0.81)
            let tone: HomeFinish = i % 3 == 0 ? .sage : .leaf
            let twist = width * 0.6 + up * (0.052 * radius)
            triangle(tone, root, a-width, a+width)
            triangle(tone, a-width, b-width, b+width)
            triangle(tone, a-width, b+width, a+width)
            triangle(tone, b-width, c-twist, c+twist)
            triangle(tone, b-width, c+twist, b+width)
            triangle(tone, c-twist, tip, c+twist)
            if i % 4 == 0 {
                let petal: HomeFinish = seed < 3 ? .rust : .cream
                for j in 0..<5 {
                    let theta = angle + Float(j) * (.pi * 0.4)
                    let axis = HomePoint(cos(theta),0,sin(theta))
                    let rim = c + axis * 0.078 + up * 0.045
                    let half = HomePoint(-axis.z,0,axis.x) * 0.033
                    triangle(petal,c,rim+half,rim-half)
                    triangle(petal,c,rim-half,rim+half)
                }
            }
        }
    }

    // Phase is in radians. Each wave completes one period per loop. Normals
    // come from the same continuous height field at shared grid vertices.
    mutating func poolSurface(phase: Float) {
        func sample(_ i: Int, _ j: Int) -> (point: HomePoint, normal: HomePoint) {
            let x = Float(i)*6/26 - 3
            let z = Float(j)*5/26 - 13
            let a = 2.7*x + z + phase
            let b = 3.5*z - x - phase
            let c = 5.1*x - 3.6*z + phase
            let height = 0.012*sin(a) + 0.008*cos(b) + 0.003*sin(c)
            let dx = 0.0324*cos(a) + 0.008*sin(b) + 0.0153*cos(c)
            let dz = 0.012*cos(a) - 0.028*sin(b) - 0.0108*cos(c)
            let normal = HomePoint(-dx,1,-dz)
            return ([x,-0.09+height,z], normal / simd_length(normal))
        }
        for i in 0..<26 {
            for j in 0..<26 {
                let a = sample(i,j), b = sample(i+1,j)
                let c = sample(i,j+1), d = sample(i+1,j+1)
                smooth(.water,a.point,c.point,b.point,a.normal,c.normal,b.normal)
                smooth(.water,b.point,c.point,d.point,b.normal,c.normal,d.normal)
            }
        }
    }

    mutating func pot(_ center: SIMD3<Float>, _ scale: Float) {
        let top = center + SIMD3<Float>(0, 0.42 * scale, 0)
        func radial(_ i: Int) -> SIMD3<Float> {
            let angle = Float(i % 8) * .pi / 4
            return SIMD3<Float>(cos(angle), 0, sin(angle)) * scale
        }
        for i in 0..<8 {
            let a = radial(i), b = radial(i + 1)
            let p = center + a * 0.145, q = center + b * 0.145
            let r = top + a * 0.21, s = top + b * 0.21
            triangle(.ceramic, p, r, s)
            triangle(.ceramic, p, s, q)
            triangle(.soil, top, s, r)
        }
        crown(top, radius: 0.56 * scale, palm: false)
    }

    // Golden-angle phyllotaxis with a raised central rib and drooping palm tips.
    private mutating func crown(_ root: SIMD3<Float>, radius: Float, palm: Bool) {
        let up = SIMD3<Float>(0, radius, 0)
        for i in 0..<(palm ? 9 : 7) {
            let angle: Float = Float(i) * 2.399963 + root.x + root.z
            let axis = SIMD3<Float>(cos(angle), 0, sin(angle)) * radius
            let width = SIMD3<Float>(-sin(angle), 0, cos(angle)) * (radius * 0.17)
            let finish: HomeFinish = i % 3 == 0 ? .sage : .leaf
            let lift: Float = Float(i % 4) * 0.16
            let rib = root + axis * 0.44 + up * (0.38 + lift)
            let left = rib - width - up * 0.08, right = rib + width - up * 0.08
            triangle(finish, root, left, rib)
            triangle(finish, root, rib, right)
            if palm {
                let arch = root + axis * 0.77 + up * (0.29 + lift)
                let l = arch - width * 0.71 - up * 0.08, r = arch + width * 0.71 - up * 0.08
                let tip = root + axis + up * (lift - 0.24)
                triangle(finish, left, l, rib)
                triangle(finish, rib, l, arch)
                triangle(finish, rib, arch, r)
                triangle(finish, rib, r, right)
                triangle(finish, l, tip, arch)
                triangle(finish, arch, tip, r)
            } else {
                let tip = root + axis * (1 - lift) + up * (0.48 + lift * 1.8)
                triangle(finish, left, tip, rib)
                triangle(finish, rib, tip, right)
            }
        }
    }
}
