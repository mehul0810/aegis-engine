import AegisCore
import Foundation
import simd

/// One compact radial lookup per detailed lab asset. Sample the actual head
/// and exposed skin first. The atlas contains distances in centimetres, not
/// pixels, and is independent of the hairstyle and camera.
struct CharacterScalp {
    typealias V = SIMD3<Float>
    static let center = V(0, 1, -7)
    private static let columns = 25, rows = 20
    private let radii: [Float]
    let collarDrop: Float

    private struct Triangle {
        let origin: V
        let tail: V
        let across: V
        let normal: V
        let plane: Float

        init(_ a: V, _ b: V, _ c: V) {
            origin = a
            tail = b - a
            across = c - a
            normal = simd_cross(tail, across)
            plane = simd_dot(normal, a)
        }

        func hit(_ ray: V) -> Float? {
            let along = simd_dot(ray, normal)
            guard abs(along) > 1e-7 else { return nil }
            let r = plane / along
            guard (5...14).contains(r) else { return nil }
            let q = simd_cross(origin, ray)
            let u = simd_dot(q, across) / along, v = -simd_dot(q, tail) / along
            guard u >= -1e-4, v >= -1e-4, u + v <= 1.0001 else { return nil }
            return r
        }
    }

    init?(model: CharacterLabAsset, eye: V, units: V) {
        guard model.detailed else { return nil }
        var triangles = [Triangle]()
        for (_, part) in model.bindings where part.mesh.materials[0].handle.rawValue <= 1 {
            let mesh = part.mesh
            let p = mesh.vertices.map { ($0.position - eye) / units - Self.center }
            for i in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = p[Int(mesh.indices[i])], b = p[Int(mesh.indices[i+1])], c = p[Int(mesh.indices[i+2])]
                guard max(a.y,b.y,c.y) > -8, max(a.x,b.x,c.x) >= -0.01 else { continue }
                guard triangles.count < 6_000 else { return nil }
                triangles.append(Triangle(a,b,c))
            }
        }
        var grid = [Float]()
        for y in 0..<Self.rows {
            let theta = Float(y) * .pi / 24
            for x in 0..<Self.columns {
                let phi = Float(x) * .pi / Float(Self.columns - 1)
                let ray = V(sin(theta) * sin(phi), cos(theta), sin(theta) * cos(phi))
                var radius: Float = 0
                for t in triangles {
                    if let r = t.hit(ray) { radius = max(radius, r) }
                }
                // Some lower rays pass through the ends of the neck or an
                // opening around the ears. Continue the last intact ring.
                if radius == 0 {
                    guard y >= 11 else { return nil }
                    radius = grid[grid.count - Self.columns] * 0.967
                }
                grid.append(radius)
            }
        }
        radii = grid
        // Fit the loose ends to the height of this particular garment.
        var top = eye.y - 14 * units.y
        for (_, part) in model.bindings where part.mesh.materials[0].handle.rawValue == 2 {
            for vertex in part.mesh.vertices { top = max(top, vertex.position.y) }
        }
        collarDrop = max(9.4, (eye.y - top) / units.y)
    }

    func radius(_ n: V) -> Float {
        let x = atan2(abs(n.x),n.z) * (Float(Self.columns - 1) / .pi)
        let y = min(Float(Self.rows - 1), acos(min(1,max(-1,n.y))) * (24 / Float.pi))
        let i = max(0,min(Int(x), Self.columns-2)), j = max(0,min(Int(y),Self.rows-2))
        let start = i + Self.columns * j
        func sample(_ k: Int) -> Float { radii[k] + (x-Float(i)) * (radii[k+1]-radii[k]) }
        let a = sample(start)
        return a + (y-Float(j)) * (sample(start + Self.columns)-a)
    }
}

/// Recomb the ACL3 cap and 1,060 existing tapered guides, preserving the
/// mesh partitions, UVs, vertex and triangle counts and joint bindings.
/// This is a fitted hairstyle, not a physical strand simulation.
struct CharacterHaircut {
    typealias V = SIMD3<Float>
    typealias Vertex = SceneMesh.Vertex
    typealias Trait = CharacterDesign.Trait

