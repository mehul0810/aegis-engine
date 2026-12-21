import AegisCore
import AegisMetal
import simd

/// Original adult proportion study in metres. A diagnostic for surface,
/// rig and lighting iteration. No scan, likeness or imported textures.
struct RigStudy {
    typealias V = SIMD3<Float>
    typealias Bone = RigMotion.Bone
    // Material handles 0–3 belong to the original work clothes and boots.
    enum Surface: UInt16, CaseIterable {
        case skin = 4, hair, lip, sclera, iris, tear, mouth, enamel, face, flap
        var finish: (V, Float, Float) {
            switch self {
            case .flap: ([0.43,0.086,0.014], 0.77, 0)
            case .skin, .face: ([0.49,0.228,0.135], 1, 0)
            case .hair: ([0.033,0.017,0.012], 0.69, 0)
            case .lip: ([0.33,0.10,0.081], 0.47, 0.10)
            case .sclera: ([0.38,0.32,0.28], 0.30, 0.65)
            case .iris: ([1,1,1], 0.25, 0.95)
            case .tear: ([0.62,0.252,0.183], 0.32, 0.75)
            case .mouth: ([0.043,0.006,0.007], 0.72, 0)
            case .enamel: ([0.64,0.54,0.42], 0.36, 0.22)
            }
        }
    }

    // The UV rows match the distribution of the head profile below. Paint
    // the eye sockets, beard shadow, cheeks and nose in texture space.
    private static func complexion() throws -> SceneMesh.BaseColor {
        var pixels = [UInt8]()
        for j in 0..<128 {
            for i in 0..<256 {
                let u = abs(Float(i) + 0.5 - 128)
                let v = (Float(j) + 0.5) * 14 / 128
                func oval(_ x: Float, _ y: Float, _ w: Float, _ h: Float) -> Float {
                    exp(-pow((u-x)/w,2) - pow((v-y)/h,2))
                }
                let socket = oval(16,8.2,12,1)
                let flush = oval(23,6.6,14,1.35) + oval(0,5.4,5,1)
                let beard = oval(8,1,31,3)
                let crease = oval(7,4.8,3,0.6) + oval(14,2.65,3,0.45)
                let grain = Float((i*31+j*17+i*j*23)%11)
                let luma = 244 - 56*socket - 70*crease - 48*beard + grain
                func code(_ x: Float) -> UInt8 { UInt8(max(0,min(255,x))) }
                pixels += [code(luma + 7*flush), code(luma - 19*flush), code(luma - 14*flush + 12*beard), 255]
            }
        }
        guard let map = SceneMesh.BaseColor(width: 256, height: 128, rgba: pixels) else { throw RenderError.resources }
        return map
    }

