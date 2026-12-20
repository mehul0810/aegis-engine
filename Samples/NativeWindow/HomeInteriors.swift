import Foundation
import simd

extension HomeBuilder {
    // Sewn perimeter, two plump panels and a slight compression in the
    // middle. The weave stays in panel space even on the tilted pillows.
    mutating func pillow(_ finish: HomeFinish, _ center: HomePoint, _ size: HomePoint,
                         upright: Bool, lean: Float = 0, roll: Float = 0) {
        let rotation = simd_quatf(angle:lean,axis:[1,0,0]) * simd_quatf(angle:roll,axis:[0,0,1])
        func orient(_ p: HomePoint) -> HomePoint {
            rotation.act(upright ? p : HomePoint(p.x,p.z,-p.y))
        }
        let half = (upright ? size : HomePoint(size.x,size.z,size.y))*0.5
        let loose = finish != .weave || (!upright && lean != 0)
        let tip: Float = loose ? 0.908 : 0.955
        let top: Float = loose ? 0.928 : 0.991
        let seam: [SIMD2<Float>] = [
            [1,0],[0.985,0.69],[0.79,tip],[0,top],[-0.76,0.974],[-0.988,0.72],
            [-1,0],[-0.96,-0.78],[-0.74,-0.986],[0,-1],[0.76,-0.967],[0.985,-0.76]
        ]
        typealias Vertex = (point:HomePoint,normal:HomePoint,uv:SIMD2<Float>)
        func vertex(_ at: HomePoint,_ n: HomePoint) -> Vertex {
            let uv = SIMD2<Float>(at.x,at.y)*0.48 + SIMD2<Float>(repeating:0.5)
            return (center+orient(at*half),orient(simd_normalize(n)),uv)
        }
        func panel(_ a: Vertex,_ b: Vertex,_ c: Vertex) {
            if finish == .weave {
                texturedTriangle(finish,a.point,b.point,c.point,a.normal,b.normal,c.normal,a.uv,b.uv,c.uv)
            } else {
                smooth(finish,a.point,b.point,c.point,a.normal,b.normal,c.normal)
            }
        }
        let edge = seam.indices.map { i -> Vertex in
            let prev = seam[(i+seam.count-1)%seam.count], next = seam[(i+1)%seam.count]
            let tangent = (next-prev)*SIMD2<Float>(half.x,half.y)
            let pinch: Float = loose ? 0.092*sin(Float(i)*2.3+center.x) : 0
            return vertex(HomePoint(seam[i],pinch),[tangent.y,-tangent.x,0])
        }
        for side: Float in [-1,1] {
            let mid = vertex([0.023,-0.027,side],[0,0,side])
            let ring = seam.map { p -> Vertex in
                let r: Float = loose ? 0.751 : 0.866
                let height: Float = (loose ? 0.837 : 0.909) - 0.139*abs(p.x*p.y)
                let n = HomePoint(p.x*p.x*p.x,p.y*p.y*p.y,side*1.84)
                return vertex(HomePoint(p*r,side*height),n)
            }
            for k in seam.indices {
                let next = (k+1)%seam.count
                let i = side > 0 ? k : next, j = side > 0 ? next : k
                panel(mid,ring[i],ring[j])
                panel(ring[i],edge[i],edge[j])
                panel(ring[i],edge[j],ring[j])
            }
        }
    }