    enum Style: Int, CaseIterable {
        case fitted, crop, swept, knot, waves, coils, side, bob, rounded
        // Share the leading latitude in radians with the contact shader.
        var latitude: Float { self == .rounded ? 1.081 : 0.983 }
        var label: String {
            switch self {
            case .fitted: "Original cut"
            case .crop: "Close crop"
            case .swept: "Swept back"
            case .knot: "High bun"
            case .waves: "Long layers"
            case .coils: "Soft curls"
            case .side: "Side part"
            case .bob: "Bob with fringe"
            case .rounded: "Rounded curls"
            }
        }
    }

    private var layered: Bool { style == .waves || style == .side || style == .bob }
    private var curly: Bool { style == .coils || style == .rounded }
    let style: Style
    let map: CharacterScalp
    let sculpt: CharacterSculpt
    let units: V
    let length: Float
    let wave: Float
    let across: Float
    let fringe: Float
    let volume: Float

    private var center: V { CharacterScalp.center }
    private func ease(_ x: Float) -> Float {
        let t = max(0,min(1,x))
        return t*t*(3-2*t)
    }

    // Latitude from the crown. Recede at the temples, leave a narrow peak
    // above each ear and follow the occiput instead of a horizontal band.
    private func border(_ a: Float) -> Float {
        let f = abs(atan2(sin(a),cos(a)))
        let temple = ease((f-0.57)/0.66), neck = ease((f-1.74)/0.53)
        let peak = 0.039*cos(5*a+0.3*across) + 0.017*sin(11*a)
        let hairline = 0.013*sin(23*a+across) + 0.006*cos(37*a+fringe)
        let front = style.latitude + 0.086*fringe + peak + hairline + 0.027*sin(3*a+across)
        return front + (1.54-front)*temple + 0.55*neck
            + 0.137*exp(-pow((f-1.30)/0.12,2)) - 0.078*exp(-pow((f-1.60)/0.14,2))
    }

    private func direction(_ a: Float, _ t: Float) -> V {
        V(sin(a)*sin(t),cos(t),cos(a)*sin(t))
    }

    private func world(_ offset: V) -> V {
        sculpt.move(sculpt.eye + (center + offset) * units, hair: false)
    }

    // Occupied volume beneath the loose guides. Evaluate in the same
    // frame for both the lining and overlapping foundation ribbons.
    private func bulk(_ n: V, _ borderDistance: Float) -> Float {
        let crown = ease((n.y+0.05)/0.94)
        let base = ease(borderDistance/0.38)
        let scale = 1 + 0.26*volume + 0.16*length
        switch style {
        case .swept:
            let forelock = ease((n.z + 0.46)/0.94)*crown
            let drift = 0.11*sin(17*n.x + 4*n.y + 3.6*n.z) + 0.08*cos(25*n.z + 6*n.y)
            return base*scale*(0.44+1.56*forelock+0.31*crown+drift)
        case .coils, .rounded:
            // Follow the larger curl clusters with the undercoat so the
            // smaller ringlets break up a dense silhouette at grazing angles.
            let a = 13*n.x - 7*n.z + wave
            let b = 11*n.z + 12*n.y
            let cluster = 0.20*cos(a)*sin(b) + 0.08*cos(2*b+a) + 0.07*sin(2*a-b)
            if style == .rounded {
                let fullness = 3.08 + 0.50*volume + 0.65*length
                // Ease into the outer curl mass over a broad band above
                // the temples. Keep the nape closer to the hairline.
                let nape = ease(-n.z)*ease((0.45-n.y)*1.85)
                return ease(borderDistance/0.49)*(fullness+0.55*crown+cluster-1.16*nape)
            }
            // A shorter taper below the crown leaves the sides cropped.
            let top = ease((n.y-0.18+0.16*n.z+0.14*n.x*across)/0.65)
            let back = ease((-n.z-0.20)/0.57)*ease((0.44-n.y)/0.53)
            return base*scale*(0.42+0.54*back+1.23*top+cluster*(0.30+0.70*top))
        case .waves, .side, .bob:
            return base*scale*(0.54+0.58*crown)
        case .knot: return base*scale*(0.19+0.15*crown)
        default: return base*scale*(0.16 + 0.13*crown)
        }
    }

    private func depth(_ n: V) -> Float {
        border(atan2(n.x,n.z))-acos(min(1,max(-1,n.y)))
    }

