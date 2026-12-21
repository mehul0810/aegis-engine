import Foundation
import simd

extension HomeBuilder {
    enum CoupePart { case whole, fixed, driverDoor }

    /// An original two-door fastback in metres. The contact plane is y = 0
    /// and the nose points down +Z. The caller owns placement and collision.
    mutating func parkedCoupe(glassOnly: Bool, includeWheels: Bool = true, part: CoupePart = .whole) {
        typealias P = HomePoint
        let axle: Float = 1.34
        let offsets: [Float] = [-0.403,-0.382,-0.32,-0.21,0,0.21,0.32,0.382,0.403]
        var stations: [Float] = [-2.19,-2.16,-2.08,-1.94]
        stations += offsets.map { $0-axle }
        stations += [-0.91,-0.74,-0.51,-0.502,-0.44,-0.22,-0.05,0.13,0.28,0.46,0.612,0.62,0.77,0.88]
        stations += offsets.map { $0+axle }
        stations += [1.95,2.08,2.16,2.19]

        func section(_ z: Float) -> [P] {
            let end = max(0, (abs(z)-1.83)/0.36)
            let wheel = abs(abs(z)-axle)
            let lip: Float = wheel > 0.39 ? 0.145 : 0.35 + sqrt(0.39*0.39-wheel*wheel)
            let flare = exp(-4*wheel*wheel)
            let width: Float = 0.877 + 0.07*flare - 0.13*end*end*end
            let belt: Float = 0.858 - 0.019*z - 0.112*end*end + 0.036*flare
            // Longer rear glass and a forward raked windshield meet the
            // roof tangentially. Separate the hood and fender highlights.
            let slope = z < -0.22 ? (-0.22-z)/1.33 : (z+0.22)/1.10
            let lift: Float = 0.484 * max(0, 1-pow(slope,1.88))
            let crown = belt + 0.04 + lift
            let edge = width - 0.112 - lift*0.296
            let rise = belt-lip
            let glassBase = P(width-0.058,belt,z)
            let glassTop = P(edge+0.029,crown-0.029,z)
            let hood = max(0,min(1,(z-0.77)*3))*(1-end)
            return [
                [0.65,lip,z], [width-0.034,lip,z],
                [width-0.011,lip+rise*0.18,z],
                [width-0.023,lip+rise*0.50,z],
                [width,belt-min(0.072,rise*0.32),z], [width-0.037,belt-0.009,z],
                glassBase, (glassBase+glassTop)*0.5 + P(0.068*lift,0,0), glassTop,
                [edge,crown-0.008,z], [edge*0.86,crown+0.009+0.026*hood,z],
                [edge*0.48,crown+0.023,z], [0,crown+0.027,z]
            ]
        }
        let rails = stations.map(section)
        for side: Float in [-1,1] {
            if part == .driverDoor && side > 0 { continue }
            let mirror = P(side,1,1)
            func vertex(_ i: Int, _ j: Int) -> (P,P) {
                let row = rails[i]
                let along = rails[min(i+1,rails.count-1)][j] - rails[max(i-1,0)][j]
                let across = j == row.count-1 ? P(-1,0,0) : row[j+1] - row[max(0,j-1)]
                return (row[j]*mirror,simd_normalize(simd_cross(across,along))*mirror)
            }
            func face(_ m: HomeFinish, _ a: (P,P), _ b: (P,P), _ c: (P,P)) {
                if side > 0 { smooth(m,a.0,b.0,c.0,a.1,b.1,c.1) }
                else { smooth(m,a.0,c.0,b.0,a.1,c.1,b.1) }
            }
            for i in 0..<(rails.count-1) {
                let z = (stations[i]+stations[i+1])*0.5
                let greenhouse = z > -1.55 && z < 0.88
                // Close the inner arch down to the floor at either side
                // of the wheel, including the two triangular ends.
                let front = rails[i+1][0]*mirror, rear = rails[i][0]*mirror
                let low = P(rear.x,0.145,rear.z), high = P(front.x,0.145,front.z)
                let out = P(side,0,0)
                if part != .driverDoor && !glassOnly && rear.y > low.y { face(.tire,(low,out),(rear,out),(front,out)) }
                if part != .driverDoor && !glassOnly && front.y > high.y { face(.tire,(low,out),(front,out),(high,out)) }
                for j in 0..<(rails[i].count-1) {
                    // Keep one fixed glass shell. The frameless driver's
                    // window is lowered for this entire optional route.
                    if part != .whole && side < 0 && (6...7).contains(j) && z > -0.44 && z < 0.62 { continue }
                    let moving = side < 0 && j >= 1 && j <= 5 && z > -0.51 && z < 0.62
                    if part != .whole && moving != (part == .driverDoor) { continue }
                    var finish: HomeFinish = .paint
                    if j == 0 { finish = .tire }
                    if (1...4).contains(j) && (abs(z+0.506)<0.002 || abs(z-0.616)<0.002) { finish = .tire }
                    if j == 5 && greenhouse { finish = .chrome }
                    if (6...7).contains(j) && z > -1.13 && z < 0.62 {
                        finish = (-0.51 ... -0.44).contains(z) ? .tire : .windscreen
                    }
                    if j >= 9 && greenhouse && (z < -0.74 || z > 0.13) { finish = .windscreen }
                    // Leave the glazing aperture clear for the driver's view.
                    if (finish == .windscreen) != glassOnly { continue }
                    let a = vertex(i,j), b = vertex(i,j+1)
                    let c = vertex(i+1,j+1), d = vertex(i+1,j)
                    face(finish,a,b,c)
                    face(finish,a,c,d)
                }
            }

            if glassOnly { continue }
            if part != .driverDoor {
                // Wrap each bumper back to the fenders. Match the rails' normals
                // at the shoulder, then roll them onto the plane of the fascia.
                for i in [0,rails.count-1] {
                    let row = rails[i]
                    let end: Float = i == 0 ? -1 : 1
                    let n = P(0,0,end)
                    let hub = P(0,0.428,end*2.222)
                    func inset(_ j: Int) -> (P,P) {
                        let delta = row[j]*mirror-hub
                        return (hub + delta*P(0.95,0.856,0),n)
                    }
                    for k in 0..<(row.count-1) {
                        let a = end > 0 ? k : k+1, b = end > 0 ? k+1 : k
                        face(.paint,inset(a),vertex(i,a),vertex(i,b))
                        face(.paint,inset(a),vertex(i,b),inset(b))
                        face(.paint,(hub,n),inset(a),inset(b))
                    }
                }
                func panel(_ m: HomeFinish, _ z: Float, _ coords: [SIMD2<Float>]) {
                    let points = coords.map { P(side*$0.x,$0.y,z) }
                    for i in 1..<(points.count-1) {
                        if z*side > 0 { triangle(m,points[0],points[i],points[i+1]) }
                        else { triangle(m,points[0],points[i+1],points[i]) }
                    }
                }
                panel(.tire,2.225,[[0,0.193],[0.452,0.193],[0.483,0.239],[0.373,0.482],[0,0.52]])
                panel(.tire,2.225,[[0.516,0.23],[0.706,0.238],[0.742,0.468],[0.591,0.446]])
                panel(.chrome,2.228,[[0,0.501],[0.371,0.466],[0.378,0.484],[0,0.522]])
                panel(.chrome,2.228,[[0.37,0.466],[0.474,0.236],[0.491,0.24],[0.378,0.484]])
                for y: Float in [0.262,0.31,0.358,0.406] {
                    panel(.charcoal,2.228,[[0.57,y],[0.704,y+0.015],[0.704,y+0.031],[0.578,y+0.014]])
                }
                // Two recessed projector lenses under a continuous running light.
                panel(.windscreen,2.226,[[0.292,0.548],[0.67,0.486],[0.725,0.53],[0.731,0.651],[0.376,0.635]])
                panel(.headlamp,2.23,[[0.326,0.572],[0.378,0.608],[0.729,0.624],[0.727,0.648],[0.374,0.63]])
                panel(.headlamp,2.23,[[0.673,0.512],[0.695,0.517],[0.727,0.648],[0.701,0.633]])
                for x: Float in [0.463,0.59] {
                    let axis = P(0,0,1)
                    let center = P(side*x,0.584-(x-0.40)*0.134,2.241)
                    func lens(_ j: Int) -> (P,P) {
                        let angle = Float(j)*(.pi/5)
                        let r = P(side*cos(angle),sin(angle),0)
                        return (center + r*0.041-axis*0.011,0.8*r+0.6*axis)
                    }
                    for j in 0..<10 {
                        face(.chrome,(center,axis),lens(j),lens(j+1))
                    }
                }
                panel(.tire,-2.225,[[0,0.568],[0.74,0.568],[0.73,0.712],[0,0.695]])
                panel(.tailLamp,-2.23,[[0,0.642],[0.732,0.617],[0.718,0.689],[0,0.673]])
                panel(.tire,-2.225,[[0,0.193],[0.664,0.193],[0.612,0.309],[0,0.308]])
                box(.chrome,[side*0.49,0.238,-2.233],[0.163,0.064,0.045])
                box(.tire,[side*0.882,0.184,0],[0.047,0.073,1.87])
            }
            if part == .whole || (part == .driverDoor) == (side < 0) {
                box(.tire,[side*0.884,0.731,-0.359],[0.031,0.041,0.213])
                box(.chrome,[side*0.902,0.736,-0.359],[0.017,0.019,0.17])
                box(.tire,[side*0.893,0.932,0.473],[0.175,0.037,0.055])
                let mount = P(side*0.97,0.98,0.47)
                func housing(_ j: Int, radius: Float = 1, depth: Float = 0) -> (P,P) {
                    let a = Float(j)*(.pi/6)
                    let r = P(side*cos(a),sin(a),0)
                    return (mount + r*P(0.096,0.052,0)*radius + P(0,0,depth),r)
                }
                for j in 0..<12 {
                    let a = housing(j), b = housing(j+1)
                    let c = housing(j,radius:0.92,depth:-0.082), d = housing(j+1,radius:0.92,depth:-0.082)
                    let n = P(0,0,1)
                    face(.paint,(mount+n*0.072,n),a,b)
                    face(.paint,a,c,b)
                    face(.paint,b,c,d)
                    face(.chrome,(mount-n*0.084,-n),(d.0,-n),(c.0,-n))
                }

            }
            if part != .driverDoor && includeWheels {
                for z in [-axle,axle] { coupeWheel(side: side, z: z) }
            }
        }
        if glassOnly || part == .driverDoor { return }
        box(.tire,[0,0.141,0],[1.34,0.048,4.36])
        box(.tire,[0,0.157,2.207],[1.52,0.048,0.081])
        for y: Float in [0.246,0.304,0.362,0.42] {
            box(.chrome,[0,y,2.235],[0.794,0.009,0.014])
        }
    }