    // Horizontal rings describe a continuous, softened upholstery edge.
    mutating func cushion(_ finish: HomeFinish, _ center: HomePoint, _ size: HomePoint,
                          lean: Float = 0, roll: Float = 0) {
        let half = size * 0.5
        let stone = finish == .coffeeTop
        let edge: HomeFinish = stone ? .honedStone : finish
        let bevel = stone ? Float(0.029) : min(0.087, min(half.x, half.z)*0.56, half.y*0.76)
        let core = half - HomePoint(repeating:bevel)
        let rotation = simd_quatf(angle:lean,axis:[1,0,0]) * simd_quatf(angle:roll,axis:[0,0,1])
        func point(_ p: HomePoint) -> HomePoint { center + rotation.act(p) }
        // Project in furniture space so the weave leans with the cushions.
        // Give the narrow side panels their own coordinates rather than
        // collapsing the whole seam to a line on the top face.
        func uv(_ p: HomePoint, face: Int) -> SIMD2<Float> {
            let local = rotation.inverse.act(p-center) / size
            let offset: SIMD2<Float>
            switch face {
            case 0: offset = [local.z,-local.y]
            case 1: offset = [local.x,-local.z]
            default: offset = [local.x,-local.y]
            }
            return SIMD2<Float>(repeating:0.5) + offset * 0.96
        }
        var last = [(HomePoint,HomePoint)]()
        for level: Float in [-1,-0.5,0.5,1] {
            let vertical: Float = level < 0 ? -1 : 1
            let flat = abs(level) == 1
            var ring = [(HomePoint,HomePoint)]()
            for corner in 0..<4 {
                let x: Float = corner == 0 || corner == 3 ? 1 : -1
                let z: Float = corner < 2 ? 1 : -1
                for side in 0...1 {
                    let angle = Float(corner + side) * Float.pi / 2
                    let n = HomePoint(cos(angle),vertical * (flat ? 4 : 0.14),sin(angle))
                    let normal = simd_normalize(n)
                    let offset = HomePoint(core.x*x,core.y*vertical,core.z*z)
                    ring.append((point(offset + normal*bevel),rotation.act(normal)))
                }
            }
            for i in ring.indices {
                let j = (i+1)%ring.count
                let (a,na) = ring[i], (b,nb) = ring[j]
                if !last.isEmpty {
                    let (c,nc) = last[i], (d,nd) = last[j]
                    let orientation = rotation.inverse.act(na+nb)
                    let face = abs(orientation.x) > abs(orientation.z) ? 0 : 2
                    let ua = uv(a,face:face), ub = uv(b,face:face)
                    let uc = uv(c,face:face), ud = uv(d,face:face)
                    texturedTriangle(edge,c,a,b,nc,na,nb,uc,ua,ub)
                    texturedTriangle(edge,c,b,d,nc,nb,nd,uc,ub,ud)
                }
                if flat {
                    let mid = point([0,vertical*(core.y+bevel),0])
                    let up = rotation.act(HomePoint(0,vertical,0))
                    let ua = uv(a,face:1), ub = uv(b,face:1), um = uv(mid,face:1)
                    if level > 0 { texturedTriangle(finish,mid,b,a,up,nb,na,um,ub,ua) }
                    else { texturedTriangle(edge,mid,a,b,up,na,nb,um,ua,ub) }
                }
            }
            last = ring
        }
    }

    // A continuous quilt falls over both rails, with the foot end tucked
    // down and a second band turned back near the pillows.
    private static let quiltColumns = 11

    private static func quiltGrid(center: HomePoint, width: Float) -> [HomePoint] {
        let half = width*0.5
        let sections: [(Float,Float)] = [
            (-half-0.086,0.239),(-half-0.092,0.534),(-half-0.036,0.643),
            (-half*0.64,0.667),(-half*0.32,0.654),(0,0.689),
            (half*0.36,0.668),(half*0.72,0.71),(half+0.035,0.643),
            (half+0.09,0.53),(half+0.082,0.254)
        ]
        let folds: [(Float,Float)] = [
            (-2.089,-0.365),(-2.104,-0.118),(-2.048,-0.021),(-1.809,0.017),
            (-1.361,-0.006),(-1.086,0.049),(-0.749,-0.031)
        ]
        var grid = [HomePoint]()
        for (j, fold) in folds.enumerated() {
            let ring: [HomePoint] = sections.enumerated().map { i, section in
                let phase = Float(i)*4.03 + Float(j)*2.7
                let wave = 0.018*sin(phase)
                let hem = min(i,sections.count-1-i)
                let x = section.0 + (hem < 2 ? wave : 0)
                let y = section.1 + max(0.20-section.1,fold.1) + wave
                let z = fold.0 + (j < 2 ? 0.012 : 0.048)*cos(phase)
                return center + HomePoint(x,y,z)
            }
            grid.append(contentsOf:ring)
        }
        return grid
    }