    // Compress the source shell beneath the new groom. A strictly increasing
    // radius and latitude keep separate layers from collapsing into one.
    func lining(_ mesh: SceneMesh) -> [Vertex] {
        var fitted = mesh.vertices.map { v in
            let q = (v.position - sculpt.eye) / units - center
            let radius = simd_length(q)
            let a = atan2(q.x,q.z)
            let t = atan2(simd_length(SIMD2(q.x,q.z)),q.y)
            let end = max(0.54, border(a) - (layered ? 0.18 : 0.12))
            let latitude = end * tanh(t / end)
            let n = direction(a, latitude)
            let inset: Float = curly ? 0.88 : (layered ? 0.27 : 0.14)
            let thickness = bulk(n,depth(n))
            let r = map.radius(n) + 0.11 + thickness - min(inset,thickness*0.62) + 0.026*(radius-9)
            return Vertex(position: world(n*r), normal: simd_normalize(n / units), uv: v.uv)
        }

        // A folded triangle on the shell can become flat when
        // compressed. Keep six micrometres of its original signed bend.
        // Move UV twins together and leave validation to the usual edit.
        var shifts = [V: V]()
        for i in stride(from: 0, to: mesh.indices.count, by: 3) {
            var a = Int(mesh.indices[i]), b = Int(mesh.indices[i+1]), c = Int(mesh.indices[i+2])
            let ab = fitted[b].position - fitted[a].position
            let ac = fitted[c].position - fitted[a].position
            guard simd_length_squared(simd_cross(ab,ac)) < 1e-9 else { continue }
            let x = simd_length_squared(ab), y = simd_length_squared(ac)
            let z = simd_length_squared(ac-ab)
            if x > y && x >= z { swap(&b,&c) }
            else if z > y { swap(&a,&b) }
            let edge = fitted[c].position - fitted[a].position
            guard simd_length_squared(edge) >= 0.01 else { continue }
            let mid = mesh.vertices[b]
            let source = simd_normalize(mesh.vertices[c].position - mesh.vertices[a].position)
            let offset = mid.position - mesh.vertices[a].position
            let bend = simd_dot(mid.normal, offset - source * simd_dot(offset,source))
            guard abs(bend) >= 0.0006, shifts[mid.position] == nil else { continue }
            let axis = simd_normalize(edge), normal = fitted[b].normal
            let outward = normal - axis * simd_dot(normal,axis)
            guard simd_length_squared(outward) > 0.01 else { continue }
            let direction = simd_normalize(outward)
            let present = simd_dot(direction, fitted[b].position - fitted[a].position)
            let correction = (bend > 0 ? 0.0006 : -0.0006) - present
            if abs(correction) <= 0.001 { shifts[mid.position] = direction * correction }
        }
        if !shifts.isEmpty {
            for (i, v) in mesh.vertices.enumerated() {
                guard let delta = shifts[v.position] else { continue }
                let f = fitted[i]
                fitted[i] = Vertex(position: f.position + delta, normal: f.normal, uv: f.uv)
            }
        }
        return fitted
    }

    private struct Guide {
        let id: Int
        let angle: Float
        let u: Float
        let noise: Float
        let latitude: Float
        let phase: Float
        let detail: Bool

        init(_ id: Int) {
            self.id = id
            // Independent of draw order, process hash seeds and material.
            var x = UInt32(id) &* 747796405 &+ 2891336453
            func random() -> Float {
                x = 1664525 &* x &+ 1013904223
                var mixed = (x ^ (x >> 16)) &* 0x7feb352d
                mixed = (mixed ^ (mixed >> 15)) &* 0x846ca68b
                return Float((mixed ^ (mixed >> 16)) >> 8) / 16777216
            }
            u = random()
            noise = random() * 2 - 1
            phase = random() * 2 * .pi
            latitude = sqrt(random())
            let j = id < 288 ? Float(id) / 288 : Float(id-288) * 0.61803399
            angle = 2 * .pi * (j - floor(j)) + noise*0.008
            detail = id >= 288 && id % 4 == 0
        }
    }

    private func unit(_ v: V, _ fallback: V) -> V {
        let square = simd_length_squared(v)
        return square > 1e-9 ? v / sqrt(square) : fallback
    }