    /// The moving fixture rotates the same mesh around its local hub.
    mutating func coupeWheel(side: Float, z: Float, pivot: HomePoint = .zero) {
        typealias P = HomePoint
        func face(_ m: HomeFinish, _ a: (P,P), _ b: (P,P), _ c: (P,P)) {
            let second = side > 0 ? b : c, third = side > 0 ? c : b
            smooth(m, a.0 - pivot, second.0 - pivot, third.0 - pivot, a.1, second.1, third.1)
        }
        // The annular tread channel and shoulder share the same
        // rolling radius. The machined lip stands off the brake disc.
        let profile: [(x: Float,radius: Float,nx: Float)] = [
            (0.683,0.346,0),(0.755,0.35,0.61),(0.767,0.336,0),
            (0.78,0.35,-0.61),(0.87,0.35,0.24),(0.915,0.316,0.89),
            (0.921,0.251,1),(0.928,0.232,1)
        ]
        let center = P(side*0.901,0.35,z)
        func radial(_ angle: Float) -> P { [0,cos(angle),sin(angle)] }
        func rim(_ angle: Float, _ j: Int) -> (P,P) {
            let (x,r,nx) = profile[j]
            let n = radial(angle)
            let normal = P(side*nx,0,0) + n*sqrt(1-nx*nx)
            return (P(side*x,0.35,z)+n*r,normal)
        }
        let outer = P(side,0,0)
        for i in 0..<28 {
            let a = Float(i)*(.pi/14), b = Float((i+1)%28)*(.pi/14)
            for j in 0..<(profile.count-1) {
                let m: HomeFinish = j == profile.count-2 ? .chrome : .tire
                face(m,rim(a,j),rim(b,j),rim(b,j+1))
                face(m,rim(a,j),rim(b,j+1),rim(a,j+1))
            }
            face(.charcoal,(center,outer),(rim(a,7).0,outer),(rim(b,7).0,outer))
            let back = P(side*profile[0].x,0.35,z)
            face(.tire,(back,-outer),(rim(b,0).0,-outer),(rim(a,0).0,-outer))
        }
        let hub = P(side*0.936,0.35,z)
        for i in 0..<5 {
            let a = Float(i)*(2 * .pi/5)
            func spoke(_ r: Float,_ da: Float) -> (P,P) {
                let point = hub + radial(a+da)*r - outer*(0.018*sin(13*r))
                let normal = simd_normalize(outer + radial(a+da)*(0.234*cos(13*r)))
                return (point,normal)
            }
            let left = spoke(0.052,-0.44), right = spoke(0.052,0.44)
            let fork = spoke(0.12,0.07)
            let p = spoke(0.241,-0.26), q = spoke(0.241,0.43)
            face(.chrome,left,p,fork)
            face(.chrome,p,spoke(0.241,-0.144),fork)
            face(.chrome,left,fork,right)
            face(.chrome,fork,q,right)
            face(.chrome,fork,spoke(0.241,0.336),q)
            face(.steel,(hub,outer),left,right)
            face(.steel,(hub,outer),right,spoke(0.052,2 * .pi/5-0.44))
            let bolt = hub+radial(a)*0.031
            let u = radial(a)*0.007, v = radial(a + .pi/2)*0.007
            face(.tire,(bolt-u,outer),(bolt-v,outer),(bolt+u,outer))
            face(.tire,(bolt-u,outer),(bolt+u,outer),(bolt+v,outer))
        }
    }

