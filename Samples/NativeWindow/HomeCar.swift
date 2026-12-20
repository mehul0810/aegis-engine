import Foundation
import simd

extension HomeBuilder {
    /// An original two-door fastback in metres. The contact plane is y = 0
    /// and the nose points down +Z. The caller owns placement and collision.
    mutating func parkedCoupe() {
        typealias P = HomePoint
        let axle: Float = 1.34
        let offsets: [Float] = [-0.403,-0.382,-0.32,-0.21,0,0.21,0.32,0.382,0.403]
        var stations: [Float] = [-2.19,-2.12,-1.94]
        stations += offsets.map { $0-axle }
        stations += [-0.91,-0.74,-0.51,-0.44,-0.15,0.13,0.28,0.62,0.88]
        stations += offsets.map { $0+axle }
        stations += [1.95,2.12,2.19]

        func section(_ z: Float) -> [P] {
            let end = max(0, (abs(z)-1.83)/0.36)
            let wheel = abs(abs(z)-axle)
            let lip: Float = wheel > 0.39 ? 0.145 : 0.35 + sqrt(0.39*0.39-wheel*wheel)
            let width: Float = 0.885 + 0.054*exp(-3*wheel*wheel) - 0.148*end*end
            let belt: Float = 0.865 - 0.021*z - 0.112*end*end
            // Longer rear glass and a forward raked windshield meet the
            // roof tangentially. Separate the hood and fender highlights.
            let slope = z < -0.22 ? (-0.22-z)/1.33 : (z+0.22)/1.10
            let lift: Float = 0.51 * max(0, 1-pow(slope,1.7))
            let crown = belt + 0.04 + lift
            let edge = width - 0.112 - lift*0.296
            return [
                [0.65,lip,z], [width-0.034,lip,z],
                [width-0.007,lip+(belt-lip)*0.57,z],
                [width,belt-0.044,z], [width-0.037,belt-0.006,z],
                [width-0.058,belt,z], [edge+0.029,crown-0.029,z],
                [edge,crown-0.008,z], [edge*0.86,crown+0.009,z],
                [edge*0.48,crown+0.023,z], [0,crown+0.027,z]
            ]
        }
        let rails = stations.map(section)
        for side: Float in [-1,1] {
            let mirror = P(side,1,1)
            func vertex(_ i: Int, _ j: Int) -> (P,P) {
                let row = rails[i]
                let along = rails[min(i+1,rails.count-1)][j] - rails[max(i-1,0)][j]
                let across = j == 10 ? P(-1,0,0) : row[j+1] - row[max(0,j-1)]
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
                if rear.y > low.y { face(.tire,(low,out),(rear,out),(front,out)) }
                if front.y > high.y { face(.tire,(low,out),(front,out),(high,out)) }
                for j in 0..<10 {
                    var finish: HomeFinish = .paint
                    if j == 0 { finish = .tire }
                    if j == 4 && greenhouse { finish = .chrome }
                    if j == 5 && z > -1.13 && z < 0.62 {
                        finish = (-0.51 ... -0.44).contains(z) ? .tire : .windscreen
                    }
                    if j >= 7 && greenhouse && (z < -0.74 || z > 0.13) { finish = .windscreen }
                    let a = vertex(i,j), b = vertex(i,j+1)
                    let c = vertex(i+1,j+1), d = vertex(i+1,j)
                    face(finish,a,b,c)
                    face(finish,a,c,d)
                }
            }

            // End caps and a shallow front splitter. Keep the lights and
            // air intakes proud of the cap to prevent coplanar flicker.
            for i in [0,rails.count-1] {
                let row = rails[i]
                let hub = P(0,0.42,stations[i])
                for j in 0..<10 {
                    let a = row[j]*mirror, b = row[j+1]*mirror
                    if side*stations[i] > 0 { triangle(.paint,hub,a,b) }
                    else { triangle(.paint,hub,b,a) }
                }
            }
            func panel(_ m: HomeFinish, _ z: Float, _ coords: [SIMD2<Float>]) {
                let points = coords.map { P(side*$0.x,$0.y,z) }
                for i in 1..<(points.count-1) {
                    if z*side > 0 { triangle(m,points[0],points[i],points[i+1]) }
                    else { triangle(m,points[0],points[i+1],points[i]) }
                }
            }
            panel(.tire,2.202,[[0,0.195],[0.462,0.195],[0.38,0.466],[0,0.49]])
            panel(.tire,2.202,[[0.51,0.22],[0.72,0.24],[0.734,0.467],[0.59,0.421]])
            panel(.windscreen,2.204,[[0.304,0.562],[0.68,0.508],[0.756,0.66],[0.38,0.644]])
            panel(.headlamp,2.21,[[0.365,0.602],[0.702,0.575],[0.726,0.63],[0.416,0.625]])
            panel(.headlamp,2.21,[[0.643,0.548],[0.67,0.544],[0.702,0.575],[0.664,0.579]])
            panel(.chrome,2.21,[[0,0.478],[0.389,0.453],[0.397,0.469],[0,0.496]])
            panel(.tire,-2.202,[[0,0.568],[0.74,0.568],[0.73,0.712],[0,0.695]])
            panel(.tailLamp,-2.208,[[0,0.642],[0.732,0.617],[0.718,0.689],[0,0.673]])
            panel(.tire,-2.201,[[0,0.143],[0.68,0.143],[0.612,0.309],[0,0.308]])
            box(.chrome,[side*0.49,0.218,-2.211],[0.163,0.064,0.045])
            box(.tire,[side*0.904,0.184,0],[0.032,0.073,1.87])
            box(.chrome,[side*0.905,0.765,-0.367],[0.026,0.024,0.178])
            box(.tire,[side*0.894,0.933,0.47],[0.185,0.04,0.063])
            box(.paint,[side*0.973,0.982,0.45],[0.179,0.088,0.145])
            box(.chrome,[side*0.977,0.987,0.375],[0.146,0.062,0.011])

            for z in [-axle,axle] {
                // Revolve the tread, rounded shoulder, sidewall and rim.
                let profile: [(Float,Float)] = [(0.683,0.346),(0.87,0.35),(0.916,0.315),
                                                  (0.921,0.257),(0.924,0.235)]
                let center = P(side*0.914,0.35,z)
                let sideNormals: [Float] = [0,0.24,0.90,1,1]
                func radial(_ angle: Float) -> P { [0,cos(angle),sin(angle)] }
                func rim(_ angle: Float, _ j: Int) -> (P,P) {
                    let (x,r) = profile[j]
                    let n = radial(angle)
                    let nx = sideNormals[j]
                    let normal = P(side*nx,0,0) + n*sqrt(1-nx*nx)
                    return (P(side*x,0.35,z)+n*r,normal)
                }
                let outer = P(side,0,0)
                for i in 0..<20 {
                    let a = Float(i)*(.pi/10), b = Float(i+1)*(.pi/10)
                    for j in 0..<4 {
                        let m: HomeFinish = j == 3 ? .chrome : .tire
                        face(m,rim(a,j),rim(b,j),rim(b,j+1))
                        face(m,rim(a,j),rim(b,j+1),rim(a,j+1))
                    }
                    face(.tire,(center,outer),(rim(a,4).0,outer),(rim(b,4).0,outer))
                    let back = P(side*profile[0].0,0.35,z)
                    face(.tire,(back,-outer),(rim(b,0).0,-outer),(rim(a,0).0,-outer))
                }
                for i in 0..<10 {
                    let a = Float(i)*(.pi/5)
                    let tip = P(side*0.928,0.35,z)
                    let left = tip+radial(a+0.065)*0.244
                    let right = tip+radial(a+0.194)*0.244
                    let root = tip+radial(a-0.47)*0.066
                    face(.chrome,(root,outer),(left,outer),(right,outer))
                    face(.chrome,(tip,outer),(root,outer),(right,outer))
                }
            }
        }
        box(.tire,[0,0.141,0],[1.34,0.048,4.36])
        box(.tire,[0,0.157,2.196],[1.52,0.048,0.081])
        for y: Float in [0.246,0.304,0.362,0.42] {
            box(.chrome,[0,y,2.209],[0.78,0.009,0.012])
        }
    }
}