    // Sweep adjacent locks along a common part. The moving layer, the
    // crown and the baby hairs all start in this direction.
    private func parting(_ a: Float) -> Float {
        let angle = atan2(sin(a),cos(a))
        let front = 1 - ease((abs(angle)-0.53)/0.91)
        switch style {
        case .side, .waves, .bob:
            let ridge = style == .side ? 0.38 + 0.46*across : 0.23*across
            return front * 0.51 * tanh(3.2*(angle-ridge)) - 0.075*sin(angle)
        case .swept: return front * (0.38*across + 0.13)
        case .coils, .rounded: return 0.25*sin(5*angle+across)
        default: return 0.07*across + 0.068*sin(2*angle)
        }
    }

    private func arc(_ g: Guide, _ t: Float) -> (V,V) {
        let a = g.angle, theta = border(a)
        let wiggle = sin(g.phase+6*t)
        let layer = g.u + (g.detail ? 0.3 : 0)
        // The first layer overlaps around the whole circumference. Stagger
        // roots and vary their lift through the first few millimetres.
        if g.id < 288 {
            let rise = (layered ? 0.21 : 0.24) + 0.061*volume + 0.077*layer
            let flow = parting(a)
            let curl = 0.090*sin(6*a+0.7) + 0.028*sin(17*a) + 0.026*g.noise
            let outward: Float = layered ? 0.99 : 0.64
            let angle = a + (flow*outward + curl)*sin(.pi*t) + (0.31+0.18*across)*t*t
            let transition = (0.021 + g.u*0.021)*sin(8*a+0.39) + 0.037*g.noise - 0.053
            let latitude = (theta + transition)*(1-t) + 0.024*t
            let swirl = direction(angle, latitude) + V(0.14*across,0,-0.29)*t*t
            let lock = curly ? 0.029*sin(g.phase+7*t)*sin(.pi*t) : 0
            let n = unit(swirl + V(cos(a)*lock,0,-sin(a)*lock),[0,1,0])
            // With a tall curl even a root slightly inside the hairline
            // can start above the skin. Seat the leading layer before
            // following the volume of the underlying locks.
            let lift = -0.066 + ease(t*8.6)*(rise + 0.041*wiggle + bulk(n,depth(n)))
            return (n*(map.radius(n)+lift),n)
        }
        // Fine, irregular roots break up the leading edge. Stagger the
        // projected lengths to avoid ending every strand at a common line.
        if g.id < 492 {
            let azimuth = 1.58 - 3.16*(a/(2 * .pi))
            let root = border(azimuth) + 0.059*g.u + 0.031*g.noise
            let drift = parting(azimuth)+0.072*g.noise+0.081*sin(8*azimuth+1.1)
            let phi = azimuth + drift*sin(1.32*t) + 0.023*wiggle + 0.028*sin(3.85*t+g.phase)
            let n = direction(phi,root-(0.16+0.22*g.u)*t)
            let rise = -0.055 + (0.26+0.12*g.noise)*ease(2.16*t) + (0.029*wiggle + bulk(n,depth(n)))*ease(t*5)
            return (n * (map.radius(n)+rise),n)
        }
        if style == .bob && g.id >= 908 { return bangs(g,t) }
        if layered { return layers(g,t) }
        if style == .knot && g.id >= 796 { return bun(g,t) }

        let fraction = g.id < 583 ? 0.872 + 0.052*g.noise : 0.934*g.latitude
        let root = direction(a,theta*fraction)
        let lip = max(0,root.z)
        let arc = sin(.pi*t)
        let amount = ease(t*7)
        if curly {
            // Curl round a combed axis tangent to the head. The inward
            // half of each turn sinks into the clump instead of hovering
            // as a complete ring above the lining.
            // Turn upwards at the nape. A backward comb direction
            // there would send the outside of a loop into the neck.
            let back = ease((-root.z-0.28)/0.55) * ease((0.61-root.y)/0.77)
            let comb = V(0.36*across,0.43+0.61*back,-1+0.78*back)
            let along = unit(comb - root*simd_dot(root,comb), [1,0,0])
            let sideways = simd_cross(root,along)
            let twist = 7.8*root.x + 8.2*root.z + 4*root.y + 0.83*g.noise
            let tight = style == .rounded
            let turn = twist + t*((tight ? 7.42 : 6.39) + 1.26*wave + g.noise*1.17)
            let loop = ((tight ? 0.47 : 0.64)+0.13*length+0.16*wave) * (0.72+0.43*layer)
            // Keep moving along the curl axis even on a tight loop.
            // Changing speed too quickly here folds adjacent strips.
            let forward = t*(0.34+0.056*length+0.042*g.noise) + 0.014*sin(turn*0.71)
            let n = unit(root + forward*along + 0.12*loop*sin(turn)*sideways,root)
            let height = 0.19 + 0.16*volume + 0.12*length + 0.33*layer
            let clump = loop*(0.50*cos(turn) + 0.083*sin(turn+g.phase))
            let cushion = bulk(n,depth(n))
            let ripple = height*(0.48+0.52*arc) + clump
            let lift = cushion - 0.04 + amount*max(-0.32*cushion,ripple)
            let normal = unit(n+sideways*(sin(turn)*0.58)-along*(0.26*cos(turn)),n)
            return (n*(map.radius(n) + lift),normal)
        }

        let swept = style == .swept
        let tied = style == .knot
        let quiff = swept ? lip : 0
        let turn = (0.38*across + 0.058*wave*wiggle + 0.085*g.noise) * t
        var n: V
        if tied {
            let along = V(0.09*across,0.69,-0.74)
            let path = root*(1-t) + along*t + arc*V(0,0.15,0)
            n = unit(path+V(turn*arc,0,0),root)
        } else {
            let reach = (swept ? 1.01 : 0.43) + length*0.18 + 0.14*g.noise
            var comb = V(turn + 0.10*sin(9*a),0.58+0.57*lip,-0.95)
            // At the crown the comb can point straight out of the head.
            // Part these locks towards their own side of the whorl so
            // the strand keeps advancing even when its lateral sweep turns.
            if root.z < -0.54, abs(root.x) < 0.60 {
                let meridian = simd_normalize(V(0,-root.z,root.y))
                let drift = simd_dot(meridian,comb)
                let blend = ease((0.60-abs(root.x))/0.28)
                let extra = max(0,0.20-abs(drift))*blend
                comb += meridian * (drift < 0 ? -extra : extra)
            }
            n = unit(root + t*reach*comb,root)
        }
        let height = (swept ? 0.31 : 0.22) + 0.11*volume + (tied ? 0.13 : 0.31)*layer
        let lock = quiff * (0.52 + 0.26*length + 0.21*fringe + 0.12*wave*wiggle)
        let flyaway = (g.detail ? 0.19 : 0.041)*arc
        let strand = height*(0.62+0.31*arc)+0.083*wiggle*(wave+0.8)
        let lift = -0.06 + bulk(n,depth(n)) + amount*strand + lock*arc + flyaway
        return (n*(map.radius(n)+lift),n)
    }

