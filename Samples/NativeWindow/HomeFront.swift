import Foundation
import simd

// Original street elevation, in metres. A deep porch links a screened stair bay
// to a long shaded bedroom window. The fixed sills are also the walking boundary.
extension HomeBuilder {
    mutating func frontage() {
        // The front door slides behind the solid section to its left.
        box(.walnut,[-2.08,1.6,5],[2.16,3.2,0.2],solid:true)
        box(.walnut,[1.38,1.6,5],[0.76,3.2,0.2],solid:true)
        box(.charcoal,[0,2.99,5.01],[2,0.42,0.2])
        box(.light,[0,2.86,5.13],[1.94,0.035,0.06])
        box(.limestone,[0,0.002,5.76],[3.12,0.028,1.52])
        box(.walnut,[0,3.01,5.88],[3.8,0.18,1.94], shade: true)
        box(.charcoal,[0,3.13,5.88],[3.9,0.09,2])
        for side: Float in [-1,1] {
            // A fixed overlapping reveal closes the zero-clearance seam between
            // the sliding panel and jamb. Leave the door's travel behind it.
            box(.charcoal,[side*1.005,1.39,5.091],[0.096,2.78,0.074])
            box(.brass,[side*1.04,1.44,5.153],[0.045,2.88,0.07])
            box(.charcoal,[side*1.35,1.52,5.19],[0.14,0.73,0.18])
            box(.light,[side*1.35,1.52,5.29],[0.078,0.59,0.035])
            box(.light,[side*1.18,2.902,5.87],[0.055,0.025,1.56])
        }

        // Off-centre two-storey masonry pier and a projecting timber lintel.
        box(.brick,[2.61,3.54,5.28],[1.70,7.08,0.75],solid:true, shade: true)
        box(.limestone,[2.61,7.12,5.28],[1.82,0.1,0.87])
        box(.plaster,[-2.31,6.66,5.83],[11.46,0.30,1.86], shade: true)
        box(.walnut,[-2.31,6.48,5.86],[11.42,0.07,1.76])
        box(.charcoal,[-2.31,6.81,6.76],[11.46,0.045,0.055])
        box(.plaster,[-7.81,4.93,5.79],[0.38,3.2,1.72])
        box(.plaster,[-2.29,3.43,5.83],[11.5,0.28,1.85], shade: true)
        box(.walnut,[-4.75,3.25,5.86],[6.46,0.08,1.76])
        box(.limestone,[-3.02,3.75,6.45],[9.36,0.45,0.44], shade: true)
        box(.soil,[-3.02,3.98,6.45],[9.15,0.025,0.35])
        box(.charcoal,[-3.02,4.40,6.39],[9.36,0.055,0.06])
        for i in 0..<10 {
            box(.charcoal,[-7.55+Float(i),4.17,6.39],[0.026,0.46,0.028])
        }
        // Shaded recesses with three-sided reveals and narrow mullions.
        func span(_ a: Float,_ b: Float,_ base: Float,_ bays: Int) {
            let x = (a+b)*0.5, width = b-a
            box(.plaster,[x,base+0.36,5],[width,0.72,0.2],solid:true)
            box(.plaster,[x,base+2.97,5],[width,0.46,0.2])
            box(.limestone,[x,base+0.725,5.09],[width,0.075,0.43])
            for y: Float in [0.80,2.71] {
                box(.charcoal,[x,base+y,5.04],[width,0.085,0.18])
            }
            for i in 0...bays {
                let u = a+0.045+(width-0.09)*Float(i)/Float(bays)
                box(.charcoal,[u,base+1.75,5.04],[0.078,2,0.16])
            }
            for edge in [a+0.13,b-0.13] {
                box(.linen,[edge,base+1.76,4.84],[0.26,2,0.095])
            }
        }
        span(-8,-3.16,0,4)
        span(-7.62,1.76,3.4,7)
        span(3.46,7.72,0,3)
        span(3.46,7.72,3.4,3)
        box(.limestone,[7.86,3.4,5.26],[0.28,6.8,0.72],solid:true)
        for i in 0..<12 {
            box(.walnut,[4.82+Float(i)*0.238,3.3,5.72],[0.092,6.36,0.29],solid:true)
        }
        for i in 0..<8 {
            box(.oak,[-1.18+Float(i)*0.208,4.98,6.12],[0.087,2.96,0.20])
        }
        for i in 0..<6 {
            box(.walnut,[-7.82+Float(i)*0.20,1.59,5.69],[0.084,3.18,0.20],solid:true)
        }
    }
}