    mutating func coverlet(_ accent: HomeFinish, center: HomePoint, width: Float) {
        let grid = Self.quiltGrid(center:center,width:width)
        drape(grid,columns:Self.quiltColumns) { row in
            row == grid.count/Self.quiltColumns-1 ? .cream : accent
        }
    }

    // Share area-weighted normals across both material boundaries and folds.
    private mutating func drape(_ grid: [HomePoint], columns: Int, stripe: (Int) -> HomeFinish) {
        var normals = [HomePoint](repeating:.zero,count:grid.count)
        var triangles = [(Int,Int,Int,HomeFinish)]()
        for j in 1..<(grid.count/columns) {
            let fabric = stripe(j)
            for i in 1..<columns {
                let a = (j-1)*columns + i-1
                triangles.append((a,a+columns,a+1,fabric))
                triangles.append((a+1,a+columns,a+columns+1,fabric))
            }
        }
        for (a,b,c,_) in triangles {
            let area = simd_cross(grid[b]-grid[a],grid[c]-grid[a])
            normals[a] += area
            normals[b] += area
            normals[c] += area
        }
        normals = normals.map { simd_normalize($0) }
        for (a,b,c,fabric) in triangles {
            smooth(fabric,grid[a],grid[b],grid[c],normals[a],normals[b],normals[c])
        }
    }

    // One narrow woven runner wraps over the foot of each quilt. Sample
    // its actual triangles including the diagonal across each pair of folds.
    private mutating func bedRunner(_ center: HomePoint, width: Float, border: HomeFinish) {
        let quilt = Self.quiltGrid(center:center,width:width)
        let rows: [Float] = [0.04,0.21,0.26,0.34,0.52,0.88,1,1.46,2,2.49,3,3.48,3.56,3.69]
        var cloth = [HomePoint]()
        for row in rows {
            let j = Int(row), v = row-Float(j)
            for i in 0...16 {
                let across = Float(i)*0.25
                let column = min(3,Int(across))
                let u = across-Float(column)
                let corner = j*Self.quiltColumns + column+3
                let a = quilt[corner], b = quilt[corner+1]
                let c = quilt[corner+Self.quiltColumns], d = quilt[corner+Self.quiltColumns+1]
                let anchor: HomePoint
                if u+v <= 1 { anchor = a + (b-a)*u + (c-a)*v }
                else { anchor = d + (c-d)*(1-u) + (b-d)*(1-v) }
                // Rotate the clearance vector through the convex foot edge.
                // Linear interpolation between up and forward loses depth here.
                let turn = min(1,max(0,(row-0.84)/1.64))*Float.pi/2
                let phase = across*5.7 + sin(row*1.4+across) + center.x
                let relief = 0.034 + 0.011*sin(phase) + 0.005*cos(phase*0.47+row)
                let fall = max(0,1-row)
                let stagger = 0.014*fall*cos(across*3.75)
                cloth.append(anchor + HomePoint(0,sin(turn)*relief+stagger,-cos(turn)*relief))
            }
        }
        throwWithFringe(cloth,border:border)
    }