    static func materials(secondary: Bool) throws -> [SceneMesh.Material] {
        var pores = [UInt8](), roughness = [UInt8](), iris = [UInt8]()
        for y in 0..<64 {
            for x in 0..<64 {
                let noise = (x * 73 + y * 317 + x * y * 43) % 37
                pores += [UInt8(110 + noise), UInt8(110 + (noise * 11 + y) % 37), 253, 255]
                roughness += [255, UInt8(115 + noise), 0, 255]
                let u = (Float(x) - 31.5) / 32, v = (Float(y) - 31.5) / 32
                let radius = sqrt(u*u + v*v)
                let strand = Int(12 * sin(atan2(v,u) * 37))
                if radius < 0.39 { iris += [22,17,14,255] }
                else if radius > 1 { iris += [165,153,144,255] }
                else if radius > 0.89 { iris += [44,31,21,255] }
                else { iris += [UInt8(110 + strand),UInt8(68 + strand),35,255] }
            }
        }
        guard let normal = SceneMesh.LinearTexture(width: 64, height: 64, rgba: pores),
              let data = SceneMesh.LinearTexture(width: 64, height: 64, rgba: roughness),
              let eye = SceneMesh.BaseColor(width: 64, height: 64, rgba: iris) else { throw RenderError.resources }
        return try Surface.allCases.filter { $0 != .flap || secondary }.map { surface in
            let (color, rough, coat) = surface.finish
            let skin = surface == .skin || surface == .face
            let tint = try surface == .face ? complexion() : (surface == .iris ? eye : nil)
            guard let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: rough),
                  let material = SceneMesh.Material(handle: .init(rawValue: surface.rawValue), linearColor: color,
                    baseColor: tint, metallicRoughness: factors,
                    metallicRoughnessMap: skin ? data : nil, normalMap: skin ? normal : nil,
                    normalScale: skin ? 0.22 : 1, emissiveFactor: .zero,
                    clearcoatFactor: coat, clearcoatRoughnessFactor: coat > 0 ? 0.17 : 0)
            else { throw RenderError.resources }
            return material
        }
    }

    var vertices: [SceneMesh.Vertex]
    var indices: [UInt16]
    var groups: [SceneMesh.Submesh]
    var influences: [SkinBinding.Influences]
    let lift: Float
    let performance: Bool
    let secondary: Bool

    /// Increasing U and V define the outward direction. Duplicate UV seams
    /// retain the same shading normal on closed profiles.
    private mutating func patch(_ surface: Surface, _ bone: Bone, _ w: Int, _ h: Int,
                                closed: Bool = false, tip: V? = nil, control: RigExpression? = nil,
                                panel: RigSecondary.Joint? = nil,
                                weight: (Float, Float) -> Float = { _,_ in 1 }, point: (Float, Float) -> V) throws {
        let start = indices.count, offset = vertices.count
        guard (1...48).contains(w), (1...32).contains(h), groups.count < SceneMesh.submeshLimit,
              (w+1)*(h+1) <= SceneMesh.vertexLimit - offset, w*h*6 <= SceneMesh.indexLimit - start
        else { throw RenderError.badCommand("Study surface budget exceeded") }
        func unit(_ v: V) -> V { v / simd_length(v) }
        for j in 0...h {
            let v = Float(j) / Float(h)
            for i in 0...w {
                let u = Float(i) / Float(w)
                let t: Float = closed && i == w ? 0 : u
                let du: Float = 0.5 / Float(w), dv: Float = 0.5 / Float(h)
                let a = point(closed ? t-du : max(0,t-du), v)
                let b = point(closed ? t+du : min(1,t+du), v)
                let tangent = unit(b - a)
                let up = point(t, min(1,v+dv)) - point(t, max(0,v-dv))
                var normal = unit(simd_cross(tangent, up))
                if j == 0, tip != nil {
                    let tilt = V(0,-0.65,0)
                    normal = unit(normal + (tilt - tangent*simd_dot(tilt,tangent)))
                }
                vertices.append(.init(position: point(t,v) + V(0,lift,0), normal: normal,
                                      uv: [u,v], tangent: SIMD4(tangent,1)))
                var joint = bone.rawValue, parent = bone.rawValue
                var amount: Float = 1
                if let control, performance {
                    joint = control.rawValue
                    amount = weight(u,v)
                    if control == .lower || control == .upper { parent = RigExpression.corner.rawValue }
                }
                if let panel, secondary {
                    joint = panel.rawValue
                    amount = weight(u,v)
                }
                guard let row = SkinBinding.Influences(jointIndices: [UInt16(joint),UInt16(parent),0,0],
                    weights: [amount,1-amount,0,0]) else { throw RenderError.resources }
                influences.append(row)
                if j < h && i < w {
                    let p = UInt16(offset + j*(w+1) + i), q = p + UInt16(w+1)
                    indices += [p,p+1,q, q,p+1,q+1]
                }
            }
        }
        if let tip {
            guard closed, vertices.count < SceneMesh.vertexLimit, 3*w <= SceneMesh.indexLimit-indices.count
            else { throw RenderError.resources }
            let end = UInt16(vertices.count)
            vertices.append(.init(position: tip + V(0,lift,0), normal: [0,-1,0],
                                  uv: [0.5,0], tangent: [1,0,0,1]))
            influences.append(influences[offset])
            for i in 0..<w {
                let a = UInt16(offset+i)
                indices += [end,a+1,a]
            }
        }
        guard let group = SceneMesh.Submesh(indexRange: start..<indices.count,
                                             material: .init(rawValue: surface.rawValue)) else { throw RenderError.resources }
        groups.append(group)
    }

    mutating func jacketFlap() throws {
        // A folded pocket cover held by its upper seam. The existing front
        // panel reaches at most z = 0.140 in the short and tall bind meshes.
        try patch(.flap, .chest, 10, 5, panel: .flap, weight: { _,v in 1-v }) { u,v in
            let x = 0.11*(u-0.5)
            let fold = 0.003*sin(6*Float.pi*u + 2*v)*(1-v)
            return [x,1.231+0.113*v+0.009*abs(u-0.5),0.146+fold]
        }
    }

    // The grip fixture joins open profiles on a single rigid bone. For a
    // horizontal rim inside a convex band, test every vertex against the
    // outward planes of the surrounding strip once, before uploading it.
    static func checkRim(_ rim: Range<Int>, inside strip: Range<Int>,
                         vertices: [SceneMesh.Vertex], indices: [UInt16]) throws {
        guard !rim.isEmpty, !strip.isEmpty else { throw RenderError.resources }
        let y = vertices[rim.lowerBound].position.y
        var faces = 0
        for i in stride(from: strip.lowerBound, to: strip.upperBound, by: 3) {
            let a = vertices[Int(indices[i])].position
            let b = vertices[Int(indices[i+1])].position
            let c = vertices[Int(indices[i+2])].position
            guard min(a.y,b.y,c.y) <= y, y <= max(a.y,b.y,c.y) else { continue }
            faces += 1
            let normal = simd_normalize(simd_cross(b-a,c-a))
            for j in rim {
                let p = vertices[j].position
                guard p.y == y, simd_dot(normal,p-a) <= -0.001 else {
                    throw RenderError.badCommand("Exposed grip seam")
                }
            }
        }
        guard faces >= 6 else { throw RenderError.badCommand("Missing grip seam support") }
    }

    private mutating func grippingHand(_ grip: RigGrip) throws {
        let wrist = V(0.259,0.847,0.035)
        let start = indices.count
        try patch(.skin, .rightHand, 12, 3, closed: true) { u,v in
            let a = 2 * Float.pi * u
            let width = (0.042 + 0.006*sin(.pi*v) - 0.012*v) * grip.scale
            return wrist + V((0.020 + 0.01*v*v)*sin(a), -0.088 + 0.116*v, 0.018*(1-v) + width*cos(a))
        }
        let palm = start..<indices.count
        for i in 0..<4 {
            let first = influences.count
            let tip = wrist + grip.base(i) - V(0,grip.upper(i)+grip.lower(i)+0.006,0)
            try patch(.skin, .rightHand, 8, 4, closed: true, tip: tip) { u,v in
                let a = 2 * Float.pi * u
                let along = v < 0.5 ? grip.upper(i) + grip.lower(i)*(1-2*v) : grip.upper(i)*(2-2*v)
                return wrist + grip.base(i) + V(grip.radius*sin(a), -along, grip.radius*cos(a))
            }
            let joint = UInt16(RigGrip.start + i*2)
            // The closing vertex follows the first ring, not the last (base).
            let cap = influences.count - 1
            for j in first..<cap {
                let row = (j-first)/9
                let distal: Float = row < 2 ? 1 : (row == 2 ? 0.5 : 0)
                guard let skin = SkinBinding.Influences(jointIndices: [joint+1,joint,0,0],
                    weights: [distal,1-distal,0,0]) else { throw RenderError.resources }
                influences[j] = skin
            }
            influences[cap] = influences[first]
        }
        // Keep the buried ring on the palm for both thumb profiles.
        let scale = grip.scale
        let tip = wrist + (grip.opposed ? grip.thumbBase + grip.thumbLink + grip.thumbPad : V(-0.047,-0.072,0.047*scale))
        let sides = 6
        let first = influences.count
        try patch(.skin, .rightHand, sides, 5, closed: true, tip: tip) { u,v in
            let a = 2 * Float.pi * u
            if grip.opposed {
                let joint = grip.thumbBase + grip.thumbLink
                let root = V(0,-0.003,0.019*scale)
                let center = v <= 0.4 ? joint + grip.thumbPad*(0.88*(1-v/0.4))
                    : joint + (root-joint)*((v-0.4)/0.6)
                let radius = (0.006 + 0.005*min(1,5*v) + 0.005*v)*scale
                // Orient the distal rings across the thumb instead of slicing
                // the tip obliquely in the wrist plane.
                let across = simd_normalize(V(-grip.thumbPad.y,grip.thumbPad.x,0))
                let axis = simd_mix(across, V(1,0,0), V(repeating: RigMotion.ease((v-0.2)/0.4)))
                return wrist + center + radius*(axis*sin(a) + V(0,0,cos(a)))
            }
            let root = RigMotion.ease((v-0.42)/0.58)
            let radius = (0.006 + 0.004*min(1,5*v) + 0.006*root)*scale
            let x = -0.046*(1-v) - 0.006*sin(.pi*v)
            let z = scale*(0.047 + 0.004*sin(.pi*v) - 0.028*root)
            return wrist + V(x + radius*sin(a), -0.068 + 0.065*v, z + radius*cos(a))
        }
        let end = vertices.count - 1 // exclude the tip
        if grip.opposed {
            let base = UInt16(RigGrip.thumb)
            let hand = UInt16(Bone.rightHand.rawValue)
            for i in first..<(end-sides-1) {
                let row = (i-first)/(sides+1)
                let distal: Float = row < 2 ? 1 : (row == 2 ? 0.5 : 0)
                let palmWeight: Float = row == 4 ? 0.6 : 0
                guard let skin = SkinBinding.Influences(jointIndices: [base+1,base,hand,0],
                    weights: [distal,1-distal-palmWeight,palmWeight,0]) else { throw RenderError.resources }
                influences[i] = skin
            }
            influences[end] = influences[first]
        }
        try Self.checkRim((end-sides-1)..<end, inside: palm, vertices: vertices, indices: indices)
    }

    mutating func hands(_ grip: RigGrip?) throws {
        for side: Float in [-1,1] {
            if side > 0, let grip { try grippingHand(grip); continue }
            let hand: Bone = side < 0 ? .leftHand : .rightHand
            let x = side * 0.259
            try patch(.skin, hand, 10, 3, closed: true) { u, v in
                let a = 2 * Float.pi * u
                let width = 0.034 + 0.011 * sin(.pi*v)
                return [x + 0.024*sin(a), 0.748 + 0.112*v, 0.052 - 0.017*v + width*cos(a)]
            }
            for i in 0..<5 {
                let length: Float = [0.056,0.074,0.081,0.075,0.054][i]
                let z = 0.052 + Float(i-1)*0.020 - 0.010
                let thumb = i == 4
                try patch(.skin, hand, 6, 3, closed: true) { u, v in
                    let a = 2 * Float.pi * u
                    let r: Float = (thumb ? 0.013 : 0.0096) * (0.54 + 0.46 * min(1,v*3))
                    let curl: Float = (thumb ? 0.042 : 0.016) * (1-v)*(1-v)
                    let base: Float = thumb ? 0.806 : 0.76
                    return [x + r*sin(a) - side*curl, base - length*(1-v), z + r*cos(a)]
                }
            }
        }
    }

    mutating func head() throws {
        // Chin, lower lip, nasal bridge, orbital rim and cranial vault.
        let profile: [(Float, Float, Float, Float)] = [
            (1.50,0.036,0.054,0.039), (1.514,0.051,0.068,0.038),
            (1.534,0.065,0.085,0.021), (1.552,0.070,0.094,0.013),
            (1.563,0.074,0.095,0.011), (1.576,0.078,0.098,0.010),
            (1.585,0.080,0.101,0.007), (1.602,0.082,0.103,0.004),
            (1.62,0.081,0.099,0.002), (1.637,0.081,0.106,0.003),
            (1.652,0.083,0.107,0.002), (1.682,0.083,0.107,0),
            (1.715,0.075,0.098,-0.004), (1.736,0.056,0.078,-0.01),
            (1.75,0.019,0.029,-0.01)
        ]
        try patch(.face, .head, 32, profile.count-1, closed: true) { u, v in
            let f = v * Float(profile.count-1)
            let i = min(profile.count-2,Int(f))
            let a = profile[i], b = profile[i+1]
            let t = f - Float(i)
            let y = a.0 + t*(b.0-a.0)
            let theta = (u-0.5)*2*Float.pi
            let x = sin(theta)*(a.1+t*(b.1-a.1))
            var z = cos(theta)*(a.2+t*(b.2-a.2)) + a.3+t*(b.3-a.3)
            if cos(theta) > 0 {
                let width: Float = abs(y-1.577) < 0.012 ? 0.019 : 0.014
                let tip = 0.017 * exp(-pow((y-1.582)/0.013,2))
                let bridge = 0.014 * exp(-pow((y-1.602)/0.032,2))
                z += (tip+bridge) * exp(-pow(x/width,2))
                z += 0.008 * exp(-pow((abs(x)-0.042)/0.023,2) - pow((y-1.594)/0.019,2))
                // Support the eye and brow patches in oblique views. The
                // centre of each socket stays behind the open sclera.
                let orbit = exp(-pow((abs(x)-0.043)/0.031,2))
                z += orbit * 0.008 * exp(-pow((y-1.620)/0.016,2))
            }
            return [x,y,z]
        }
        for side: Float in [-1,1] {
            try patch(.skin, .head, 8, 3, closed: true) { u,v in
                let r = 0.45 + 0.55*sin(.pi*v)
                return [side*0.08 + r*0.015*sin(2*Float.pi*u),1.569+v*0.061,0.014+r*0.019*cos(2*Float.pi*u)]
            }
        }
        try patch(.hair, .head, 22, 5, closed: true) { u,v in
            let a = 2*Float.pi*u
            let edge = 1.608 + 0.07*cos(a) - 0.009*sin(2*a) + 0.004*sin(5*a)
            let y = edge + (1.765-edge)*v
            let r = sqrt(max(0.009,1-pow(max(0,y-1.659)/0.106,2)))
            return [0.092*r*sin(a),y,0.119*r*cos(a)-0.005]
        }
        // Overlapping tapered locks break up the part and the front edge.
        for i in 0..<9 {
            let x = Float(i-4)*0.016
            try patch(.hair, .head, 3, 3, panel: .fringe, weight: { _,v in 1-v }) { u,v in
                let offset = (x + (u-0.5)*(0.014+0.010*v))*(1-0.27*v) + 0.010*v
                let y = 1.668 + 0.011*sin(Float(i)*0.8) + 0.056*v - 0.003*cos(.pi*u)
                let arch = (offset/0.095)*(offset/0.095) + pow(max(0,y-1.659)/0.106,2)
                let z = 0.121*sqrt(max(0.05,1-arch)) - 0.006 + 0.002*sin(.pi*u)
                return [offset,y,z]
            }
        }
        try features()
    }

    private mutating func features() throws {
        for side: Float in [-1,1] {
            try patch(.mouth, .head, 2, 1) { u,v in
                let x = 0.008*(u-0.5)
                return [0.008*side+x,1.574+0.0036*v-0.001*pow(2*u-1,2),0.124 - side*x*0.73]
            }
            let cx: Float = side*0.0315
            func eye(_ u: Float, _ v: Float) -> V {
                let t = 2*u-1
                let x = cx + 0.015*t
                // Close down the canthi without collapsing the end triangles.
                let aperture = 1 - 0.62*t*t
                let y = 1.619 + side*0.0012*t + 0.0105*(v-0.46)*aperture
                let z = 0.106 - 0.006*side*t - 0.003*t*t - 0.005*(v-0.5)*(v-0.5)
                return [x,y,z]
            }
            try patch(.sclera, .head, 5, 2, point: eye)
            try patch(.iris, .head, 3, 2, control: .gaze) { u,v in
                let t = 2*u-1, s = 2*v-1
                return [cx+0.006*t,1.619+0.0053*s,0.108-0.0021*side*t-0.00052*(s*s+t*t)]
            }
            try patch(.tear, .head, 5, 1) { u,v in
                let rim = 1 - 0.24*pow(2*u-1,2)
                return eye(u,0) + V(0,0.0025*(v-1)*rim,0.0004)
            }
            func lid(_ u: Float, _ v: Float) -> V {
                // Keep the mobile centre clear of the gaze patch. Only
                // the outermost strip turns back into the orbital rim.
                let t = 2*u-1
                let end = max(0, 3*abs(t)-2)
                let depth = 0.007 - 0.004*v - 0.015*end
                return eye(u,1) + V(0.006*t,0.012*v,depth-0.0024*t*side)
            }
            try patch(.skin, .head, 6, 2, control: .lid, weight: { _,v in 1-v }) { u,v in
                // Clear the highest iris point throughout the closed lid,
                // including the off-centre gaze at the second blink.
                lid(u,v)
            }
            try patch(.hair, .head, 4, 1, control: .lid) { u,v in
                // Match the lid folds with four strips, leaving room for
                // the articulated hands in the shared mesh budget.
                // Interpolate between anchors for the half-step tangents.
                let anchor: Float
                if u < 0.25 { anchor = u*2/3 }
                else if u > 0.75 { anchor = 1-(1-u)*2/3 }
                else { anchor = 0.5+(u-0.5)*4/3 }
                return lid(anchor,0) + V(0,0.0022*(v-0.5),0.0004)
            }
            try patch(.hair, .head, 6, 1, control: .brow) { u,v in
                let t = 2*u-1
                let thickness = 0.005*(1-0.36*t*t-0.30*side*t)
                let curve = 1.639 + 0.003*side*t - 0.006*t*t
                return [cx + 0.022*t,curve + thickness*v,0.106 - 0.009*side*t-0.003*t*t]
            }
        }
        try patch(.mouth, .head, 6, 1, control: .lower, weight: { u,v in (1-v)*(1-pow(2*u-1,2)) }) { u,v in
            let t = 2*u-1
            return [0.048*(u-0.5),1.548+0.006*(v-0.5)*(1-0.74*t*t),0.109-0.004*t*t]
        }
        try patch(.enamel, .head, 4, 1) { u,v in
            [0.034*(u-0.5),1.549+0.003*v,0.110-0.002*pow(2*u-1,2)]
        }
        for sign: Float in [-1,1] {
            try patch(.lip, .head, 8, 2, control: sign < 0 ? .lower : .upper,
                      weight: { u,_ in 1-pow(2*u-1,2) }) { u,v in
                let t = 2*u-1
                let taper = 1 - 0.58*t*t
                let bow: Float = sign > 0 ? 0.0018*exp(-pow((abs(t)-0.26)/0.19,2)) : 0
                let height = sign > 0 ? 0.005+bow : 0.007
                let edge = sign > 0 ? v : 1-v
                let y = 1.548 + sign*(0.00045+edge*height)*taper
                let z = 0.114-0.009*t*t-0.002*pow(2*v-1,2)
                return [0.025*t,y,z]
            }
        }
    }
}
