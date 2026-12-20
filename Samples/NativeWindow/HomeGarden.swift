import Foundation
import simd

enum HomeBorder {
    static let bushes: [(root: HomePoint, radius: Float)] = [
        ([-6.6,0,7.25],1.34), ([-7.41,0,8.75],1.52),
        ([-5.4,0,9.34],0.68), ([-4.51,0,10.8],0.84),
        ([7.48,0,7.84],1.62), ([8.48,0,9.34],1.15), ([7.47,0,10.33],0.95),
        ([6.9,0,11.45],0.76)
    ]
    static let succulents: [HomePoint] = [
        [1.69,0,8.59], [1.86,0,9.38], [1.58,0,10.12], [1.77,0,11.04],
        [1.64,0,11.63], [6.41,0,10.65], [6.52,0,12.04], [6.36,0,12.71]
    ]
    static let beds: [(Float, Float, Float)] = [
        (2.23, 7.62, 0.82), (3.52, 7.92, 1.2), (4.86, 7.93, 1.45),
        (5.9, 8.61, 1.25), (3.7, 8.94, 0.8), (2.32, 9.43, 0.96),
        (1.86, 10.75, 0.62), (2.72, 11.1, 0.82), (3.58, 11.58, 0.91)
    ]

    static let plants: [(root: HomePoint, radius: Float, seed: Float)] =
        beds.enumerated().map { i, bed in
            (HomePoint(-bed.0, 0, bed.1), bed.2, Float(i)-1)
        }
}

extension HomeBuilder {
    // Arch the older leaves down and keep the new growth near the cane upright.
    mutating func broadleaf() {
        let up = HomePoint(0,1,0)
        for stem in 0..<10 {
            let a = Float(stem)*2.399963
            let radial = HomePoint(cos(a),0,sin(a))
            let side = HomePoint(-radial.z,0,radial.x)
            let spread = 0.19 + 0.051*Float(stem)
            let end = radial*spread + up*(1.12 - 0.68*spread + 0.08*cos(a*3))
            let base = radial*0.092
            for axis in [side,radial] {
                let w = axis*0.009
                triangle(.fern,base-w,base+w,end+w)
                triangle(.fern,base-w,end+w,end-w)
            }
            for k in 0..<14 {
                let t = 0.23 + Float(k)*0.059
                let root = base + (end-base)*t
                let yaw = a + Float(k)*2.4
                let length = (0.28 + 0.055*sin(3*yaw)) * (1.13-0.39*t)
                let finish: HomeFinish = k > 10 || k%6 == 1 ? .sage : .leaf
                let rise = length * (0.63 + 0.62*t)
                let droop = length * (1.15 - 0.61*t)
                _ = blade(finish,root,yaw,reach:length,lift:rise,drop:droop,
                          width:length*(0.22+0.05*cos(a+yaw)),segments:4)
            }
        }
    }

    // Cluster eight blades around each of twelve grass roots. Their common
    // lean and height distinguish individual tufts from a uniform radial fan.
    mutating func understory(tall: Bool, origin: HomePoint, radius: Float, yaw: Float) {
        for tuft in 0..<12 {
            let a = Float(tuft)*2.399963-yaw
            let r = 0.22 + 0.31*sqrt(Float(tuft)/12)
            let base = origin + radius*HomePoint(r*cos(a),-0.012,r*sin(a))
            let stature: Float = tall ? 0.49 : 0.33
            let height = radius*stature*(1.03-r)*(1.12+0.30*sin(7*a+yaw))
            for j in 0..<8 {
                let direction = a + Float(j)*2.399963
                let root = base + radius*HomePoint(0.028*cos(direction),0,0.028*sin(direction))
                let open = Float(j)/7
                let reach = radius*(0.11+0.27*open)
                let h = height*(1.14-0.47*open)
                let tone: HomeFinish = j == 7 && tuft%2 == 0 ? .straw : j < 3 ? .reed : .fern
                _ = blade(tone,root,direction,reach:reach,lift:2.45*h,drop:(1.28+0.86*open)*h,
                          width:radius*(tall ? 0.019 : 0.023),segments:4)
            }
        }
    }