    private mutating func sofaThrow() {
        // From the apron over the seat and into the crease below the back,
        // then up and around the shoulder. The hem hangs on a slight bias.
        let profile: [(Float,Float)] = [
            (0.154,-0.754),(0.194,-0.75),(0.213,-0.746),(0.232,-0.743),
            (0.27,-0.745),(0.392,-0.743),(0.453,-0.741),(0.517,-0.702),
            (0.547,-0.654),(0.554,-0.546),(0.556,-0.347),(0.575,-0.216),
            (0.671,-0.197),(0.786,-0.175),(0.906,-0.153),(1.008,-0.116),
            (1.052,-0.064),(1.058,0.079),(1.042,0.177),(0.951,0.253)
        ]
        var cloth = [HomePoint]()
        for (j,section) in profile.enumerated() {
            let t = Float(j)/Float(profile.count-1)
            for i in 0...16 {
                let u = Float(i)/16-0.5
                let ripple = 0.013*cos(u*27+sin(11*t)) + 0.004*sin(19*u-10*t)
                let bias = (0.087*u+0.032*sin(8*u))*max(0,1-3*t)
                let x = 3.32 + u*(0.475+0.044*sin(t*11)) - 0.131*t
                let y = section.0 + bias + (j < 6 ? 0 : ripple*0.51)
                cloth.append([x,y,section.1+ripple])
            }
        }
        throwWithFringe(cloth,border:.teal)
    }

    private mutating func throwWithFringe(_ cloth: [HomePoint], border: HomeFinish) {
        drape(cloth,columns:17) { row in
            row == 2 || row == 4 || row == 12 ? border : .cream
        }
        for i in 0..<16 {
            let a = cloth[i], b = cloth[i+1]
            let tip = (a+b)*0.5 + HomePoint(0.006*sin(Float(i)), -0.053+0.011*cos(Float(i)*1.4),-0.005)
            let w = HomePoint(0.006,0,0)
            triangle(.cream,a,b,tip-w)
            triangle(.cream,b,tip+w,tip-w)
        }
    }

    // Radius and height in metres, ordered from the foot to the lip.
    mutating func turned(_ finish: HomeFinish, _ center: HomePoint,
                         _ profile: [(Float,Float)], sides: Int = 12) {
        for i in 0..<sides {
            func offset(_ j: Int) -> HomePoint {
                let t = Float(j)*2*Float.pi/Float(sides)
                return [cos(t),0,sin(t)]
            }
            let a = offset(i), b = offset(i+1)
            func vertex(_ axis: HomePoint, _ k: Int) -> HomePoint {
                center + axis * profile[k].0 + HomePoint(0,profile[k].1,0)
            }
            for k in 1..<profile.count {
                let dr = profile[k].0-profile[k-1].0, dy = profile[k].1-profile[k-1].1
                let na = simd_normalize(a*dy-HomePoint(0,dr,0))
                let nb = simd_normalize(b*dy-HomePoint(0,dr,0))
                let l = vertex(a,k-1), r = vertex(b,k-1), u = vertex(a,k), v = vertex(b,k)
                smooth(finish,l,u,v,na,na,nb)
                smooth(finish,l,v,r,na,nb,nb)
            }
            let top = profile.count-1
            triangle(finish,center+[0,profile[top].1,0],vertex(b,top),vertex(a,top))
            triangle(finish,center+[0,profile[0].1,0],vertex(a,0),vertex(b,0))
        }
    }

    // The open side of both flights has a steel stringer and rail. Leave
    // the clear width defined by the stair walker (x = 6.23 ... 7.37).
    private mutating func stairFrames() {
        let members: [(Float,Float,Float,Float)] = [
            (6.14,-0.035,0.108,0.26),(7.46,-0.035,0.108,0.26),(6.085,1.025,0.068,0.064)
        ]
        for base: Float in [0,3.4] {
            func height(_ z: Float) -> Float { base + (3-z)*3.4/6 }
            for (x, rise, width, depth) in members {
                let high = rise > 0
                let front: Float = high ? 2.86 : 2.57
                let rear: Float = high ? -2.86 : -3.02
                let u = HomePoint(width*0.5,0,0)
                let v = HomePoint(0,depth*0.5,0)
                let top = HomePoint(x,height(rear)+rise,rear)
                let bottom = HomePoint(x,height(front)+rise,front)
                let ring = [u+v,v-u,-u-v,u-v]
                let finish: HomeFinish = high ? .brass : .charcoal
                for i in 0..<4 {
                    let a = ring[i], b = ring[(i+1)%4]
                    triangle(finish,top+a,top+b,bottom+a)
                    triangle(finish,bottom+a,top+b,bottom+b)
                }
                for i in 1...2 {
                    triangle(finish,top+ring[0],top+ring[i+1],top+ring[i])
                    triangle(finish,bottom+ring[0],bottom+ring[i],bottom+ring[i+1])
                }
            }
            for i in 0...8 {
                let z = Float(i-4)*12/17
                box(.charcoal,[6.085,height(z)+0.52,z],[0.032,1.02,0.032])
            }
        }
    }