    private func bun(_ g: Guide, _ t: Float) -> (V,V) {
        let longitude = g.angle + 1.24*t + 0.21*sin(t*7+g.phase)
        let latitude = t * (3.8+g.u*0.4) - 0.35
        let w = sin(latitude)
        let n = V(w*sin(longitude),-cos(latitude),w*cos(longitude))
        let size = 3.04 + 0.54*volume + 0.33*length + g.noise*0.36
        let p = V(1.56*across,10.68+0.48*length,-6.96)
        let point = p + size * n * V(1.18,1,1.10)
        // Flatten the underside against the dressed head. Keep a
        // positive radius derivative through the transition so adjacent
        // winding guides never collapse onto a single circle.
        let ray = simd_normalize(point)
        let contact = map.radius(ray)+0.30
        let separation = simd_length(point)-contact
        let clearance = 0.5*(separation+sqrt(separation*separation+0.14))
        return (ray*(contact+clearance),n)
    }

    // The shorter frontal section travels forward from the crown,
    // rounds the frontal bone and ends above the moving brow.
    private func bangs(_ g: Guide, _ t: Float) -> (V,V) {
        let w = 2 * (Float(g.id-908) + 0.43*g.noise) / 151 - 1
        // Overlapping layers share a curved flow. Float just the fine ends
        // beyond the lower edge instead of cutting every guide to length.
        let group = 0.35*sin(11*w+across) + 0.30*cos(21*w+0.76)
        let flyaway = g.detail ? Float(0.048) : 0
        let slant = 0.106*sin(3.9*w+across) + 0.067*across
        // Join the curved outer fringe to the locks above the temples.
        // Comb into sections with staggered ends, including fine tips
        // that cross between tufts instead of a straight row of teeth.
        let wing = ease((abs(w)-0.52)*2.14)
        let slide = 0.11*across + (0.43+0.12*volume)*w
        let drift = (0.094-0.16*across)*sin(0.84 * .pi*t)
        let turn = (0.77+0.073*wave+0.24*wing)*w + 0.061*group + 0.025*g.noise + slant
        let angle = slide + (turn-slide)*ease(t) - drift*(1-0.55*wing)
        let curtain = 0.19*w*w + 0.085*group - 0.089*g.u + flyaway
        let end = 1.374 + 0.058*fringe + 0.024*length + curtain
        let latitude = 0.27+0.18*g.u
        let n = direction(angle,latitude + t*(end-latitude+0.025*g.noise))
        let fall = ease((t-0.30)/0.63)
        let arc = sin(0.85 * .pi*t)
        let height = 0.89+0.37*g.u+0.17*volume+0.16*group
        let lift = bulk(n,depth(n))*(1-fall) + arc*height + fall*(0.15+0.17*g.u)
        let radius = map.radius(n) + lift
        return (n*radius,n)
    }