    // Non-playable surrounds sit outside the fence. Separate meshes let
    // the triangle reference retain its original intersection budget.
    mutating func neighborhood() {
        box(.asphalt,[0,-0.25,20.5],[78,0.24,7])
        for side: Float in [-1,1] {
            let curb = 20.5 + side*3.55
            box(.concrete,[0,-0.13,curb],[78,0.23,0.22])
            box(.limestone,[0,-0.09,curb+side*1.04],[78,0.16,1.86])
            box(.grass,[side*24,-0.22,0],[24,0.4,30])
            let x = 20*side
            let z: Float = side < 0 ? -2.3 : 1.5
            // Offset the neighboring rooflines, with a deep reveal on
            // the elevation facing the garden and a shaded timber screen.
            let h: Float = side < 0 ? 6.3 : 7.15
            box(.cream,[x,h/2,z],[10,h,12])
            for base in [Float(0),h/2] {
                let level = base+h*0.25
                box(.charcoal,[side*14.95,level,z],[0.16,1.86,9.94])
                box(.glass,[side*14.84,level,z],[0.08,1.68,9.72])
                box(.plaster,[side*19.7,base+h/2,z],[11.86,0.21,12.6])
                for i in -3...3 {
                    box(.charcoal,[side*14.77,level,z+Float(i)*1.6],[0.11,1.74,0.08])
                }
                for i in 0..<7 {
                    box(.walnut,[side*14.3,level,z+side*(2.7+Float(i)*0.24)],[0.38,h/2,0.12])
                }
            }
            box(.concrete,[side*18,0.8,14.85],[11.92,1.6,0.24])
            box(.bark,[side*11.8,2.1,25.2],[0.16,4.2,0.16])
            box(.charcoal,[side*11.8,4.18,24.6],[0.29,0.14,1.38])
            box(.light,[side*11.8,4.09,24.1],[0.22,0.045,0.32])
        }
        for i in -5...5 {
            box(.cream,[Float(i)*5,-0.127,20.5],[2.4,0.004,0.09])
            box(.concrete,[Float(i)*5,-0.009,25.1],[0.023,0.005,1.84])
        }
        for drain: Float in [-7, 3.6, 12] {
            box(.charcoal,[drain,-0.126,23.72],[0.76,0.01,0.39])
            for slot in -3...3 {
                box(.steel,[drain+0.097*Float(slot),-0.118,23.72],[0.031,0.01,0.34])
            }
        }
        box(.grass,[0,-0.22,32],[78,0.4,12])
        for i in -2...2 {
            let x = Float(i)*13
            let height: Float = i.isMultiple(of:2) ? 4.1 : 6.7
            box(.plaster,[x,height/2,33],[11,height,9])
            box(.charcoal,[x,height-1.56,28.42],[9.4,1.9,0.18])
            box(.cream,[x,height,33],[11.8,0.28,9.7])
            // The neighbor opposite the entrance has a recessed timber
            // porch, glazed bays and a low garden wall with a walk-through.
            let sign: Float = i.isMultiple(of:2) ? 1 : -1
            let entry = x - sign*3.4
            box(.walnut,[entry,1.43,28.22],[2.35,2.86,0.29])
            box(.charcoal,[entry,3.05,27.67],[3.46,0.18,1.9])
            box(.light,[entry,2.94,27.7],[1.46,0.04,0.072])
            box(.brass,[entry+0.71,1.29,28.03],[0.05,0.69,0.11])
            box(.limestone,[entry,0.01,27.02],[2.5,0.08,2.04])
            box(.concrete,[x+sign*1.58,0.42,26.31],[7.8,0.88,0.32])
            box(.cream,[x+sign*1.58,0.91,26.31],[7.9,0.12,0.43])
            for k in 0..<5 {
                let mid = x + sign*(Float(k)*1.28-1.25)
                box(.glass,[mid,height-1.56,28.28],[1.21,1.67,0.11])
                if height > 5 { box(.walnut,[mid,1.64,28.28],[0.54,3.25,0.36]) }
            }
            for k in 0..<6 {
                box(.charcoal,[entry+sign*(1.3+0.15*Float(k)),1.49,27.07],[0.07,2.98,0.17])
            }
        }
    }