    private mutating func bathDetails(_ side: Float, floor: Float) {
        let bowl = HomePoint(side*3.76,floor+0.94,1.88)
        turned(.ceramic,bowl,[(0.129,0),(0.225,0.131),(0.207,0.137),(0.105,0.034)])
        turned(.chrome,bowl,[(0.032,0.035),(0.034,0.04)])
        box(.chrome,[side*3.934,floor+1.27,1.88],[0.266,0.03,0.036])
        box(.chrome,[side*3.814,floor+1.231,1.88],[0.03,0.065,0.036])
        box(.brass,[side*3.432,floor+0.716,1.88],[0.064,0.022,0.621])
        let wc = HomePoint(side*2.21,floor+0.461,2.923)
        turned(.cream,wc,[(0.228,0),(0.234,0.032),(0.217,0.049)])
    }

    private mutating func bedside(_ center: HomePoint, width: Float, color: HomeFinish) {
        // Upholstered lumbar roll and a bank of narrow timbers inset between
        // the reading lamps. Everything stays inside the existing bed outline.
        bedRunner(center,width:width,border:color)
        let span = width*0.54
        for i in -4...4 {
            let x = span*Float(i)/9
            box(.soil,center+[x,0.982,-0.059],[span/13,0.424,0.034])
        }
        pillow(color,center+[0.028,0.798,-0.584],[span,0.371,0.235],upright:true,lean:0.262,roll:0.026)
    }

    private mutating func curtains(x: Float, base: Float, west: Bool = false) {
        // Folds widen toward the floor. Mirror each face for views from the deck.
        func position(_ u: Float, _ y: Float, _ depth: Float = 0) -> HomePoint {
            west ? [-7.705+depth,base+y,x-u] : [x+u,base+y,-4.767+depth]
        }
        box(.brass,position(0,2.928),west ? [0.086,0.031,0.594] : [0.594,0.031,0.086])
        for side: Float in [-1,1] {
            box(.charcoal,position(side*0.227,3.07),[0.021,0.26,0.021])
        }
        let steps = 32
        func pleat(_ i: Int, top: Bool) -> HomePoint {
            let t = Float(i)/Float(steps)
            let phase = 12*Float.pi*t
            let fold: Float = top ? 0.038 : 0.062
            let height: Float = top ? 2.92 : 0.049 + 0.013*cos(phase)
            return position((t-0.5)*(top ? 0.52 : 0.68),height,fold*cos(phase))
        }
        for i in 0..<steps {
            let a = pleat(i,top:false), b = pleat(i,top:true)
            let c = pleat(i+1,top:false), d = pleat(i+1,top:true)
            let edge = simd_normalize(simd_cross(c-a,b-a))
            let na = i == 0 ? edge : simd_normalize(simd_cross(c-pleat(i-1,top:false),b-a))
            let nb = i == steps-1 ? edge : simd_normalize(simd_cross(pleat(i+2,top:false)-a,d-c))
            smooth(.cream,a,c,b,na,nb,na)
            smooth(.cream,c,d,b,nb,nb,na)
            smooth(.cream,a,b,c,-na,-na,-nb)
            smooth(.cream,c,b,d,-nb,-na,-nb)
        }
    }