    private func layers(_ g: Guide, _ t: Float) -> (V,V) {
        let side: Float = g.angle < .pi ? 1 : -1
        let section = abs(g.angle / .pi - 1)
        // Overlap shorter, face-framing layers at the part. Their ends
        // turn in at the cheek rather than opening a gap behind the ear.
        let front = g.id < 574
        let f = front ? 0.84+0.16*section : section
        let forward = ease((f-0.65)/0.35)
        let long = style == .waves
        let bob = style == .bob
        let part: Float = long || bob ? across*0.20 : 0.24 + 0.31*across
        let ridge = (f-0.55) * 2.095 + 0.069*g.noise
        // Overlap both banks of the part along a wandering root line.
        // Offset lift and curl to break up straight rows in the highlights.
        let bendAtPart = 0.047*sin(4.2*ridge) + 0.023*cos(11*ridge+across)
        let start = part + 0.11*g.noise - (0.081+0.112*g.u)*side + bendAtPart
        let root = unit(V(start,cos(ridge),sin(ridge)),[0,1,0])
        let phase = 16.8*f + g.noise*0.64 + side
        // Spend a little more length rounding the wider side of a part.
        // Cross the temple smoothly before settling into a hanging curve.
        let split = (long ? Float(0.51) : 0.59 - 0.10*side*part) + 0.035*g.noise
        let delta = t - split
        let linear = 0.5*(delta + sqrt(delta*delta + 0.019))
        let s = max(0,(t-linear)/split)
        // Let the short roots clear the lining before moving away from
        // the part. The two sides overlap in the first centimetre.
        let u = s * (0.58+0.42*ease(2.1*s))
        let v = linear/(1-split)
        let loose = (g.detail ? 0.81 : 0.26) * g.noise
        // Tuck the short side of the part behind the ear. The longer
        // side can still hang in front of the cheek, unlike a centred bob.
        let tucked: Float = style == .side && side > 0 ? ease((f-0.45)/0.47) : 0
        let fringeTurn = bob ? 0.19*ease((f-0.84)/0.16) : 0
        let angle = .pi - f * (2.06 + 0.12*fringe) + g.noise*0.061 - (front ? 0.14 : 0)
        let target = direction(side*(angle+0.81*tucked-fringeTurn),1.51 - forward*0.06)
        let arc = sin(.pi*u)
        let parting = V(side * 0.133*arc,(front ? 0.112 : 0.155)*arc,(front ? 0.021 : -0.04)*arc)
        let axis = unit(root*(1-u) + target*u + parting,[0,1,0])
        let thickness = 1.36 + 0.44*volume + 1.12*g.u + 0.33*loose
        let ripple = sin(phase + 2.14*u + 6.4*v)
        let layer = sin(phase*2.39 + 3*v + g.noise)
        let bed = bulk(axis,depth(axis))
        let roll = (long ? 0.13 : 0.31)*forward*arc*(1-side*part)
        let reach = ease(t*4.35)
        let texture = (0.19+0.14*wave)*ripple*ease(t*3.5)
        let lead = forward*(0.25+0.53*g.u)*sin(.pi*u)*ease(9*t)
        let bank = 0.19*sin(12*ridge+side) + 0.11*g.noise
        let crown = (0.32+0.34*g.u+bank)*ease(t*9)*(1-ease(t*3.6))
        let lift = bed*(1-reach) + thickness*reach + texture + roll + lead + crown
        // At the ear, a ray can change from skin to the helix between
        // neighbouring samples. Round the loose lengths over both.
        let overEar = ease((u-0.30)*1.67)*ease((abs(axis.x)-0.44)*2.28)
        let r = map.radius(axis)
        let clearance = r + overEar*(7.79-r)
        var p = axis * (clearance + lift)
        let span = (long ? Float(18.45) : 9.94) + length*1.96 + 0.93*loose - 1.57*tucked
        let shaped = span + forward*(1.18*fringe - 0.92) + g.noise*1.11 - 1.18*g.u - (front ? 1.95 : 0)
        var fall = bob ? 11.51 + length*1.99 + 1.84*forward + g.noise*0.58 : shaped
        if bob {
            // The curled tips turn toward the neck. Limit the whole
            // length before bending, leaving the two face-framing
            // sections longer where they clear the front of the shirt.
            let tier = 0.30*g.noise + 0.19*sin(2*phase) - 0.16*g.u
            let nape = map.collarDrop - 1.43 + 0.58*length + tier
            let hem = nape + 4.34*ease((f-0.71)/0.27)
            fall = min(fall, hem)
        }
        if long {
            // Cut the side layers to length before bending the guide.
            // Guide-relative lengths leave the last spans pointing down.
            let frontDrop = ease((f-0.69)/0.20)
            let rearDrop = ease((0.40-f)/0.22)
            let tier = 0.66*sin(phase*1.42) + 0.68*g.noise - 0.64*g.u
            let hem = map.collarDrop - 1.62 + tier + 0.81*length
            let reach = hem + 4.61*rearDrop + 6.30*frontDrop
            fall = min(shaped+0.24, reach)
        }
        let curl = ((long ? 1.02 : 0.68)+0.55*wave) * v
        let tail = (long ? Float(0.48) : 0.34) * ease(v)
        let bend = (bob ? 1.62 : front ? 0.97 : 0.68)*v*v*v
        let flick = long ? (0.62+0.30*wave)*sin(5.6*v+side)*v : 0
        p.x += side*(v*0.47 + curl*ripple - bend + tail*layer + flick) + v*0.24*across
        p.y -= (fall + 0.64*layer)*v
        p.z += curl*cos(phase+5.88*v) + v*(1.11*forward - 0.28 - 1.18*tucked) + tail*layer
        if long {
            // Round the back over the nape earlier. The ends descend
            // behind the collar instead of turning out in a flat fan.
            let rear = ease((0.54-f)/0.25)
            let shoulder = ease((v-0.10)/0.72)
            let nape = (2.17+0.26*layer)*shoulder - 0.74*ease((v-0.49)/0.53)
            p.z -= rear*nape
            p.z += ease((f-0.69)/0.21) * shoulder * (0.93+0.12*layer)
            // Below the ears the loose outer layers settle inward.
            // Follow the inner curtain over the collar and keep the
            // existing clearance on short locks nearest the skin.
            let drape = ease((v-0.19)/0.64)
            let outer = max(0,side*p.x-7.24)
            p.x += side*drape*(0.22+0.14*ripple-0.48*outer)
        }
        let normal = unit(axis + V(0.083*sin(phase+v*7),0.13*ripple,0.11*cos(phase+4*u)),axis)
        return (p,normal)
    }