// Architectural joinery and planting outside the walkable volume.
// Like the room dressing, these appear only in the playable raster scene.
extension HomeBuilder {
    mutating func facadeDetail() {
        // Twelve fixed ribs behind a bowed timber screen. Taper both ends
        // back to the supports, keeping the full projection above headroom.
        for i in 0..<12 {
            let t = Float(i)/11
            let x = 4.82 + 0.238*Float(i)
            let bow = 0.13 + 0.66*sin(.pi*t)
            let base: Float = 2.48 + 0.52*cos(.pi*t)
            var last: (HomePoint,HomePoint)?
            for j in 0...14 {
                let v = Float(j)/14
                let depth = 5.865 + bow*sin(.pi*v)
                let y = base + (6.47-base)*v
                let angle = -0.54*cos(.pi*t)
                let edge = HomePoint(cos(angle),0,sin(angle))*0.073
                let center = HomePoint(x,y,depth)
                let a = center-edge, b = center+edge
                if let (c,d) = last {
                    let n = simd_normalize(simd_cross(d-c,a-c))
                    let u = t*0.88, v0 = Float(j-1)/14
                    texturedTriangle(.oak,c,d,a,n,n,n,[u,v0],[u+0.09,v0],[u,v])
                    texturedTriangle(.oak,d,b,a,n,n,n,[u+0.09,v0],[u+0.09,v],[u,v])
                    // Side returns close the blade back to the vertical rib.
                    for (p,q,side) in [(c,a,Float(-1)),(d,b,Float(1))] {
                        let r = HomePoint(x+side*0.045,p.y,5.81)
                        let s = HomePoint(x+side*0.045,q.y,5.81)
                        func panel(_ a: HomePoint, _ b: HomePoint, _ c: HomePoint) {
                            let n = simd_normalize(simd_cross(b-a,c-a))
                            func uv(_ point: HomePoint) -> SIMD2<Float> {
                                [point.z-5.8,(point.y-base)/(6.47-base)]
                            }
                            texturedTriangle(.walnut,a,b,c,n,n,n,uv(a),uv(b),uv(c))
                        }
                        panel(r,side < 0 ? p : q,side < 0 ? q : p)
                        panel(r,side < 0 ? q : s,side < 0 ? s : q)
                    }
                }
                last = (a,b)
            }
        }
        // A shadow line and a radiused bullnose on the long balcony edges.
        for (y,z,x0,x1,sign) in [(Float(6.56),Float(6.76),Float(-8.04),Float(3.42),Float(1)),
                                  (3.34,6.755,-8.04,3.46,1),(3.23,-7,-5,5,-1)] {
            box(.charcoal,[(x0+x1)*0.5,y-0.038,z],[x1-x0,0.028,0.055])
            for j in 0..<10 {
                func normal(_ step: Int) -> HomePoint {
                    let a = (Float(step)*0.1-0.5)*Float.pi
                    return [0,sin(a),sign*cos(a)]
                }
                let n = normal(j), m = normal(j+1)
                let start = HomePoint(x0,y+0.086,z)
                let a = start + 0.10*n, b = start + 0.10*m
                let delta = HomePoint(x1-x0,0,0)
                if sign > 0 {
                    smooth(.cream,a,a+delta,b,n,n,m)
                    smooth(.cream,b,a+delta,b+delta,m,n,m)
                } else {
                    smooth(.cream,a,b,a+delta,n,m,n)
                    smooth(.cream,b,b+delta,a+delta,m,m,n)
                }
                triangle(.cream,start,a,b)
                triangle(.cream,start+delta,b+delta,a+delta)
            }
        }
        for i in 0..<10 {
            let x = -7.37+Float(i)*0.954 + 0.116*sin(Float(i)*4.2)
            if i != 2 && i != 7 {
                trailingPlant([x,4.018,6.68], sign:1, phase:Float(i)*7.82)
            }
            if i == 0 || i == 3 || i == 4 || i == 8 {
                trailingPlant([x+0.39,4.018,6.68], sign:1, phase:Float(i)*9.6+3)
            }
        }
        for side: Float in [-1,1] {
            box(.limestone,[side*3.96,3.88,-7.105],[1.74,0.236,0.22])
            box(.soil,[side*3.96,4,-7.105],[1.65,0.02,0.18])
            for i in -1...1 {
                let x = side*3.96+Float(i)*0.55
                trailingPlant([x,4.038,-7.22], sign:-1, phase:x*3)
            }
        }
    }

    private mutating func trailingPlant(_ root: HomePoint, sign: Float, phase: Float) {
        for shoot in 0..<6 {
            let f = Float(shoot), p = phase+f*2.4
            let count = 5+Int((6+3*cos(phase))*(1+sin(p)))
            var a = root + HomePoint((f-2.5)*0.066,-0.04,-0.165*sign)
            for j in 0..<count {
                let t = Float(j), s = p+t*2.39
                let b = root + HomePoint((f-2.5)*(0.076+0.003*t)+0.045*sin(p+t*0.62),
                    0.112*sin(min(.pi,t*0.58))-0.052*t,sign*(0.06+0.03*cos(s)))
                let w = HomePoint(0.007,0,0)
                triangle(.fern,a,b,a+w)
                triangle(.fern,b,b+w,a+w)
                let dir: Float = j.isMultiple(of:2) ? 1 : -1
                let tip = b + HomePoint(dir*(0.085+0.04*cos(s)),0.071*sin(s)-0.06,0.065*sign)
                let rib = (b+tip)*0.5+HomePoint(0,0.026,0.018*sign)
                let edge = HomePoint(0.015*dir,0.046,sign*0.024*sin(s))
                let color: HomeFinish = sin(s)>0.73 ? .straw : cos(p+t)>0 ? .reed : .fern
                if sign*dir > 0 {
                    triangle(color,b,tip,rib+edge)
                    triangle(color,b,rib-edge,tip)
                } else {
                    triangle(color,b,rib+edge,tip)
                    triangle(color,b,tip,rib-edge)
                }
                a = b
            }
        }
    }
}