    mutating func doorTrim(side: Float, moving: Bool = false) {
        if moving {
            box(.charcoal,[-0.799,0.547,0.055],[0.062,0.594,1.13])
            box(.rust,[-0.765,0.647,0.055],[0.018,0.166,1.10])
            // Close the exposed edges of the cut bodywork.
            for z: Float in [-0.50,0.61] {
                box(.tire,[-0.816,0.525,z],[0.096,0.63,0.018])
            }
        } else {
            box(.charcoal,[side*0.799,0.547,-0.13],[0.062,0.594,1.56])
            box(.rust,[side*0.765,0.647,-0.135],[0.018,0.166,1.41])
        }
        box(.tire,[side*0.734,0.58,-0.086],[0.085,0.053,0.585])
        box(.chrome,[side*0.744,0.708,0.169],[0.03,0.019,0.153])
    }

    /// Fixed cockpit study in the same local frame as the exterior. Gauge
    /// needles rest against their stops while the vehicle is parked.
    mutating func cabin(includeSteeringWheel: Bool = true, splitDoor: Bool = false) {
        typealias P = HomePoint
        box(.tire,[0,0.207,0],[1.67,0.072,2.9])
        box(.charcoal,[0,0.555,0.793],[1.65,0.624,0.184])
        box(.charcoal,[0,0.738,0.607],[1.62,0.239,0.311])
        box(.rust,[0,0.672,0.446],[1.58,0.081,0.02])
        box(.chrome,[0,0.72,0.436],[1.57,0.005,0.009])
        box(.tire,[0,0.764,0.445],[1.57,0.049,0.024])
        for side: Float in [-1,1] {
            if splitDoor && side < 0 {
                box(.charcoal,[-0.799,0.547,-0.71],[0.062,0.594,0.4])
            } else {
                doorTrim(side: side)
            }
            box(.steel,[side*0.624,0.765,0.428],[0.012,0.044,0.012])
            box(.steel,[side*0.244,0.765,0.428],[0.012,0.044,0.012])
        }

        // Soft octagonal sections pinch in at the piping. Recline the
        // backrests without moving the lower anchor off the seat pan.
        func cushion(_ center: P, _ size: P, recline: Float = 0) {
            let corners: [SIMD2<Float>] = [[-0.78,-1],[0.78,-1],[1,-0.74],[1,0.74],
                                            [0.78,1],[-0.78,1],[-1,0.74],[-1,-0.74]]
            func vertex(_ i: Int, _ y: Float) -> P {
                let r = corners[i%8] * (y == 0 ? Float(1) : CoupeDriver.cushionTaper)
                return center + size * P(r.x,y,r.y) * 0.5 - P(0,0,y*recline)
            }
            for i in 0..<8 {
                for y: Float in [-1,0] {
                    let a = vertex(i,y), b = vertex(i,y+1)
                    let c = vertex(i+1,y+1), d = vertex(i+1,y)
                    triangle(.rust,a,b,c)
                    triangle(.rust,a,c,d)
                }
            }
            for i in 1..<7 {
                triangle(.rust,vertex(0,-1),vertex(i,-1),vertex(i+1,-1))
                triangle(.rust,vertex(0,1),vertex(i+1,1),vertex(i,1))
            }
        }
        for side: Float in [-1,1] {
            let x = side * abs(CoupeDriver.cushionCenter.x)
            box(.charcoal,[x,0.304,-0.145],[0.465,0.122,0.436])
            var pan = CoupeDriver.cushionCenter
            pan.x = x
            cushion(pan, CoupeDriver.cushionSize)
            cushion([x,0.746,-0.411],[0.52,0.664,0.166],recline:0.067)
            box(.steel,[x,1.08,-0.478],[0.103,0.066,0.021])
            cushion([x,1.166,-0.478],[0.244,0.173,0.142])
        }
        box(.rust,[0,0.377,-0.907],[1.32,0.233,0.427])
        box(.soil,[0,0.683,-1.129],[1.26,0.52,0.154])
        box(.charcoal,[0,0.397,0.045],[0.207,0.309,0.837])
        box(.soil,[0,0.572,-0.157],[0.202,0.075,0.386])
        box(.chrome,[0,0.557,0.176],[0.135,0.015,0.197])
        box(.tire,[0,0.569,0.176],[0.125,0.014,0.182])
        box(.steel,[0,0.6,0.186],[0.028,0.064,0.03])
        box(.charcoal,[0,0.637,0.186],[0.063,0.045,0.088])
        box(.tire,[-0.395,0.336,0.609],[0.105,0.065,0.03])
        box(.steel,[-0.265,0.341,0.61],[0.049,0.129,0.033])

        // Center display, climate controls and a roof-mounted mirror.
        box(.charcoal,[0,0.787,0.42],[0.299,0.189,0.049])
        box(.windscreen,[0,0.79,0.393],[0.276,0.159,0.01])
        for i in 0..<4 {
            let width: Float = [0.141,0.086,0.105,0.062][i]
            box(i == 0 ? .light : .steel,[-0.113+width/2,0.838-Float(i)*0.029,0.386],[width,0.006,0.005])
        }
        for x: Float in [-0.082,0.082] {
            box(.steel,[x,0.65,0.427],[0.041,0.043,0.035])
        }
        box(.tire,[0,1.333,0.158],[0.023,0.119,0.029])
        box(.charcoal,[0,1.261,0.158],[0.23,0.073,0.029])
        box(.windscreen,[0,1.261,0.141],[0.22,0.063,0.009])

        let driver: Float = -0.37
        box(.tire,[driver,0.79,0.437],[0.339,0.155,0.058])
        for side: Float in [-1,1] {
            let origin = P(driver+side*0.082,0.792,0.405)
            for tick in 0...12 {
                let angle = Float(tick-6)*0.39
                let radial = P(sin(angle),cos(angle),0)
                let cross = P(radial.y,-radial.x,0)*0.002
                let start = origin + radial*(tick%3 == 0 ? 0.047 : 0.055)
                let end = origin + radial*0.063
                let finish: HomeFinish = tick > 10 ? .tailLamp : .light
                triangle(finish,start-cross,end-cross,end+cross)
                triangle(finish,start-cross,end+cross,start+cross)
            }
            triangle(.rust,origin+P(0.004,-0.004,0),origin-P(0.039,0.039,0),origin+P(-0.004,0.004,0))
        }

        if includeSteeringWheel { steeringWheel(parked: true) }
        else { box(.charcoal,CoupeDriver.hub+[0,-0.031,0.107],[0.079,0.075,0.192]) }
    }