    // The weather and conversation rigs retain the same guide bone.
    // Recompute its share after recombing. Cap, roots and knot are fixed
    // to the head. Each pair of ribbon edges moves as a unit.
    func motion(_ binding: SkinBinding, first: Int) throws -> [SkinBinding.Influences]? {
        let correction = CharacterLabAsset.PerformanceJoint.hair.rawValue
        let head = 4
        let moving = binding.skeleton.joints.indices.contains(correction)
        guard !moving || binding.skeleton.joints[correction].parentIndex == head else {
            throw CharacterLabAsset.Failure.invalidPack
        }
        let ribbons = binding.mesh.materials[0].handle.rawValue == 6
        var output = [SkinBinding.Influences]()
        for (i, row) in binding.influences.enumerated() {
            guard row.weights.indices.allSatisfy({ j in
                let bone = Int(row.jointIndices[j])
                return row.weights[j] == 0 || bone == head || (moving && bone == correction)
            }) else { throw CharacterLabAsset.Failure.invalidPack }
            if !moving { continue }
            let id = first + i/34
            let t = Float(i%34/2)/16
            let weight: Float
            if !ribbons || id < 492 || style == .knot {
                weight = 0
            } else if style == .bob && id >= 908 {
                weight = ease(t) * 0.12
            } else if layered {
                weight = ease((t-0.48)/0.52) * (style == .waves ? 0.86 : 0.52)
            } else {
                weight = ease(t) * (style == .crop ? 0.045 : 0.15)
            }
            guard let r = SkinBinding.Influences(jointIndices: [UInt16(head), UInt16(correction), 0, 0],
                                                 weights: [1-weight,weight,0,0])
            else { throw CharacterLabAsset.Failure.invalidPack }
            output.append(r)
        }
        return moving ? output : nil
    }

