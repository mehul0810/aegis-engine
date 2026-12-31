import AegisCore
import AegisMetal
import simd

/// Original 1.74 m diagnostic mannequin, modelled as tapered elliptical
/// sections in the skeleton's bind space. No imported mesh or facial rig.
enum RigFigure {
    typealias Bone = RigMotion.Bone
    typealias V = SIMD3<Float>
    struct Ring {
        let y, rx, rz, z: Float
        let bone: Bone
        let weight: Float
        let centerX: Float?
        init(_ y: Float, _ rx: Float, _ rz: Float, _ bone: Bone, _ z: Float = 0, _ weight: Float = 1,
             centerX: Float? = nil) {
            self.y = y; self.rx = rx; self.rz = rz; self.bone = bone; self.z = z; self.weight = weight
            self.centerX = centerX
        }
    }

    // Paint storm panels, a narrow light band and a less rough taped
    // seam in the jacket UVs. Colour is sRGB. Surface data is linear.
    private static func jacket(wetness: Float, study: Bool, field: Bool = false, humanLight: Bool = false) throws -> SceneMesh.Material {
        var color = [UInt8](), data = [UInt8](), weave = [UInt8]()
        for y in 0..<64 {
            for x in 0..<96 {
                let band = field ? (y == 39 || y == 42) : (42...44).contains(y)
                let seam = (23...24).contains(x) || (71...72).contains(x)
                let panel = y > 53 || y < 4 || ((x < 5 || x > 90) && y < 41)
                if study {
                    // The positive Z seam is the centre front. Small ripples
                    // follow the taped yoke and the gathered lower panel.
                    let front = (22...25).contains(x)
                    let stitch = (y == 53 || y == 46 || y == 40) && x.isMultiple(of: 2)
                    let thread = (x + y*2) % 3
                    let ripple = sin(0.27*Float(x) + 0.45*Float(y))
                    let wrinkle = sin(0.75*Float(y) + 2*ripple)
                    let fold = wrinkle * (y < 22 || y > 45 ? 1 : 0.26)
                    let tone = Int(6*fold) + thread*2 - 2
                    let dye: SIMD3<Int>
                    if seam { dye = [37,44,48] }
                    else if front { dye = y.isMultiple(of: 2) ? [88,87,81] : [62,66,68] }
                    else if stitch { dye = [106,108,96] }
                    else if band { dye = [184,189,177] }
                    else if field { dye = panel || (y > 43 && x < 48) ? [28,51,58] : [39,104,115] }
                    else if panel { dye = [54,65,71] }
                    else { dye = [183,87,42] }
                    color += [UInt8(dye.x+tone),UInt8(dye.y+tone),UInt8(dye.z+tone),255]
                    let ridge = front ? (x < 24 ? -54 : 54) : (thread-1)*14
                    weave += [UInt8(128+ridge),UInt8(128+Int(44*fold)),246,255]
                } else if seam { color += [43,53,62,255] }
                else if band { color += [209,216,203,255] }
                else if panel { color += [49,62,72,255] }
                else { color += [209,96,39,255] }
                data += [255, band ? 92 : (seam ? 125 : (field ? 162 : 203)), 0, 255]
            }
        }
        let normal = study ? SceneMesh.LinearTexture(width: 96, height: 64, rgba: weave) : nil
        guard !study || normal != nil,
              let base = SceneMesh.BaseColor(width: 96, height: 64, rgba: color),
              let surface = SceneMesh.LinearTexture(width: 96, height: 64, rgba: data),
              let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 1),
              let fabric = SceneMesh.Material(handle: .init(rawValue: 0), linearColor: [1,1,1], baseColor: base,
                                               metallicRoughness: factors, metallicRoughnessMap: surface,
                                               normalMap: normal, normalScale: study ? 0.52 : 1,
                                               emissiveFactor: .zero, clearcoatFactor: wetness*0.78,
                                               clearcoatRoughnessFactor: RigStudy.wetFinish(wetness, humanLight: humanLight))
        else { throw RenderError.resources }
        return fabric
    }

    /// A lined field jacket cut on the same block. Reuse the exact simulated
    /// seams and influences so changing fabrics need not restart the solver.
    static func fieldJacket(_ source: SkinBinding) throws -> SkinBinding {
        let mesh = source.mesh
        let coat = try jacket(wetness: 0, study: true, field: true)
        let pocket = try RigStudy.pocket(wetness: 0, field: true)
        var materials = mesh.materials
        for part in [coat,pocket] {
            guard let index = materials.firstIndex(where: { $0.handle == part.handle }) else { throw RenderError.resources }
            materials[index] = part
        }
        guard let replacement = SceneMesh(vertices: mesh.vertices, indices: mesh.indices,
                materials: materials, submeshes: mesh.submeshes),
              let binding = SkinBinding(skeleton: source.skeleton, mesh: replacement, influences: source.influences)
        else { throw RenderError.resources }
        return binding
    }

    // Add depth at both thighs without widening the side seams.
    // z = radius * sin(a) * (1 + ease * cos²(a)).
    private static let hipEase: Float = 0.36

    /// Extend the waist with a separate flared storm skirt. Retain the
    /// join's exact positions and weights, including the duplicate UV seam.
    static func longCut(_ source: SkinBinding) throws -> SkinBinding {
        let mesh = source.mesh
        guard source.skeleton.joints.count == RigMovingSurfaces.renderCount + RigTailoring.jointCount,
              mesh.vertices.count >= 17, mesh.vertices.count <= SceneMesh.vertexLimit-17,
              mesh.indices.count <= SceneMesh.indexLimit-96, mesh.submeshes.count < SceneMesh.submeshLimit,
              let belt = mesh.submeshes.first, belt.material.rawValue == 0,
              belt.indexRange == 0..<(16*7*6),
              let band = SceneMesh.Submesh(indexRange: mesh.indices.count..<(mesh.indices.count+96),
                                           material: belt.material)
        else { throw RenderError.resources }
        var vertices = mesh.vertices, indices = mesh.indices, skin = source.influences
        let base = UInt16(vertices.count)
        for j in 0...16 {
            let join = vertices[j]
            let angle = Float(j%16)*Float.pi/8
            let x = cos(angle), z = sin(angle)
            let drop = 0.065 + 0.015*z*z - 0.009*z
            let tip = V(0.211*x,join.position.y-drop,0.159*z*(1 + hipEase*x*x))
            let around = simd_normalize(V(-0.211*z,(0.009-0.030*z)*x,0.159*x*(1 + hipEase*(x*x-2*z*z))))
            let normal = simd_normalize(simd_cross(join.position-tip,around))
            vertices.append(.init(position: tip, normal: normal, uv: [join.uv.x,0], tangent: SIMD4(around,-1)))
            // Pick up the advancing thigh at the side, fading to the
            // simulated waist along the center pleats. Keep both UV ends
            // identical. The joint row has two live cage weights here.
            let seam = source.influences[j]
            let thigh = x > 0 ? Bone.rightHip : .leftHip
            let follow = 0.42*RigMotion.ease(abs(x)*2.5)
            var weights = seam.weights*(1-follow)
            var joints = seam.jointIndices
            guard seam.weights.z == 0 && seam.weights.w == 0 else { throw RenderError.resources }
            joints.z = UInt16(thigh.rawValue)
            weights.z = follow
            guard let row = SkinBinding.Influences(jointIndices: joints, weights: weights)
            else { throw RenderError.resources }
            skin.append(row)
            if j < 16 {
                let top = UInt16(j), bottom = base+top
                indices += [bottom,top,bottom+1,bottom+1,top,top+1]
            }
        }
        guard let cut = SceneMesh(vertices: vertices, indices: indices, materials: mesh.materials,
                                  submeshes: mesh.submeshes + [band]),
              let binding = SkinBinding(skeleton: source.skeleton, mesh: cut, influences: skin)
        else { throw RenderError.badCommand("Invalid field jacket hem") }
        return binding
    }

    // The collar, cuffs and trousers share the same dark woven fabric.
    private static func ribbing() throws -> SceneMesh.LinearTexture {
        var threads = [UInt8]()
        threads.reserveCapacity(128 * 32 * 4)
        for j in 0..<32 {
            for i in 0..<128 {
                let rib = sin(Float(i)*(.pi/2) + Float(j)*(.pi/16))
                let thread = (j+i/2).isMultiple(of: 2) ? 138 : 118
                threads += [UInt8(128+46*rib), UInt8(thread), 245, 255]
            }
        }
        guard let map = SceneMesh.LinearTexture(width: 128, height: 32, rgba: threads) else { throw RenderError.resources }
        return map
    }

    static func binding(_ rig: Skeleton, study: Bool = false, grip: RigGrip? = nil, wetness: Float = 0, layered: Bool = false, tailored: Bool = false, humanLight: Bool = false, face: RigFace? = nil) throws -> SkinBinding {
        var vertices: [SceneMesh.Vertex] = []
        var indices: [UInt16] = []
        var groups: [SceneMesh.Submesh] = []
        var influences: [SkinBinding.Influences] = []
        // The second bind mesh lengthens only the two leg segments.
        // Both figures retain the original shoe depth, sole and hand offsets.
        let hipHeight = rig.joints[Bone.hips.rawValue].restLocal.translation.y
        func height(_ y: Float) -> Float {
            guard hipHeight != 0.9 else { return y }
            if y <= 0 { return y }
            if y < 0.9 { return y * (hipHeight / 0.9) }
            return y + (hipHeight - 0.9)
        }
        // A reciprocal square root can round a cardinal component above 1.
        // Divide by length to keep the mesh's strict unit-vector bounds.
        func unit(_ v: V) -> V { v / simd_length(v) }
        // Each non-unit ring blends into its parent bone.
        func section(_ x: Float, _ material: UInt16, _ rings: [Ring], sides: Int = 16, firstX: Float? = nil) throws {
            guard (3...16).contains(sides) else { throw RenderError.resources }
            let columns = sides + 1
            let start = indices.count
            let base = vertices.count
            guard rings.count > 1, rings.count <= (SceneMesh.vertexLimit - base) / columns,
                  (rings.count - 1) * sides * 6 <= SceneMesh.indexLimit - start else { throw RenderError.resources }
            for (i, ring) in rings.enumerated() {
                let joint = ring.bone.rawValue
                let parent = rig.joints[joint].parentIndex ?? joint
                guard let row = SkinBinding.Influences(jointIndices: [UInt16(joint), UInt16(parent), 0, 0],
                    weights: [ring.weight, 1-ring.weight, 0, 0]) else { throw RenderError.resources }
                for j in 0...sides {
                    let theta = Float(j % sides) * 2 * .pi / Float(sides)
                    let c = cos(theta), s = sin(theta)
                    func ease(_ r: Ring) -> Float {
                        guard tailored, x == 0, material == 0 else { return 0 }
                        return Self.hipEase*RigMotion.ease((1.045-r.y)/0.165)
                    }
                    func point(_ r: Ring) -> V {
                        let center = r.centerX ?? (r.y == rings[0].y ? (firstX ?? x) : x)
                        return [center + r.rx*c, height(r.y), r.z + r.rz*s*(1 + ease(r)*c*c)]
                    }
                    let tangent = unit(V(-ring.rx*s, 0, ring.rz*c*(1 + ease(ring)*(c*c-2*s*s))))
                    let up = point(rings[min(i+1, rings.count-1)]) - point(rings[max(i-1,0)])
                    let normal = unit(simd_cross(up, tangent))
                    let v = (ring.y - rings[0].y) / (rings[rings.count - 1].y - rings[0].y)
                    var uv = SIMD2(Float(j) / Float(sides), v)
                    if face != nil && material == RigStudy.Surface.skin.rawValue {
                        uv.y = RigFace.neckV(v)
                    }
                    // Reserve the lower six percent for the optional extension.
                    if tailored && material == 0 && x == 0 { uv.y = 0.06 + 0.94*v }
                    if study && material == 0 && x != 0 {
                        // Keep the jacket zipper off the two sleeves.
                        uv.x = 0.34 + 0.54*uv.x
                    }
                    vertices.append(.init(position: point(ring), normal: normal, uv: uv, tangent: SIMD4(tangent, -1)))
                    influences.append(row)
                    if i > 0 && j < sides {
                        let a = UInt16(base + (i - 1) * columns + j)
                        let b = a + 1
                        let n = UInt16(columns)
                        indices += [a, a+n, b, b, a+n, b+n]
                    }
                }
            }
            guard let group = SceneMesh.Submesh(indexRange: start..<indices.count, material: .init(rawValue: material))
            else { throw RenderError.resources }
            groups.append(group)
        }
        // Jacket, waistband, raised collar and a featureless fitted head.
        try section(0, 0, [
            .init(tailored ? 0.88 : 0.84,tailored ? 0.195 : 0.16,tailored ? 0.144 : 0.112,.hips),
            .init(0.93,tailored ? 0.182 : 0.173,tailored ? 0.126 : 0.116,.hips), .init(1.045,0.15,0.106,.hips),
            .init(1.15,0.162,0.117,.chest,0,0.52), .init(1.31,0.205,0.132,.chest,0.008),
            .init(1.405,0.222,0.114,.chest), .init(1.465,0.148,0.087,.chest), .init(1.483,0.068,0.067,.chest)
        ])
        let jacketIndices = 0..<indices.count
        try section(0, 1, [.init(0.82,0.154,0.101,.hips), .init(0.843,0.166,0.116,.hips),
                           .init(0.89,0.174,0.118,.hips)])
        var neck: (strip: Range<Int>, top: Range<Int>)?
        if study {
            // Tuck the chest-bound collar inside the neck at rest. The neck
            // blends from chest to head and can flex inside the collar.
            try section(0, 1, [.init(1.44,0.105,0.091,.chest), .init(1.494,0.086,0.076,.chest),
                               .init(1.502,0.047,0.043,.chest)])
            let sides = RigStudy.neckSides
            let collar = (vertices.count-sides-1)..<vertices.count
            let start = indices.count
            let narrow = face?.shape == .soft
            try section(0, face == nil ? 2 : RigStudy.Surface.skin.rawValue, [
                .init(1.46,narrow ? 0.061 : 0.067,0.064,.chest),
                .init(1.551,narrow ? 0.049 : 0.052,0.063,.head,-0.008)], sides: sides)
            if face != nil {
                neck = (start..<indices.count, (vertices.count-sides-1)..<vertices.count)
                try RigStudy.checkRim(collar, inside: start..<indices.count, vertices: vertices, indices: indices)
            }
        } else {
            try section(0, 1, [.init(1.44,0.109,0.093,.chest), .init(1.503,0.097,0.083,.chest),
                               .init(1.514,0.066,0.066,.chest)])
            try section(0, 2, [.init(1.46,0.055,0.05,.head), .init(1.514,0.059,0.063,.head,0.013),
                               .init(1.538,0.072,0.093,.head,0.026), .init(1.624,0.094,0.11,.head,0.014),
                               .init(1.693,0.086,0.101,.head), .init(1.738,0.057,0.067,.head),
                               .init(1.75,0.008,0.008,.head)])
        }
        var cuffRims = [Range<Int>]()
        for right in [false,true] {
            let side: Float = right ? 1 : -1
            let hip: Bone = right ? .rightHip : .leftHip
            let knee: Bone = right ? .rightKnee : .leftKnee
            let ankle: Bone = right ? .rightAnkle : .leftAnkle
            let arm: Bone = right ? .rightShoulder : .leftShoulder
            let elbow: Bone = right ? .rightElbow : .leftElbow
            let hand: Bone = right ? .rightHand : .leftHand
            try section(side*0.1, 1, [
                .init(0.015,0.05,0.063,knee), .init(0.17,0.063,0.077,knee,-0.01),
                .init(0.32,0.07,0.078,knee), .init(0.407,0.064,0.068,knee,0,0.93),
                .init(0.45,0.065,0.074,knee,0.007,0.5), .init(0.502,0.067,0.072,knee,0,0.08),
                .init(0.70,0.085,0.102,hip),
                .init(0.835,tailored ? 0.067 : 0.091,tailored ? 0.076 : 0.109,hip,0,tailored ? 0.5 : 0.78),
                .init(0.885,tailored ? 0.065 : 0.085,tailored ? 0.076 : 0.098,hip,0,0.25),
                .init(0.93,0.065,0.075,.hips)
            ], sides: tailored ? 14 : 16)
            try section(side*0.1, 3, [
                .init(-0.08,0.058,0.123,ankle,0.042), .init(-0.061,0.062,0.126,ankle,0.042),
                .init(-0.027,0.06,0.116,ankle,0.042), .init(0.016,0.056,0.071,ankle),
                .init(0.06,0.055,0.065,ankle)
            ], sides: tailored ? 12 : 16)
            let gripping = right && grip != nil
            // Nest the sleeve opening inside the ribbing, with both rims
            // carried by the same forearm throughout the reach.
            let sleeve = gripping ? Ring(0.865,0.036,0.037,elbow,0.033)
                                  : Ring(0.865,0.046,0.045,elbow,0.03)
            let sleeveStart = vertices.count
            let sleeveSides = gripping ? 14 : 16
            let sleeveIndex = indices.count
            // Sweep the sleeve over the deltoid into a chest-bound seam.
            // The open top ring stays inside the rigid upper jacket.
            let shoulder: [Ring] = study ? [
                .init(1.381,0.077,0.085,arm,0,0.82,centerX: side*0.224),
                .init(1.425,0.064,0.071,arm,0,0.32,centerX: side*0.195),
                .init(1.447,0.020,0.024,.chest,centerX: side*0.126)
            ] : [
                .init(1.399,0.076,0.081,arm), .init(1.454,0.056,0.055,arm,0,0.58),
                .init(1.47,0.015,0.012,arm,0,0.3)
            ]
            try section(side*0.246, 0, [
                sleeve, .init(1.025,0.058,0.059,elbow),
                .init(1.075,0.055,0.055,elbow,0,0.94), .init(1.122,0.056,0.059,elbow,0,0.5),
                .init(1.166,0.058,0.059,elbow,0,0.08), .init(1.33,0.074,0.08,arm)
            ] + shoulder, sides: sleeveSides, firstX: gripping ? 0.259 : nil)
            if study {
                let top = (vertices.count-sleeveSides-1)..<vertices.count
                try RigStudy.checkRim(top, inside: jacketIndices, vertices: vertices, indices: indices)
            }
            if gripping {
                let cuffIndex = indices.count
                let cuffSides = 10
                try section(0.259, 1, [
                    .init(0.848,0.023,0.026,elbow,0.035), .init(0.854,0.041,0.042,elbow,0.034),
                    .init(0.890,0.046,0.047,elbow,0.028),
                    .init(0.897,0.032,0.033,elbow,0.026)
                ], sides: cuffSides)
                try RigStudy.checkRim(sleeveStart..<(sleeveStart+sleeveSides+1),
                    inside: cuffIndex..<indices.count, vertices: vertices, indices: indices)
                try RigStudy.checkRim((vertices.count-cuffSides-1)..<vertices.count,
                    inside: sleeveIndex..<cuffIndex, vertices: vertices, indices: indices)
            } else if tailored {
                // Turn the ribbing in toward the wrist. Embed its inside
                // edge in the palm and the upper edge inside the sleeve.
                let first = vertices.count, cuffIndex = indices.count
                try section(side*0.246, 1, [
                    .init(0.834,0.012,0.018,hand,0.041,centerX: side*0.259),
                    .init(0.854,0.056,0.056,elbow,0.032),
                    .init(0.895,0.04,0.04,elbow,0.024)
                ], sides: 10)
                cuffRims.append(first..<(first+11))
                try RigStudy.checkRim(sleeveStart..<(sleeveStart+sleeveSides+1),
                    inside: cuffIndex..<indices.count, vertices: vertices, indices: indices)
                try RigStudy.checkRim((vertices.count-11)..<vertices.count,
                    inside: sleeveIndex..<cuffIndex, vertices: vertices, indices: indices)
            } else {
                try section(side*0.252, 1, [.init(0.839,0.043,0.044,elbow,0.035),.init(0.895,0.05,0.05,elbow,0.03)])
            }
            if !study {
                try section(side*0.259, 2, [.init(0.703,0.016,0.023,hand,0.054),
                    .init(0.739,0.032,0.047,hand,0.048), .init(0.8,0.034,0.052,hand,0.04),
                    .init(0.867,0.029,0.03,hand,0.035)])
            }
        }
        if study {
            var detail = RigStudy(vertices: vertices, indices: indices, groups: groups,
                                  influences: influences, lift: hipHeight - 0.9,
                                  performance: grip == nil && rig.joints.count > RigMotion.Bone.allCases.count,
                                  secondary: grip == nil && rig.joints.count > RigSecondary.Joint.fringe.rawValue, face: face)
            try detail.hands(grip, layered: layered, cuffRims: cuffRims)
            try detail.head(layered: layered, tailored: tailored, neck: neck)
            if tailored { try detail.sweptLocks() }
            if layered { try detail.movingSurfaces(joinLocks: tailored) }
            else if detail.secondary { try detail.jacketFlap() }
            vertices = detail.vertices
            indices = detail.indices
            groups = detail.groups
            influences = detail.influences
        }
        let colors: [V] = [study ? [0.036,0.053,0.066] : [0.045,0.082,0.13],
                           study ? RigStudy.Surface.skin.finish.0 : [0.62,0.58,0.47], [0.035,0.038,0.05]]
        var materials = try [jacket(wetness: wetness, study: study, humanLight: humanLight)] + colors.enumerated().compactMap { i, color -> SceneMesh.Material? in
            // The new neck shares the ear and hand material, including
            // its indirect lighting and the same roughness response.
            if face != nil && i == 1 { return nil }
            let fabric = study && i == 0 ? try ribbing() : nil
            guard let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: [0.83,0.38,0.49][i]),
                  let m = SceneMesh.Material(handle: .init(rawValue: UInt16(i+1)), linearColor: color,
                                             metallicRoughness: factors, normalMap: fabric, normalScale: fabric == nil ? 1 : 0.5)
            else { throw RenderError.resources }
            return m
        }
        if study {
            materials += try RigStudy.materials(secondary: grip == nil && rig.joints.count > RigSecondary.Joint.fringe.rawValue,
                                                layered: layered, wetness: wetness, humanLight: humanLight, fit: face)
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: indices, materials: materials, submeshes: groups)
        else { throw RenderError.badCommand("Invalid diagnostic mesh") }
        guard let binding = SkinBinding(skeleton: rig, mesh: mesh, influences: influences)
        else { throw RenderError.badCommand("Invalid diagnostic figure") }
        return binding
    }
}