    // Keep the fixed column in the parked model's original draw order.
    mutating func steeringWheel(parked: Bool) {
        let hub = parked ? CoupeDriver.hub : .zero
        typealias P = HomePoint
        let axis = CoupeDriver.axis
        let up = simd_cross(axis, P(1,0,0))
        // Finer moving rim for the passenger camera. Preserve the parked mesh.
        let segments = parked ? 32 : 64
        let sides = parked ? 5 : 12
        func rim(_ i: Int, _ j: Int) -> (P,P) {
            let a = Float(i)*(2 * Float.pi/Float(segments)), b = Float(j)*(2 * Float.pi/Float(sides))
            let radial = P(cos(a),0,0) + up*sin(a)
            let n = radial*cos(b) + axis*sin(b)
            return (hub + radial*CoupeDriver.radius + n*CoupeDriver.tubeRadius,n)
        }
        for i in 0..<segments {
            for j in 0..<sides {
                let a = rim(i,j), b = rim(i+1,j), c = rim(i+1,j+1), d = rim(i,j+1)
                smooth(.tire,a.0,b.0,c.0,a.1,b.1,c.1)
                smooth(.tire,a.0,c.0,d.0,a.1,c.1,d.1)
            }
        }
        if parked { box(.charcoal,hub+[0,-0.031,0.107],[0.079,0.075,0.192]) }
        box(.steel,hub,[0.324,0.035,0.02])
        box(.steel,hub-up*0.099,[0.029,0.141,0.057])
        box(.charcoal,hub,[0.128,0.098,0.067])
        box(.chrome,hub-[0,0,0.036],[0.047,0.01,0.009])
    }
}