    static func connected(_ indices: [UInt16], vertices: Int) -> Bool {
        guard (34...4080).contains(vertices), vertices.isMultiple(of: 34),
              indices.count == vertices/34*96 else { return false }
        for i in stride(from: 0, to: indices.count, by: 6) {
            let a = UInt16(i/96*34 + (i%96)/3)
            guard indices[i] == a, indices[i+1] == a+1, indices[i+2] == a+2,
                  indices[i+3] == a+2, indices[i+4] == a+1, indices[i+5] == a+3 else { return false }
        }
        return true
    }

    func ribbons(_ mesh: SceneMesh, first: Int) throws -> [Vertex] {
        var vertices = mesh.vertices
        let count = vertices.count / 34
        guard first + count <= 1_060, Self.connected(mesh.indices, vertices: vertices.count) else { throw CharacterLabAsset.Failure.invalidPack }
        var points = [V](repeating: .zero, count: 17)
        var normals = points
        for index in 0..<count {
            let start = index*34
            let g = Guide(first+index)
            let width: Float
            if g.id < 288 { width = 0.158+0.078*g.u }
            else if g.id < 492 { width = 0.007+0.009*g.u }
            else if g.detail { width = 0.011+g.u*0.018 }
            else if style == .bob && g.id >= 908 { width = 0.195-0.110*g.u }
            else if layered { width = 0.316-0.226*g.u }
            else if curly { width = 0.186-0.102*g.u }
            else { width = 0.121+g.u*0.042 }
            for k in 0...16 {
                let (p,n) = arc(g,Float(k)/16)
                points[k] = world(p)
                normals[k] = unit(n/units,[0,1,0])
            }
            if curly && (g.id < 288 || g.id >= 492) {
                // A coarse cap can introduce a kink between two samples
                // of a curl. Smooth the centreline before building both
                // ribbon edges. Keep the endpoints fixed, including
                // the first span where the leading layer meets the scalp.
                let outer = g.id >= 492
                let start = outer ? 1 : 2
                for _ in 0..<(outer ? 4 : 2) {
                    var previous = points[start-1]
                    for k in start..<16 {
                        let current = points[k]
                        points[k] = 0.5*current + 0.25*(previous+points[k+1])
                        previous = current
                    }
                }
            }
            var last = V.zero
            for k in 0...16 {
                let t = Float(k)/16
                let tangent = unit(points[min(k+1,16)] - points[max(k-1,0)],[0,0,-1])
                let axis = abs(tangent.x) < 0.6 ? V(1,0,0) : V(0,1,0)
                var across = unit(simd_cross(tangent,normals[k]),simd_normalize(simd_cross(tangent,axis)))
                if simd_dot(last,across) < 0 { across = -across }
                last = across
                let root: Float = g.id < 288 ? 0.027 + 0.973*ease((t-0.019)*(6.0+g.noise)) :
                    (g.id < 492 ? 0.53+0.47*ease(t*3) : 0.021+0.979*ease(t*(layered ? 10.2 : 4)))
                let end = g.id < 288 ? Float(9) : layered ? 4.24+1.7*g.u : 4.6
                let taper = root * max(0.035,min(1,end*(1-t)))
                let delta = across * (width*taper)
                for side in 0...1 {
                    let i = start + 2*k + side
                    vertices[i] = Vertex(position: points[k]+(side == 0 ? -delta : delta),
                                         normal: normals[k], uv: vertices[i].uv)
                }
            }
        }
        return vertices
    }
}