    mutating func garden() {
        // Open apron across the sidewalk, separated from the pedestrian path.
        box(.concrete,[4.1,-0.052,12],[3.8,0.12,10])
        for side: Float in [-1,1] {
            box(.limestone,[4.1+side*1.94,-0.026,11],[0.08,0.088,8])
            for i in 0..<4 {
                box(.moss,[side < 0 ? 1.64 : 6.59,-0.03,8.6+Float(i)*1.2],[1,0.064,1.2])
            }
        }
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
                box(.aggregate, [(edge + seam) * 0.5, -0.045, z], [width, 0.11, 0.821])
            }
        }
        for side: Float in [-1,1] {
            box(.brass, [side * 1.1, -0.024, 10.72], [0.022, 0.063, 8.54])
        }
        for side: Float in [-1, 1] {
            box(.plaster, [side * 12, 1, 0], [0.18, 2, 30], solid: true)
            box(.limestone, [side * 12, 2.04, 0], [0.24, 0.08, 30])
            let inner: Float = side < 0 ? 1.5 : 6.1
            box(.concrete,[side*(12+inner)/2,0.6,14.92],[12-inner,1.2,0.16],solid:true)
            for z: Float in [7.8, 12.2, -13.95] {
                let x: Float = side * (z < 0 ? 3.3 : 1.48)
                box(.charcoal, [x, 0.27, z], [0.14, 0.54, 0.14], solid: true)
                box(.light, [x, 0.59, z], [0.13, 0.1, 0.13])
            }
            for (index, z) in [Float(-13), -8.2].enumerated() {
                let offset = Float(index % 2) * 1.75
                let x = side * (6.65 + offset)
                crown([x, 0.01, z], radius: 1.15)
            }
        }
        // Layered border planting, with a different silhouette from the large palms.
        for side: Float in [-1,1] {
            for i in 0..<8 {
                let x = side*(1.62+Float(i)*0.72)
                let z: Float = -14.26 + 0.17 * sin(Float(i)*2.7 + side)
                let radius = 0.62+Float((i*7)%11)*0.064
                shrub([x,0,z],radius: radius,seed: side < 0 ? i : i+5)
            }
            for i in 0..<5 {
                let x = side*(2.5+Float(i)*0.48)
                shrub([x,3.97,-6.88],radius: 0.46,seed: 5+i)
            }
            shrub([6.9*side,0,-5.55],radius: 0.85,seed: 7)
        }
        for bed in HomeBorder.plants {
            flowerBed(bed.root, radius: bed.radius, seed: bed.seed)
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
    }

    // A quadratic arch gives both faces a continuous shading normal through
    // the bend. Narrow the tip and roll the edges away from the midrib.
    private mutating func blade(_ finish: HomeFinish, _ root: HomePoint, _ angle: Float,
                                reach: Float, lift: Float, drop: Float, width: Float,
                                segments: Int) -> HomePoint {
        let radial = HomePoint(cos(angle),0,sin(angle))
        let across = HomePoint(-radial.z,0,radial.x)
        let up = HomePoint(0,1,0)
        // The derivative of the centreline gives a tangent even at
        // the apex. Rotate the entire cross section around that tangent.
        let sweep = 0.48*reach*sin(angle*2.3)
        let twist = 0.64*sin(angle*3.1)
        func point(_ step: Int, _ edge: Float) -> (HomePoint,HomePoint) {
            let t = Float(step)/Float(segments)
            let slope = lift - 2*drop*t
            let arch = root + radial*(reach*t) + up*(t*(lift-drop*t))
            let spine = arch + across*(sweep*t*(1-t))
            let tangent = radial*reach + up*slope + across*(sweep*(1-2*t))
            let normal = simd_normalize(up*reach - radial*slope)
            let side = simd_normalize(simd_cross(tangent,normal))
            let c = cos(t*twist), s = sin(t*twist)
            let span = side*c + normal*s
            let face = normal*c - side*s
            let breadth = width*sin(.pi*t)*(1.18-0.42*t)
            return (spine + span*(edge*breadth),simd_normalize(face + span*(edge*0.35)))
        }
        typealias Vertex = (HomePoint,HomePoint)
        func leafFace(_ a: Vertex,_ b: Vertex,_ c: Vertex) {
            smooth(finish,a.0,b.0,c.0,a.1,b.1,c.1)
            smooth(finish,a.0,c.0,b.0,-a.1,-c.1,-b.1)
        }
        var left = point(0,0), right = left
        for step in 1...segments {
            let edge: Float = step == segments ? 0 : 1
            let l = point(step,-edge), r = point(step,edge)
            if step > 1 { leafFace(left,right,l) }
            if step < segments { leafFace(right,r,l) }
            left = l
            right = r
        }
        return left.0
    }

    private mutating func shrub(_ root: HomePoint, radius: Float, seed: Int) {
        // Trade ten diamond leaves for five arched leaves at the same cost.
        for i in 0..<5 {
            let angle = Float(i)*2.39996 + Float(seed)
            let height = radius*(0.82 + 0.38*sin(angle*1.91))
            let reach = radius*(0.66 + 0.27*cos(angle*3.53))
            _ = blade(i%4 == 0 ? .sage : .leaf, root, angle, reach:reach,
                      lift:height*2.3,drop:height*1.5,width:radius*0.161,segments:3)
        }
    }

    private mutating func flowerBed(_ root: HomePoint, radius: Float, seed: Float) {
        let up = HomePoint(0,1,0)
        // Spend the saved middle sections on root cover and denser foliage.
        func rim(_ i: Int) -> HomePoint {
            let a = Float(i%10)*(.pi/5)
            let r = radius*(0.68+0.09*sin(3*a+seed))
            return root + HomePoint(cos(a)*r,0,sin(a)*r)
        }
        for i in 0..<10 {
            triangle(.bark,root+up*0.048,rim(i+1),rim(i))
        }
        for i in 0..<8 {
            let angle = seed*1.31 + Float(i)*2.399963
            let bloom = i == 0 || i == 5
            let spread = 0.65 + 0.22*cos(2.15*angle)
            let h = radius*(0.68+0.19*sin(3.3*angle))
            let finish: HomeFinish = i%3 == 0 ? .sage : .leaf
            let c = blade(finish,root+up*0.048,angle,reach:radius*(bloom ? 0.22 : spread),
                          lift: h*(bloom ? 1.76 : 2.52),drop:h*(bloom ? 0.58 : 1.98),
                          width:radius*(bloom ? 0.016 : 0.11),segments:4)
            if bloom {
                let petal: HomeFinish = seed < 3 ? .rust : .cream
                for j in 0..<5 {
                    let theta = angle + Float(j)*(.pi*0.4)
                    let axis = HomePoint(cos(theta),0,sin(theta))
                    let rimPoint = c + axis*0.061 + up*(0.043 + 0.018*cos(theta))
                    let half = HomePoint(-axis.z,0,axis.x)*0.035
                    triangle(petal,c,rimPoint+half,rimPoint-half)
                    triangle(petal,c,rimPoint-half,rimPoint+half)
                }
            }
        }
    }

    // Phase is in radians. Each wave completes one period per loop. Normals
    // come from the same continuous height field at shared grid vertices.
    mutating func poolSurface(phase: Float) {
        poolPhase = phase
        func sample(_ i: Int, _ j: Int) -> (point: HomePoint, normal: HomePoint) {
            let x = Float(i)*6/26 - 3
            let z = Float(j)*5/26 - 13
            let a = 2.7*x + z + phase
            let b = 3.5*z - x - phase
            let c = 5.1*x - 3.6*z + phase
            // Cross-ripples stay below the grid Nyquist limit on both axes.
            let d = 8.2*x + 5.6*z - phase
            let e = 4.7*x - 9.1*z - phase
            let ripple = 0.004*sin(d) + 0.003*cos(e)
            let height = 0.012*sin(a) + 0.008*cos(b) + 0.003*sin(c) + ripple
            let dx = 0.0324*cos(a) + 0.008*sin(b) + 0.0153*cos(c)
            let dz = 0.012*cos(a) - 0.028*sin(b) - 0.0108*cos(c)
            let rippleX = 0.0328*cos(d) - 0.0141*sin(e)
            let rippleZ = 0.0224*cos(d) + 0.0273*sin(e)
            let normal = HomePoint(-dx-rippleX,1,-dz-rippleZ)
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
        crown(top, radius: 0.56 * scale)
    }

    private mutating func crown(_ root: HomePoint, radius: Float) {
        for i in 0..<5 {
            let angle: Float = Float(i) * 2.399963 + root.x + root.z
            let finish: HomeFinish = i % 3 == 0 ? .sage : .leaf
            let lift: Float = Float(i % 4) * 0.16
            _ = blade(finish,root,angle,reach: radius*(1-lift),lift: radius*(1.38+lift*1.8),
                          drop: radius*0.9,width: radius*0.17,segments: i == 4 ? 3 : 4)
        }
    }
}