    private mutating func coffeeTableDetails() {
        // The stone crown is at 455 mm. Sink the feet just into it to avoid
        // a bright gap along the bevel when looking back from the deck.
        turned(.teal,[3.55,0.451,-1.92],[(0.079,0),(0.098,0.014),(0.093,0.019)])
        box(.cream,[2.65,0.477,-1.90],[0.414,0.032,0.293])
        box(.teal,[2.65,0.477,-2.045],[0.414,0.048,0.011])
        box(.rust,[2.68,0.531,-1.92],[0.329,0.005,0.259])
        box(.rust,[2.68,0.503,-1.92],[0.329,0.005,0.259])
        box(.rust,[2.68,0.517,-2.045],[0.329,0.03,0.011])
        box(.brass,[2.791,0.517,-2.052],[0.048,0.009,0.004])
    }

    mutating func teaService() {
        let tea = HomePoint(3.064,0.453,-2.087)
        turned(.ceramic,tea,[(0.056,0),(0.093,0.013),(0.096,0.019),(0.05,0.01)])
        turned(.cream,tea,[(0.031,0.01),(0.043,0.031),(0.048,0.097),(0.044,0.097),(0.041,0.085)])
        turned(.soil,tea,[(0.04,0.085),(0.041,0.086)])
    }

    private mutating func kitchenStems() {
        // Three arching stems in the narrow neck of the ceramic pitcher.
        let root = HomePoint(-3.76,1.348,-1.83)
        for i in 0..<3 {
            let angle = Float(i)*2.4
            let radial = HomePoint(cos(angle),0,sin(angle))
            let lateral = HomePoint(-radial.z,0,radial.x)
            let up = HomePoint(0,1,0)
            func joint(_ j: Int) -> HomePoint {
                let t = Float(j)/8
                return root + radial*(0.025+t*t*0.218) + up*(t*(0.56+0.072*Float(i))-0.174*t*t)
            }
            for j in 0..<8 {
                let p = joint(j), q = joint(j+1)
                let w = lateral*0.003
                triangle(.soil,p-w,p+w,q+w)
                triangle(.soil,p-w,q+w,q-w)
                if j == 0 { continue }
                let sign: Float = j.isMultiple(of:2) ? 1 : -1
                let length = 0.162 - Float(j)*0.008
                let tip = q + lateral*(length*sign) + radial*0.037 + up*0.035
                let ridge = (q+tip)*0.5 + up*0.026
                for edge: Float in [-1,1] {
                    let wing = ridge + radial*(edge*length*0.23) - up*0.014
                    let leaf: HomeFinish = j < 5 ? .fern : .reed
                    triangle(leaf,q,ridge,wing)
                    triangle(leaf,ridge,tip,wing)
                    triangle(leaf,q,wing,ridge)
                    triangle(leaf,ridge,wing,tip)
                }
            }
        }
    }

    mutating func dressInterior() {
        stairFrames()
        sofaThrow()
        coffeeTableDetails()
        kitchenStems()
        box(.suiteRug,[-4.6,3.409,-0.50],[3.25,0.018,2.64])
        // Slatted headwall fixed to the back of the suite headboard.
        // Leave both sides open for access to the wardrobe and en suite.
        box(.walnut,[-4.60,5.08,0.835],[2.146,3.04,0.061])
        for i in -12...12 {
            let x = -4.6 + Float(i)*0.085
            box(.oak,[x,5.59,0.782],[0.046,2,0.052])
        }
        box(.light,[-4.60,4.646,0.735],[2.04,0.025,0.039])
        for end: Float in [-1,1] { curtains(x:end*1.415,base:3.4,west:true) }
        // Wrap the square arm cores and soften the pile over their top seam.
        for x: Float in [1.4,4.8] {
            cushion(.weave,[x,0.535,-0.16],[0.231,0.433,1.062])
        }
        bathDetails(1,floor:0)
        bathDetails(1,floor:3.4)
        bathDetails(-1,floor:3.4)
        bedside([-4.6,3.4,0.78],width:2.05,color:.rust)
        bedside([-4.8,0,4.8],width:1.65,color:.teal)
        bedside([3.47,3.4,-2.8],width:1.05,color:.rust)

        // A framed relief on the solid partition behind the sofa. Successive
        // layers sit proud of the backing and are visible from the entry hall.
        box(.brass,[2.87,1.88,0.89],[2.12,1.19,0.058])
        box(.cream,[2.87,1.88,0.852],[2.055,1.126,0.025])
        let sun = HomePoint(2.49,2.06,0.83)
        for i in 0..<24 {
            func ray(_ n:Int) -> HomePoint {
                let a = Float(n)*Float.pi/12
                return sun + HomePoint(cos(a),sin(a),0)*0.265
            }
            triangle(.rust,sun,ray(i+1),ray(i))
        }
        for layer in 0..<3 {
            let tint: HomeFinish = [.brass,.teal,.charcoal][layer]
            let z = 0.818-Float(layer)*0.01
            func ridge(_ n:Int) -> HomePoint {
                let t = Float(n)/14
                let y = 1.93 - Float(layer)*0.16 + 0.116*cos(t*8+Float(layer)*2) + 0.04*sin(t*19)
                return [1.88+t*1.98,y,z]
            }
            for i in 0..<14 {
                let a = ridge(i), b = ridge(i+1)
                let c = HomePoint(a.x,1.36,z), d = HomePoint(b.x,1.36,z)
                triangle(tint,c,a,b)
                triangle(tint,c,b,d)
            }
        }
        for x: Float in [-5.4,-4.44,-3.48] {
            box(.charcoal,[x,2.8,-1.8],[0.016,0.8,0.016])
            turned(.brass,[x,2.25,-1.8],[(0.185,0),(0.178,0.034),(0.054,0.15),(0.033,0.2)])
            turned(.light,[x,2.23,-1.8],[(0.142,0),(0.155,0.023)])
        }
        // Flush hob, metal burner trim and a recessed oven in the end bay.
        box(.charcoal,[-3.91,0.932,-4.46],[1.04,0.023,0.63])
        for x: Float in [-4.14,-3.68] {
            for z: Float in [-4.61,-4.31] {
                turned(.steel,[x,0.944,z],[(0.127,0),(0.127,0.004)],sides:10)
                turned(.tire,[x,0.948,z],[(0.119,0),(0.119,0.004)],sides:10)
            }
        }
        box(.steel,[-3.52,0.47,-4.04],[0.618,0.72,0.042])
        box(.windscreen,[-3.52,0.418,-4.012],[0.547,0.49,0.024])
        box(.chrome,[-3.52,0.68,-3.977],[0.51,0.026,0.055])
        for x: Float in [-3.72,-3.32] { box(.charcoal,[x,0.757,-3.99],[0.055,0.055,0.07]) }
        for z: Float in [-0.105,0.051] {
            box(.chrome,[-6.817,1.32,z],[0.066,0.8,0.037])
        }
        // Small vessels and a tray keep the working end of the island clear.
        box(.brass,[-3.54,0.995,-1.79],[0.88,0.03,0.47])
        turned(.ceramic,[-3.76,1.01,-1.83],[(0.084,0),(0.122,0.14),(0.054,0.29),(0.051,0.35)])
        turned(.teal,[-3.35,1.01,-1.75],[(0.071,0),(0.167,0.09)])
        turned(.rust,[-3.37,1.10,-1.74],[(0.062,0),(0.079,0.04),(0.04,0.104)])
        // Frame the rear glazing without changing its sliding clearance.
        curtains(x:3.22,base:0)
        for side: Float in [-1,1] { curtains(x:side*1.99,base:3.4) }
        for i in 0..<4 {
            let z = -3.09 + Float(i)*1.04
            box(.brass,[3.15,0.026,z],[4.18,0.003,0.014])
        }
    }
}
