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
        case skin = 4, hair, lip, sclera, iris, tear, mouth, enamel, face, flap, lining, wisps
        var finish: (V, Float, Float) {
            switch self {
            case .lining: ([0.057,0.025,0.012], 0.92, 0)
            case .flap: ([0.43,0.086,0.014], 0.77, 0)
            case .skin: ([0.308,0.129,0.083], 1, 0)
            case .face: ([0.47,0.214,0.138], 1, 0)
            case .hair, .wisps: ([0.067,0.046,0.033], 0.86, 0)
            case .lip: ([0.236,0.095,0.075], 0.59, 0.04)
            case .sclera: ([0.41,0.365,0.325], 0.4, 0.31)
            case .iris: ([1,1,1], 0.25, 0.95)
            case .tear: ([0.244,0.088,0.066], 0.38, 0.55)
            case .mouth: ([0.043,0.006,0.007], 0.72, 0)
            case .enamel: ([0.36,0.30,0.23], 0.36, 0.22)
            }
        }
    }

    // Concentrate the existing rings and texels on the face. The profile
    // and pigment map must share this angle, including at the rear seam.
    private static func azimuth(_ u: Float) -> Float {
        let angle = (u-0.5)*2*Float.pi
        return angle - 0.53*sin(angle)
    }

    // Deterministic surface variation, independent of the simulation seed.
    private static func grain(_ x: Int, _ y: Int) -> Float {
        // A central difference at the first strand also samples x = -1.
        var n = UInt32(truncatingIfNeeded: x) &* 0x1f123bb5 &+ UInt32(truncatingIfNeeded: y) &* 0x05491333
        n = (n ^ (n >> 16)) &* 0x7feb352d
        n = (n ^ (n >> 15)) &* 0x846ca68b
        return Float((n ^ (n >> 16)) & 65535) / 65535
    }

    static func finish(for handle: UInt16) -> StreetMeshSkin.Finish? {
        if handle == 0 || handle == 1 { return .textile }
        guard let surface = Surface(rawValue: handle) else { return nil }
        switch surface {
        case .face, .skin: return .tissue
        case .iris: return .cornea
        case .hair, .wisps: return .hair
        case .lip, .sclera, .tear, .enamel: return .moist
        case .flap, .lining: return .textile
        case .mouth: return nil
        }
    }

    private struct Complexion {
        let pigment: SceneMesh.BaseColor
        var normal: SceneMesh.LinearTexture?
        var finish: SceneMesh.LinearTexture?
    }

    private static func complexion(relight: Bool, fit: RigFace?) throws -> Complexion {
        var pixels = [UInt8]()
        let width = 320, height = 144
        pixels.reserveCapacity(width * height * 4)
        var heights = [Float](), packed = [UInt8]()
        if relight {
            heights.reserveCapacity(width * height)
            packed.reserveCapacity(width * height * 4)
        }
        for j in 0..<height {
            for i in 0..<width {
                let theta = azimuth((Float(i)+0.5)/Float(width))
                let u = abs(theta) * 40
                let v = (Float(j) + 0.5) * 14 / Float(height)
                func oval(_ x: Float, _ y: Float, _ w: Float, _ h: Float) -> Float {
                    let a = (u-x)/w, b = (v-y)/h
                    return exp(-a*a-b*b)
                }
                let pore = grain(i,j)
                let outer = (u-17)/10
                let orbit = v - 0.11*outer - 0.035*sin(theta*9)
                let underEye = orbit - 7.44 - 0.28*outer*outer
                let socket = oval(17,8.18,11,0.75) + 0.36*oval(9,8.23,4,0.71)
                let lidFold = orbit - 8.52 + 0.23*outer*outer
                let crease = exp(-outer*outer)*(40*exp(-125*lidFold*lidFold) + 26*exp(-95*underEye*underEye))
                let flush = oval(24,6.6,12,1.1) + oval(0,5.7,6,0.85)
                let fold = oval(9+2.1*(5-v),4,1.1,1.2) + oval(0,2.21,7,0.26)
                    + 1.25*oval(15,3.2,2.3,0.35) + 0.74*oval(0,4.2,1.7,0.6)
                let jaw = RigMotion.ease((3.7 + 0.066*u - v + 0.65*pore)/2.4)
                var beard = (fit?.shape == .soft ? Float(0) : 1)*min(1, jaw + 0.88*oval(5,3.9,7,0.63) + oval(45,6.6,6,2.5))
                if fit?.shape == .angular {
                    // Thin the stubble above the jaw and along the philtrum.
                    let edge = RigMotion.ease((v-1.7-0.055*u)/2.6)
                    beard *= 0.91-0.38*edge-0.25*oval(0,4,3,0.6)
                }
                let spots: Float = pore > 0.96 ? 24*flush : 0
                var luma = 239 + 12*(pore-0.5) + 3*sin(theta*23+v) - spots
                luma -= 67*socket + crease + 27*fold + 55*oval(6,5.2,2.5,0.42)
                luma -= beard*(46+51*pore) + 36*oval(16,9,12,0.34)
                // Broken fine lines and a less regular boundary at the temples.
                let line = v - 9.97 + 0.0003*u*u + 0.04*sin(theta*14)
                luma -= 15*exp(-100*line*line)*oval(0,10,25,0.6)*(0.4+pore)
                var reliefBias: Float = 0
                var pigmentBias: Float = 0
                var form: Float = 0
                if let fit {
                    // Broken freckles cluster over the cheek planes, while
                    // raised folds lose gloss. Pigment alone never dents skin.
                    let dust = grain(i/3,j/2)
                    let field = oval(18,6.5,14,0.78) + 0.48*oval(0,6.25,8,0.51)
                    let speckle = max(0,grain(i+23,j)-0.85)*field*(0.4+dust)
                    let creaseLine = 7.68 + 0.021*(u-27) + 0.06*sin(9*theta)
                    let folds = oval(28,creaseLine,5,0.085) + 0.6*oval(28,creaseLine-0.19,4,0.08)
                    luma -= 171*speckle + 16*folds + 5*(dust-0.5)
                    // Warm the thin skin of the mobile lids, with
                    // a softer sheen than the adjacent wet margin.
                    pigmentBias = 8*field*dust + 55*speckle + 10*socket
                    reliefBias = -0.13*folds - 0.095*pow(pore,7)
                    // Sub-ring relief in the same chart as the moving skin.
                    // Curl the nasal wings around the openings, with a softer
                    // central column and a paired ridge above the upper lip.
                    let ala = oval(6.3,5.32,2.35,0.46)
                    let sulcus = oval(8.2+0.55*(v-5),5.15,0.97,0.53)
                    let tip = oval(0,5.9,4.3,0.51)
                    let column = oval(0,4.88,1.65,0.36)
                    let ridge = oval(2.1+0.7*(4.3-v),4.03,1.15,0.67)
                    let pad = oval(0,3.28,11,0.48)
                    let crease = oval(0,2.35,7.9,0.21)
                    let hollow = oval(15.5,2.94,2.2,0.36)
                    // Keep the larger forms out of the pore roughness term.
                    form = 0.56*ala - 0.20*sulcus + 0.34*tip + 0.31*column
                    form += 0.23*ridge + 0.45*pad - 0.20*crease - 0.20*hollow
                    luma -= 16*sulcus + 12*crease + 19*hollow
                    pigmentBias += 13*pad + 4*ala
                    if fit.shape == .soft { luma += 10*socket + 5*fold }
                }
                // Follow the temples down to the ears beneath the longer crown.
                let edge = 10.44 - 2.24*RigMotion.ease((u-26)/20) - 2.25*RigMotion.ease((u-50)/25)
                let roots = relight ? 0.18*grain(i,7) + 0.14*sin(13*theta+0.7*v) : 0
                var fade = RigMotion.ease((v-edge+0.27*pore+0.07*sin(16*theta)+roots)/0.74)
                if fit != nil {
                    // Back the floating fringe with short roots, increasing
                    // coverage up to the buried edge of the solid crown.
                    let fringe = v-edge+0.19*grain(i,2)+0.12*sin(11*theta)
                    fade = max(fade,RigMotion.ease((fringe+0.34)/0.98))
                }
                if relight {
                    // The short hairs turn back towards the ear. Let their
                    // roots pick up density before the solid crown begins.
                    let temple = RigMotion.ease((u-21)/14)*(1-RigMotion.ease((u-65)/14))
                    let sweep = Float(i) + 2.2*(v-9)*sin(theta)
                    let lane = Int(floor(sweep))
                    let a = grain(lane,7), b = grain(lane+1,7)
                    let strand = a + (b-a)*RigMotion.ease(sweep-Float(lane))
                    let depth = v-edge + 0.54*strand + 0.19*pore
                    let density = RigMotion.ease((depth+0.09)/1.19)
                    // Vary strand contrast rather than darkening the whole scalp.
                    luma *= 1 + temple*density*(0.5-strand)*0.20
                }
                luma *= 1 - (0.64-0.13*pore)*max(fade,0.56*oval(46,8.5,5,1.35))
                if fit != nil {
                    // Match the dark undercoat where the fringe meets the
                    // skin. Vary the roots along the direction of the part.
                    let sweep = (v-10)*(2.2*sin(3*theta)-1.8)
                    let x = Float(i) + sweep + 0.63*sin(11*theta+2*v)
                    let k = Int(floor(x))
                    let shaft = grain(k,51) + (grain(k+1,51)-grain(k,51))*(x-Float(k))
                    let bend = 0.08*sin(12*theta+v)+0.08*sin(5*theta)
                    let bed = RigMotion.ease((v-edge+0.10+0.32*shaft+bend)/0.84)
                    luma += (50+27*shaft-luma)*bed
                    fade = max(fade,bed)
                }
                if relight {
                    // Red is indirect visibility. Green is perceptual roughness.
                    // Keep pores, the lid creases and stubble in the same UV
                    // chart as the pigment, including the mobile upper lid.
                    let oil = oval(0,7,7,2.1) + 0.6*oval(0,9.7,18,0.7)
                    let shade = 0.24*socket + 0.005*crease + 0.12*fold + 0.29*fade
                    let dry = fit == nil ? 0.11*fade : 0.24*fade + 0.075*socket
                    let gloss = 0.54 - 0.14*oil + 0.18*beard + dry
                    packed += [UInt8(255*(1-min(0.65,shade))),
                               UInt8(255*min(1,gloss + 0.07*(pore-0.5) - 0.34*reliefBias)),0,255]
                    let relief = pore*(0.09 + 0.10*beard) - 0.006*crease
                    heights.append(relief - 0.10*fold - 0.08*socket + reliefBias + form)
                }
                func code(_ x: Float) -> UInt8 { UInt8(max(0,min(255,x))) }
                pixels += [code(luma + 6*flush), code(luma - 17*flush + 9*beard - pigmentBias),
                           code(luma - 11*flush + 17*beard - 0.72*pigmentBias), 255]
            }
        }
        guard let map = SceneMesh.BaseColor(width: width, height: height, rgba: pixels) else { throw RenderError.resources }
        var result = Complexion(pigment: map)
        if relight {
            var normals = [UInt8]()
            normals.reserveCapacity(packed.count)
            for y in 0..<height {
                for x in 0..<width {
                    func h(_ i: Int, _ j: Int) -> Float {
                        heights[max(0,min(height-1,j))*width + (i+width)%width]
                    }
                    let n = simd_normalize(V(h(x-1,y)-h(x+1,y), h(x,y-1)-h(x,y+1), 1))
                    normals += [UInt8(128+127*n.x), UInt8(128+127*n.y), UInt8(128+127*n.z), 255]
                }
            }
            guard let detail = SceneMesh.LinearTexture(width: width, height: height, rgba: normals),
                  let finish = SceneMesh.LinearTexture(width: width, height: height, rgba: packed)
            else { throw RenderError.resources }
            result.normal = detail
            result.finish = finish
        }
        return result
    }

    // Double topstitching and bound edges follow the moving fabric UVs.
    static func pocket(wetness: Float, field: Bool = false, humanLight: Bool = false) throws -> SceneMesh.Material {
        var dye = [UInt8](), relief = [UInt8]()
        // Height in texels. Bias folds fan out from the snap and dissipate
        // at the bound edges. Differentiate in material space so these ride
        // on the coarser, moving tangent frame without painting shadows.
        func wrinkle(_ x: Float, _ y: Float) -> Float {
            let dx = x - 47.5, dy = y - 14
            let falloff = RigMotion.ease((min(x,95-x,y,95-y)-4)/10)
            let radius = hypot(dx,dy)
            let tension = exp(-radius/33) * RigMotion.ease((radius-4)/6)
            let fan = sin(9*atan2(dy,dx) + 0.1*radius)
            let gather = sin(0.36*dx + 0.9*sin(0.13*y) + 0.05*y)
            return falloff * (2.4*tension*fan + 0.68*gather*exp(-y/64))
        }
        for y in 0..<96 {
            for x in 0..<96 {
                let edge = min(x,95-x,y,95-y)
                let line = min(x,95-x) == edge ? y : x
                let stitch = (edge == 4 || edge == 7) && line % 5 < 3
                let twill = (x+2*y) % 5 - 2
                let tone = twill*3 + (stitch ? 35 : 0) - (edge < 3 ? 34 : 0)
                let radius = hypot(Float(x)-47.5,Float(y)-14)
                if radius < 5 {
                    let cap: UInt8 = radius < 4 ? 68 : 32
                    dye += [cap,cap,cap,255]
                } else {
                    dye += field ? [UInt8(48+tone),UInt8(110+tone),UInt8(119+tone),255] :
                        [UInt8(188+tone),UInt8(89+tone),UInt8(42+tone),255]
                }
                let slope = edge == 2 ? 44 : (edge == 3 ? -44 : 0)
                let nx = (x < 48 ? 1 : -1) * (min(x,95-x) == edge ? slope : 0)
                let ny = (y < 48 ? 1 : -1) * (min(y,95-y) == edge ? slope : 0)
                if radius < 5 {
                    relief += [UInt8(128+(x-48)*14),UInt8(128+(y-14)*14),235,255]
                } else {
                    let u = Float(x), v = Float(y)
                    let sx = Int(62*(wrinkle(u-1,v)-wrinkle(u+1,v)))
                    let sy = Int(62*(wrinkle(u,v-1)-wrinkle(u,v+1)))
                    relief += [UInt8(clamping: 128+nx+6*twill+sx),UInt8(clamping: 128+ny-5*twill+sy),250,255]
                }
            }
        }
        guard let tint = SceneMesh.BaseColor(width: 96, height: 96, rgba: dye),
              let weave = SceneMesh.LinearTexture(width: 96, height: 96, rgba: relief),
              let finish = SceneMesh.MetallicRoughness(metallic: 0, roughness: field ? 0.64 : 0.77),
              let material = SceneMesh.Material(handle: .init(rawValue: Surface.flap.rawValue),
                linearColor: [1,1,1], baseColor: tint, metallicRoughness: finish, normalMap: weave, normalScale: 0.65,
                emissiveFactor: .zero, clearcoatFactor: wetness*0.78, clearcoatRoughnessFactor: wetFinish(wetness, humanLight: humanLight))
        else { throw RenderError.resources }
        return material
    }

    // The water film follows a rough woven substrate. Keep the original
    // weather amount and clearcoat strength on both pocket and jacket.
    static func wetFinish(_ wetness: Float, humanLight: Bool) -> Float {
        guard wetness > 0 else { return 0 }
        return humanLight ? 0.43 - 0.06*wetness : 0.2
    }

    /// Periodic shaft and clump slopes. One chart wraps the crown and
    /// follows each lock. The two edge samples must match at the seam.
    private static func combedHair(varied: Bool) throws -> (SceneMesh.BaseColor, SceneMesh.LinearTexture) {
        let width = 128, height = 64
        var pigment = [UInt8](), normals = [UInt8]()
        pigment.reserveCapacity(width*height*4)
        normals.reserveCapacity(width*height*4)
        for y in 0..<height {
            let v = Float(y)/Float(height-1)
            for x in 0..<width {
                // With clamp sampling, matching the two endpoint texels is
                // insufficient. Mirror the entire half row so every dyadic
                // edge block also matches after mip reduction.
                let column = min(x, width - 1 - x)
                let a = 2*Float.pi*Float(column)/Float(width-1)
                let comb = a + 0.09*sin(a*3+v*4) + 0.16*v
                let lock = cos(11*comb + 0.7*sin(4*comb))
                let fiber = sin(37*comb + v*2)
                let flow = varied ? RigMotion.ease((Float(column)-16)/16)*(1-RigMotion.ease((v-0.69)/0.3)) : 0
                let ridge = sin(Float(column)*2.71 + 2.4*sin(comb*5+v) + 4*v)
                // Break the bright band across the crown into narrow
                // locks. Keep the rear seam mirrored at every mip level.
                let bundle = 0.56*sin(19*comb+0.41*ridge) + 0.44*ridge
                let tone = 152 + 22*lock + 15*fiber + 10*cos(22*comb) + flow*37*bundle
                pigment += [UInt8(tone+6), UInt8(tone), UInt8(tone-5),255]
                let slope = 25*sin(11*comb + 0.7*sin(4*comb)) - 14*cos(37*comb + v*2)
                let bend = flow*15*sin(13*comb+1.6*v)
                normals += [UInt8(128+slope+flow*29*ridge), UInt8(128+4*lock+bend), 249,255]
            }
        }
        guard let color = SceneMesh.BaseColor(width: width, height: height, rgba: pigment),
              let normal = SceneMesh.LinearTexture(width: width, height: height, rgba: normals)
        else { throw RenderError.resources }
        return (color, normal)
    }

    static func materials(secondary: Bool, layered: Bool, wetness: Float, humanLight: Bool = false, fit: RigFace? = nil) throws -> [SceneMesh.Material] {
        var pores = [UInt8](), skinFinish = [UInt8](), faceFinish = [UInt8]()
        var iris = [UInt8](), sclera = [UInt8](), fibers = [UInt8](), fiberNormals = [UInt8]()
        for y in 0..<64 {
            for x in 0..<64 {
                let noise = grain(x,y)
                pores += [UInt8(106 + 43*noise), UInt8(106 + 43*grain(y+3,x)), 252, 255]
                let tZone = abs(x-32) <= 2 && (22...50).contains(y)
                let socket = (3...10).contains(abs(x-32)) && (33...42).contains(y)
                let scalp = y >= 48 || (abs(x-32) > 12 && y > 36)
                let base: Float = scalp ? 196 : (socket ? 147 : (tZone ? 103 : 121))
                faceFinish += [255, UInt8(base + 24*noise), 0, 255]
                let shadow = fit == nil ? 0 : RigFace.contact(u: (Float(x)+0.5)/64, v: (Float(y)+0.5)/64)
                skinFinish += [UInt8(255*(1-shadow)), UInt8(121 + 24*noise + 55*shadow), 0, 255]
                let strandX = x + Int(3 + 2.4*sin(Float(y)*0.092))
                let lock = grain(strandX/4,1)
                let fiber = UInt8(108 + 61*grain(strandX,1) + 56*lock + 26*noise)
                if layered {
                    // Move continuously along the lock instead of snapping
                    // the strand pattern a whole texel at a time. Prefilter
                    // across the grain before deriving the tangent slope.
                    let flow = Float(x) + 3 + 2.4*sin(Float(y)*0.092)
                    func shaft(_ column: Int) -> Float {
                        let clump = grain((column+4)/4,1)
                        return 0.52*grain(column,1) + 0.48*clump
                    }
                    let k = Int(floor(flow))
                    let blend = flow - Float(k)
                    func sample(_ i: Int) -> Float { shaft(i)*(1-blend) + shaft(i+1)*blend }
                    let left = sample(k-1), right = sample(k+1)
                    let signal = (left + 2*sample(k) + right)*0.25
                    let lift = (1 - Float(y)/63) * 26
                    let value = Int(118 + 104*signal + 6*noise + lift)
                    fibers += [UInt8(clamping: value + 5),UInt8(clamping: value),UInt8(clamping: value - 4),255]
                    fiberNormals += [UInt8(128 + 85*(right-left)), UInt8(124 + 8*noise), 244, 255]
                } else {
                    fibers += [fiber,fiber,fiber,255]
                    let slope = grain(strandX+1,1) - grain(strandX-1,1)
                    fiberNormals += [UInt8(128 + 89*slope), UInt8(116 + 24*noise), 234, 255]
                }
                let u = (Float(x) - 31.5) / 32, v = (Float(y) - 31.5) / 32
                // Recess the corners and darken beneath the upper lid.
                let corner = RigMotion.ease((abs(u)-0.49)/0.5)
                let shade = 0.29*RigMotion.ease((v+0.18)/0.99) + 0.44*corner
                if humanLight {
                    // Shade the exposed globe under both lid margins.
                    // Carry a warmer, narrower crescent into each canthus.
                    let rim = RigMotion.ease((abs(v+0.04)+0.36*u*u-0.55)/0.55)
                    let warmth = max(corner,rim)
                    let white = 246*(1-shade)*(1-0.22*rim)
                    sclera += [UInt8(white+27*warmth), UInt8(white-9*warmth), UInt8(white-12*warmth), 255]
                } else {
                    let white = 246*(1-shade)
                    sclera += [UInt8(white+6*corner), UInt8(white-12*corner), UInt8(white-10*corner), 255]
                }
                let radius = sqrt(u*u + v*v)
                let strand = Int(13 * sin(atan2(v,u) * 37) + 16*noise - 10*v)
                if humanLight {
                    // Radial fibres break up the collarette. Both dark
                    // boundaries soften before mip construction.
                    let a = atan2(v,u)
                    let rays = sin(53*a + 2*radius) + 0.6*cos(31*a - 4*radius)
                    let aperture = fit.map { $0.pupilRadius - 0.045 } ?? 0.34
                    let opening = RigMotion.ease((radius-aperture)/0.09)
                    let rim = RigMotion.ease((0.99-radius)/0.20)
                    let pigment: Float = fit?.shape == .soft ? 92 : 65
                    let amber = opening*rim*(pigment + 12*rays + 11*noise)
                    // The rectangular pigment chart wraps a convex cap.
                    // Grade the corners into the surrounding white beyond
                    // the dark limbal ring instead of outlining the patch.
                    let outside = RigMotion.ease((radius-0.88)/0.22)
                    let transition = outside*(123 - 24*v)
                    iris += [UInt8(13 + amber + transition), UInt8(9 + 0.64*amber + 0.92*transition),
                             UInt8(8 + 0.36*amber + 0.87*transition),255]
                } else if radius < 0.41 { iris += [13,10,9,255] }
                else if radius > 0.86 { iris += [39,29,23,255] }
                else { iris += [UInt8(68 + strand),UInt8(47 + strand),31,255] }
            }
        }
        guard let normal = SceneMesh.LinearTexture(width: 64, height: 64, rgba: pores),
              let faceData = SceneMesh.LinearTexture(width: 64, height: 64, rgba: faceFinish),
              let skinData = SceneMesh.LinearTexture(width: 64, height: 64, rgba: skinFinish),
              let eye = SceneMesh.BaseColor(width: 64, height: 64, rgba: iris),
              let white = SceneMesh.BaseColor(width: 64, height: 64, rgba: sclera),
              let fiberMap = SceneMesh.LinearTexture(width: 64, height: 64, rgba: fiberNormals),
              let hair = SceneMesh.BaseColor(width: 64, height: 64, rgba: fibers) else { throw RenderError.resources }
        let face = try complexion(relight: humanLight, fit: fit)
        let comb = humanLight && layered ? try combedHair(varied: fit != nil) : nil
        guard let uniform = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [255,255,0,255]),
              let cornea = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128,128,255,255])
        else { throw RenderError.resources }
        return try Surface.allCases.filter {
            ($0 != .flap || secondary) && (layered || ($0 != .lining && $0 != .wisps))
        }.map { surface in
            if layered && surface == .flap { return try pocket(wetness: wetness, humanLight: humanLight) }
            var (color, rough, coat) = surface.finish
            if let fit {
                switch surface {
                case .face: color = fit.shape == .soft ? [0.51,0.256,0.176] : [0.365,0.153,0.082]
                case .skin: color = fit.shape == .soft ? [0.38,0.176,0.123] : [0.244,0.101,0.059]
                case .lip: color = fit.shape == .soft ? [0.44,0.148,0.124] : [0.30,0.117,0.089]
                case .tear: coat = 0.81
                case .mouth: color = [0.066,0.011,0.012]
                default: break
                }
            }
            var data: SceneMesh.LinearTexture?
            switch surface {
            case .face: data = face.finish ?? faceData
            case .skin: data = skinData
            case .hair, .wisps: break
            default:
                if humanLight, Self.finish(for: surface.rawValue) != nil { data = uniform }
            }
            let tint: SceneMesh.BaseColor?
            switch surface {
            case .face: tint = face.pigment
            case .iris: tint = eye
            case .lip, .enamel, .mouth: tint = try fit?.pigment(surface)
            case .sclera: tint = white
            case .hair: tint = comb?.0 ?? hair
            case .wisps: tint = hair
            default: tint = nil
            }
            let fibers = surface == .hair || surface == .wisps
            let detail: SceneMesh.LinearTexture?
            switch surface {
            case .face: detail = face.normal ?? normal
            case .skin: detail = normal
            case .iris: detail = humanLight ? cornea : nil
            case .hair: detail = comb?.1 ?? fiberMap
            case .wisps: detail = fiberMap
            default: detail = nil
            }
            let scale: Float
            if fibers { scale = 0.68 }
            else if surface == .iris && humanLight { scale = 0 }
            else if detail == nil || (humanLight && surface == .face) { scale = 1 }
            else { scale = 0.22 }
            let groom = layered && fibers
            let finish = groom ? 0.77 - wetness*0.08 : rough
            let film: Float = fit != nil && (surface == .tear || surface == .iris) ? 0.12 : 0.17
            guard let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: finish),
                  let material = SceneMesh.Material(handle: .init(rawValue: surface.rawValue), linearColor: color,
                    baseColor: tint, metallicRoughness: factors,
                    metallicRoughnessMap: data, normalMap: detail,
                    normalScale: scale, emissiveFactor: .zero,
                    clearcoatFactor: coat, clearcoatRoughnessFactor: coat > 0 ? film : 0)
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
    let face: RigFace?

    /// Increasing U and V define the outward direction. Duplicate UV seams
    /// retain the same shading normal on closed profiles.
    private mutating func patch(_ surface: Surface, _ bone: Bone, _ w: Int, _ h: Int,
                                closed: Bool = false, tip: V? = nil, control: RigExpression? = nil,
                                panel: RigSecondary.Joint? = nil, join: Bool = false,
                                weight: (Float, Float) -> Float = { _,_ in 1 }, point: (Float, Float) throws -> V) throws {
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
                let a = try point(closed ? t-du : max(0,t-du), v)
                let b = try point(closed ? t+du : min(1,t+du), v)
                var tangent = unit(b - a)
                let up = try point(t, min(1,v+dv)) - point(t, max(0,v-dv))
                var normal = unit(simd_cross(tangent, up))
                if j == 0, tip != nil {
                    let tilt = V(0,-0.65,0)
                    normal = unit(normal + (tilt - tangent*simd_dot(tilt,tangent)))
                }
                let p = try point(t,v)
                var uv = SIMD2(u,v)
                if face != nil && surface == .skin {
                    uv.y = bone == .head ? RigFace.earV(v) : RigFace.handV(v)
                }
                let lash = surface == .wisps && control == .lid
                if lash { uv.y = 1-v }
                if surface == .wisps && control == .brow {
                    // Run the filtered fibres along the arch, with the
                    // tapered end towards each temple. Rotate the tangent
                    // with the UV axes so the highlight follows the hairs.
                    let side: Float = p.x > 0 ? 1 : -1
                    let root = side > 0 ? 1-u : u
                    // Expose the filtered edges of the central fibre.
                    // The old narrow crop made a solid ink-like band.
                    let spread: Float = face == nil ? 0.22 : 0.30 + 0.035*cos(5*root)
                    uv = [0.5 + side*spread*(v-0.5), 0.24 + 0.76*root]
                    tangent = side*simd_cross(normal,tangent)
                }
                if surface == .face && control == .lid {
                    // Sample the adjacent socket in bind space so the tint
                    // travels with the closing eyelid.
                    uv.x = 0.5 + 4.05*p.x
                    uv.y = (8 + (p.y-1.619)/0.017)/14
                    // The outer triangles fold inside the head. Interpolate
                    // the exposed lid towards the orbit at that junction.
                    let orbit = V(5.5*p.x,0.15,1)
                    let blend = max(v, RigMotion.ease((abs(2*u-1)-0.25)/0.55))
                    let aligned = unit(orbit - tangent*simd_dot(orbit,tangent))
                    normal = unit(simd_mix(normal, aligned, V(repeating: blend)))
                }
                vertices.append(.init(position: p + V(0,lift,0), normal: normal,
                                      uv: uv, tangent: SIMD4(tangent,lash ? -1 : 1)))
                var joint = bone.rawValue, parent = bone.rawValue
                var amount: Float = 1
                if let control, performance {
                    // The cavity's upper edge follows the upper lip.
                    // Weighting it entirely to the corners lifts its centre
                    // above the vermilion during a pitched, closed smile.
                    let upperEdge = face != nil && surface == .mouth && v == 1
                    joint = upperEdge ? RigExpression.upper.rawValue : control.rawValue
                    amount = weight(u,v)
                    if control == .lower || control == .upper { parent = RigExpression.corner.rawValue }
                }
                if face != nil && surface == .face && control == nil && performance {
                    // Carry the smile into the cheek and nasolabial fold.
                    // Zero the field before either the nose or lower lid.
                    let radius = abs(p.x)
                    let falloff = RigMotion.ease((1.603-p.y)/0.022)
                    let cheek = exp(-pow((radius-0.034)/0.017,2) - pow((p.y-1.56)/0.024,2))*falloff
                    let front = RigMotion.ease((p.z-0.045)/0.034)
                    let outside = RigMotion.ease((radius-0.017)/0.012)
                    if cheek*front*outside > 0.001 {
                        joint = RigExpression.corner.rawValue
                        amount = 0.62*cheek*front*outside
                    }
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
        var lower = start
        if join {
            guard let previous = groups.last, previous.indexRange.upperBound == start,
                  previous.material.rawValue == surface.rawValue else { throw RenderError.resources }
            lower = previous.indexRange.lowerBound
            groups.removeLast()
        }
        guard let group = SceneMesh.Submesh(indexRange: lower..<indices.count,
                                             material: .init(rawValue: surface.rawValue)) else { throw RenderError.resources }
        groups.append(group)
    }

    // Pairs share a root chain. Flare over the temples, then comb back
    // toward the part. The second layer peels away near the tip.
    mutating func sweptLocks() throws {
        for strip in 0..<RigTailoring.locks*2 {
            let guide = strip % RigTailoring.locks
            let side: Float = guide.isMultiple(of: 2) ? -1 : 1
            let lane = Float(guide/2)
            let angle = 0.67 + lane*0.335
            let offset = Self.grain(guide,21)
            let companion = strip >= RigTailoring.locks
            try patch(.wisps, .head, 1, 3, join: strip != 0) { u,v in
                let wave = sin(.pi*v)
                let root = 1.743 + 0.008*offset
                let tip = 1.655 - 0.009*lane + 0.009*offset
                let y = tip + (root-tip)*v + (companion ? 0.007*(1-v) : 0)
                let arc = angle - 0.36*v + (0.18*offset-0.09)*wave
                let splay: Float = companion ? 0.062*(1-v) : 0
                let a = side*(arc+splay) + (u-0.5)*(0.085+0.072*wave)
                let r = sqrt(max(0.03,1-pow(max(0,y-1.657)/0.105,2)))
                let tuft = (0.005 + offset*0.005)*wave + (companion ? 0.0015 : 0)
                let width = (0.087+tuft)*r
                return [width*sin(a)+0.004*v,y,(0.115+tuft)*r*cos(a)-0.004]
            }
        }
    }

    // Guide ribbons first, then their finer companions in the same order.
    // Keep them in one draw. Every pair has a distinct sweep, taper and part.
    mutating func movingSurfaces(joinLocks: Bool) throws {
        typealias Layout = RigMovingSurfaces
        for ribbon in 0..<Layout.ribbons {
            let strand = ribbon % Layout.strands
            let follower = ribbon >= Layout.strands
            let part = Float(strand) - 0.5 * Float(Layout.strands-1)
            let side: Float = strand.isMultiple(of: 2) ? -1 : 1
            let texture = Self.grain(strand,4)
            let tip = 1.661 + 0.012*texture + 0.003*cos(part*1.4)
            let curl = (Self.grain(ribbon,11)-0.5)*0.007
            let sweep: Float = part < -2 ? -0.003 : 0.009
            try patch(.wisps, .head, 1, Layout.nodes-1, join: joinLocks || ribbon > 0) { u,v in
                let arch = sin(.pi*v)
                let track = 0.011*part*(1 - 0.45*v) + (sweep + 0.004*texture)*arch
                let wisp: Float = follower ? side*(0.0038*(1-v) + 0.002*arch) : 0
                // Leave a transparent margin for the three filtered fibers.
                let width: Float = (follower ? 0.0046 : 0.0052) + (0.0007+0.001*texture)*arch
                let x = track + wisp + curl*(1-v)*(1-2*arch) + (u-0.5)*width
                let end = tip + (follower ? side*0.004 : 0)
                let y = end + (1.739-end)*v
                let radius = 1 - pow(x/0.09,2) - pow((y-1.657)/0.105,2)
                let z = 0.113*sqrt(max(0.03,radius)) + (0.010+0.003*texture-0.001*abs(part))*arch
                    + (follower ? 0.0018*(1-v) : 0)
                return [x,y,z]
            }
        }
        for outer in [false,true] {
            try patch(outer ? .flap : .lining, .chest, Layout.columns-1, Layout.rows-1) { u,v in
                let hem = (outer ? Float(0.006) : 0)*(1-v)
                // Turn the facing back towards the top stitching.
                let depth: Float = outer ? 0.153 - 0.008*v*v*v : 0.147 - 0.004*v*v
                let fold = 0.003*sin(6*Float.pi*u + 2*v)*(1-v)
                return [0.11*(u-0.5),1.225+0.119*v+0.009*abs(u-0.5)+hem,depth+fold]
            }
        }
    }

    mutating func jacketFlap() throws {
        // A folded pocket cover held by its upper seam. The existing front
        // panel reaches at most z = 0.140 in the short and tall bind meshes.
        func crease(_ u: Float, _ v: Float) -> Float { sin(6*Float.pi*u + 2*v) }
        try patch(.flap, .chest, 10, 5, panel: .flap, weight: { u,v in
            // Fold valleys resist lifting while crests catch the gust.
            (1-v) * (0.8 + 0.2 * crease(u,v))
        }) { u,v in
            let x = 0.11*(u-0.5)
            let fold = 0.003*crease(u,v)*(1-v)
            return [x,1.231+0.113*v+0.009*abs(u-0.5),0.146+fold]
        }
    }

    // Sleeves and the grip fixture join open profiles on a single rigid bone. For a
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
                    throw RenderError.badCommand("Exposed study seam")
                }
            }
        }
        guard faces >= 6 else { throw RenderError.badCommand("Missing study seam support") }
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

    // The palm press exposes the inside of the study hand. Close the tips
    // and bury each root inside the palm, including the offset thumb.
    private mutating func contactHand(_ hand: Bone, side: Float, cuff: Range<Int>?) throws {
        let x = side * 0.259
        let first = indices.count
        try patch(.skin, hand, 10, 3, closed: true, tip: V(x,0.738,0.052)) { u,v in
            let a = 2*Float.pi*u
            let width = 0.036 + 0.010*sin(.pi*v) - 0.009*v*v
            return [x + (0.021 + 0.004*sin(.pi*v))*sin(a), 0.748 + 0.127*v,
                    0.052 - 0.017*v + width*cos(a)]
        }
        let palm = first..<indices.count
        if let cuff { try Self.checkRim(cuff, inside: palm, vertices: vertices, indices: indices) }
        for i in 0..<5 {
            let thumb = i == 4
            let endY: Float = [0.704,0.686,0.679,0.685,0.752][i]
            let endZ = 0.022 + 0.020*Float(i)
            let rootZ: Float = thumb ? 0.059 : 0.049 + (Float(i)-1.5)*0.015
            let curl: Float = side * (thumb ? 0.042 : 0.016)
            let tip = V(x-curl,endY,endZ)
            try patch(.skin, hand, 6, 2, closed: true, tip: tip) { u,v in
                let t = 0.10 + 0.90*v
                let a = 2*Float.pi*u
                let r: Float = (thumb ? 0.013 : 0.0096) * (0.75 + 0.25*min(1,2*v))
                let base: Float = thumb ? 0.811 : 0.774
                return [x - curl*(1-t)*(1-t) + r*sin(a), endY + t*(base-endY),
                        endZ + t*(rootZ-endZ) + r*cos(a)]
            }
            let cap = vertices.count-1
            try Self.checkRim((cap-7)..<cap, inside: palm, vertices: vertices, indices: indices)
        }
    }

    mutating func hands(_ grip: RigGrip?, layered: Bool, cuffRims: [Range<Int>]) throws {
        guard cuffRims.isEmpty || cuffRims.count == 2 else { throw RenderError.resources }
        for side: Float in [-1,1] {
            if side > 0, let grip { try grippingHand(grip); continue }
            let hand: Bone = side < 0 ? .leftHand : .rightHand
            if layered {
                try contactHand(hand, side: side, cuff: side < 0 ? cuffRims.first : cuffRims.last)
                continue
            }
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

    static let neckSides = 16, headColumns = 32

    mutating func head(layered: Bool, tailored: Bool, neck: (strip: Range<Int>, top: Range<Int>)?) throws {
        // Chin, lower lip, nasal bridge, orbital rim and cranial vault.
        // Return the lowest ring under the chin into the neck. The next
        // ring keeps the projection of the chin clear of the mobile lip.
        let profile: [(Float, Float, Float, Float)] = [
            face == nil ? (1.507,0.030,0.053,0.036) : (1.507,0.030,0.039,0.010), (1.519,0.045,0.070,0.035),
            (1.533,0.056,0.087,0.020), (1.548,0.063,0.092,0.013),
            (1.563,0.069,0.094,0.012), (1.574,0.072,0.096,0.009),
            (1.584,0.074,0.096,0.006), (1.603,0.076,0.096,0.003),
            (1.619,0.076,0.097,0.003), (1.636,0.076,0.104,0.003),
            (1.652,0.078,0.106,0.001), (1.682,0.080,0.105,-0.002),
            (1.715,0.067,0.087,-0.004), (1.736,0.045,0.059,-0.01),
            (1.75,0.013,0.022,-0.01)
        ]
        let fit = face
        let recess: Float = tailored ? 0.0045 : 0
        let jaw = vertices.count, faceStart = indices.count, columns = Self.headColumns
        try patch(.face, .head, columns, profile.count-1, closed: true) { u, v in
            let f = v * Float(profile.count-1)
            let i = min(profile.count-2,Int(f))
            let a = profile[i], b = profile[i+1]
            let t = f - Float(i)
            let y = a.0 + t*(b.0-a.0)
            let theta = Self.azimuth(u)
            let jawOffset = 0.0014*exp(-pow((y-1.53)/0.035,2))
            let jawWidth: Float = fit?.shape == .soft ? -0.007 : (fit == nil ? 0 : 0.003)
            let contour = jawWidth*RigMotion.ease((1.59-y)/0.055)
            let x = sin(theta)*(a.1+t*(b.1-a.1)+contour) + jawOffset
            var z = cos(theta)*(a.2+t*(b.2-a.2)) + a.3+t*(b.3-a.3)
            if cos(theta) > 0 {
                // Split the bridge, tip and alar wings. Keep the cheek and
                // brow ridge proud of the orbital floor in three-quarter view.
                func bump(_ center: Float, _ level: Float, _ width: Float, _ height: Float) -> Float {
                    let dx = (abs(x)-center)/width, dy = (y-level)/height
                    return exp(-dx*dx - dy*dy)
                }
                z += 0.014*bump(0,1.603,0.012,0.029) + 0.014*bump(0,1.582,0.013,0.012)
                z += 0.010*bump(0.012,1.577,0.008,0.010)
                z += 0.010*bump(0.041,1.600,0.021,0.019)
                // Move the socket and brow rows together so the brow
                // remains supported throughout its 3 mm lift.
                let orbitY = min(1.636, max(1.619, y))
                z -= 1.16*recess*bump(0.0315,orbitY,0.022,0.009)
                // Keep the nasal bridge between the eyes in three-quarter view.
                z += 1.25*recess*bump(0,1.619,0.005,0.012)
                // Fill the cheek below the socket without moving the orbit
                // used to fit the mobile eyelid and brow.
                let cheek = RigMotion.ease((1.619-y)/0.024)
                z += cheek * (0.012*bump(0.056,1.580,0.024,0.032) + 0.003*bump(0.033,1.564,0.020,0.017))
                // Leave space behind the lips when the jaw opens.
                z -= 0.004*bump(0,1.544,0.021,0.008)
                z += 0.010*bump(0.046,1.621,0.024,0.020)
                z += 0.006*bump(0.030,1.635,0.027,0.010)
                z += 0.002*bump(0.011,1.558,0.011,0.015)
                z += 0.004*bump(0.037,1.533,0.020,0.014)
                z -= 0.0025*bump(0.023,1.562,0.007,0.012)
                z -= 0.002*bump(0.036,1.57,0.015,0.013)
                if let fit {
                    let soft = fit.shape == .soft
                    let chin = bump(0,1.521,0.022,0.009)
                    let arch = bump(0.049,1.588,0.019,0.015)
                    let plane = bump(0.043,1.563,0.015,0.019)
                    z += (soft ? -0.003 : 0.002)*chin + 0.0035*arch
                    z += (soft ? 0.004 : -0.002)*plane
                    z -= (soft ? 0.004 : 0.001)*bump(0,1.582,0.016,0.017)
                    z += 0.0015*bump(0.006,1.56,0.004,0.007)
                    z += 0.0018*bump(0.017,1.55,0.010,0.010)
                    z += 0.0014*bump(0,1.523,0.021,0.012)
                    z -= 0.0018*bump(0,1.591,0.009,0.012)
                }
            }
            return [x,y,z]
        }
        if let neck {
            try Self.checkRim(jaw..<(jaw+columns+1), inside: neck.strip, vertices: vertices, indices: indices)
            try Self.checkRim(neck.top, inside: faceStart..<indices.count, vertices: vertices, indices: indices)
        }
        // Only the two bands around the nose and brows need depth samples.
        let strip = columns * 6
        func band(_ row: Int) -> [V] {
            indices[(faceStart+row*strip)..<(faceStart+(row+2)*strip)].map {
                vertices[Int($0)].position - V(0,lift,0)
            }
        }
        let nose = band(4), forehead = band(8)
        for side: Float in [-1,1] {
            try patch(.skin, .head, 8, 3, closed: true) { u,v in
                // Concentric rings from the concha over the helix, with
                // the inner and outer rims embedded in the side of the head.
                if fit != nil {
                    // Offset the upper arc behind the ear canal. Roll the
                    // outer ring into the skull and tuck the lobe back in.
                    let a = 2*Float.pi*(u+0.036)
                    let r = 0.16+v, h = r*cos(a)
                    let lobe = RigMotion.ease((-h-0.35)/0.6)
                    let helix = sin(.pi*v)*(0.012+0.012*v)
                    let flare = 0.067 + helix + 0.003*v - 0.005*lobe
                    let z = 0.012 - 0.007*h - side*0.016*r*sin(a)*(1+0.17*h)
                    return [side*(flare+0.002*h),1.604+0.029*h,z]
                }
                let a = 2*Float.pi*u
                let r = 0.13 + v
                let h = r*cos(a)
                let projection = 0.065 + 0.020*sin(.pi*v) + 0.011*(v-0.5)
                let z = 0.013 - 0.006*h - side*0.015*r*sin(a)*(1+0.18*h)
                return [side*(projection + 0.006*h - 0.002*cos(2*a)),1.603+0.032*h,z]
            }
        }
        let crownStart = vertices.count
        try patch(.hair, .head, 22, 5, closed: true) { u,v in
            // Put the UV join behind the head, away from the visible part.
            let a = 2*Float.pi*(fit == nil ? u : u-0.5)
            let front = max(0,cos(a))
            let temple = exp(-pow((front-0.55)/0.17,2))
            let edge = 1.64 + 0.041*cos(a) + 0.006*temple - 0.003*sin(3*a) + 0.002*cos(8*a)
            // Behind the soft fringe, drop the middle of the hairline
            // slightly and break up the straight span across the forehead.
            var border = tailored ? edge - front*front*(0.003 + 0.0035*sin(6*a)) : edge
            if fit != nil {
                border -= front*(0.004 + 0.003*sin(7*a+0.4))
            }
            let y = border + (1.76-border)*sin(1.52*v)
            let r = sqrt(max(0.003,1-pow(max(0,y-1.657)/0.105,2)))
            let crown = sin(.pi*v)
            let sweep = 0.003*crown
            let wave = sin(7*a+v)*0.002 + 0.0025*sin(3*a-2*v)
            let width = 0.083 + 0.008*crown
            if tailored {
                let body = RigMotion.ease(v*2)
                let comb = 0.003*sin(5*a + 3*v) + 0.001*sin(9*a - 4*v)
                let rise = body*(0.007 + 0.002*cos(a-0.5) + comb*crown) - 0.72*wave*crown
                // A shallow, off-centre part and a looser opposing wave
                // interrupt the smooth dome. Fade to zero at the whorl.
                let part = exp(-pow((sin(a)+0.36-0.26*v)/0.23,2))*front
                let roll = (0.004 + comb - 0.007*part + 0.002*sin(8*a + 5*v))*crown
                // Embed the lower ring beneath the forehead so the finer
                // locks, rather than a continuous rim, define the hairline.
                let sideburn = RigMotion.ease((0.84-front)/0.52)*RigMotion.ease((cos(a)+0.31)/0.55)
                let depth = front * (0.009 + 0.002*sin(7*a)) + 0.0078*sideburn
                // The nape of the fitted crown previously ended outside
                // the cranium, leaving a rigid shelf in three-quarter view.
                let nape = RigMotion.ease((0.32-cos(a))/1.32)
                let roots: Float = fit == nil ? 0 : 0.001*front + 0.003*sideburn + 0.032*nape
                let inset = (depth+roots) * max(0, 1-5*v)
                return [(width+roll-inset)*r*sin(a)+0.006*body, y + rise + wave*crown - 0.006*part*crown,
                        (0.112 + 0.008*crown + roll-inset)*r*cos(a)-0.004]
            }
            return [width*r*sin(a)+sweep,y+wave*crown,(0.112+0.008*crown)*r*cos(a)-0.004]
        }
        if tailored {
            // Close the final latitude with an upward fan. The duplicate
            // seam has the same position and weights as its first vertex.
            let ring = crownStart + 5*23
            guard vertices.count < SceneMesh.vertexLimit, indices.count <= SceneMesh.indexLimit-66,
                  let cap = groups.popLast() else { throw RenderError.resources }
            let peak = UInt16(vertices.count)
            vertices.append(.init(position: [0.006,1.772+lift,-0.004], normal: [0,1,0],
                                  uv: [0.5,1], tangent: [1,0,0,1]))
            influences.append(influences[ring])
            for i in 0..<22 {
                let a = UInt16(ring+i)
                indices += [peak,a,a+1]
            }
            guard let closed = SceneMesh.Submesh(indexRange: cap.indexRange.lowerBound..<indices.count,
                                                material: cap.material) else { throw RenderError.resources }
            groups.append(closed)
        }
        // Overlapping tapered locks break up the part and the front edge.
        for i in 0..<9 {
            let x = Float(i-4)*0.014
            // Spend one span of each underlock on the fine fringe instead.
            try patch(fit == nil ? .hair : .wisps, .head, layered ? 2 : 3, 3, panel: .fringe, weight: { _,v in
                // Outer locks flex less. Keep each upper edge pinned.
                (1-v) * (1 - 0.22 * abs(x/0.056))
            }) { u,v in
                let arc = sin(.pi*v)
                let grain = Self.grain(i,17)
                // Turn gradually across the part. Opposed sweeps on two
                // adjacent guides can open a bright slit in the backing.
                let sweep = RigMotion.ease((Float(i)-0.5)/4.5)
                let direction: Float = tailored ? -0.38 + 0.88*sweep + 0.14*(grain-0.5)
                    : (i < 2 ? -0.25 : 0.68)
                // Taper the underside towards an uneven point below the
                // fine fibres instead of ending all locks in blunt bands.
                let taper: Float = layered ? (tailored ? 0.003 : 0.008)*(1-RigMotion.ease(3*v)) : 0
                let strand = (u-0.5)*(0.011+0.024*arc+0.005*v-taper)
                let offset = (x+strand)*(1-0.58*v) + direction*0.018*arc + 0.004*v
                let root = 1.674 + 0.004*sin(Float(i)*1.7) - 0.002*pow(x/0.056,2)
                let curl = layered ? (Self.grain(i,8)-0.5)*0.009*(1-v) : 0
                // Lift the opaque backing behind the fine fringe. Vary the
                // fall and lean by lock rather than chopping a straight edge.
                let ends = tailored ? 0.004*(grain-0.5) - 0.002*abs(x/0.056) : 0
                let lean: Float = tailored ? 0.006*direction : 0.005
                let y = root + 0.069*v + (ends + lean*(u-0.5))*(1-v) + curl
                let arch = pow((offset-0.002*arc)/0.089,2) + pow((y-1.657)/0.107,2)
                let z = 0.120*sqrt(max(0.03,1-arch)) - 0.014 + 0.011*arc + 0.005*sin(.pi*u)*arc
                // Curve the opaque backing into the scalp. Let the finer
                // translucent guides form the free edge of the fringe.
                let tuck = tailored ? (0.008 + 0.002*sin(.pi*u))*pow(1-v,2) - 0.003*arc : 0
                return [offset,y,z-tuck]
            }
        }
        try features(nose: nose, forehead: forehead, ridge: profile[9].0, recess: recess, tailored: tailored, layered: layered)
    }

    // Project onto the frontmost triangle of the authored head from +Z.
    // Only evaluated when constructing the study, including tangent samples.
    private static func faceDepth(_ triangles: [V], x: Float, y: Float) throws -> Float {
        var depth = -Float.infinity
        for i in stride(from: 0, to: triangles.count, by: 3) {
            let a = triangles[i], b = triangles[i+1] - a, c = triangles[i+2] - a
            let det = b.x*c.y - b.y*c.x
            guard det > 1e-10 else { continue }
            let u = ((x-a.x)*c.y - (y-a.y)*c.x)/det
            let v = (b.x*(y-a.y) - b.y*(x-a.x))/det
            if u >= 0, v >= 0, u+v <= 1 { depth = max(depth, a.z + u*b.z + v*c.z) }
        }
        guard depth.isFinite else { throw RenderError.badCommand("Missing study face support") }
        return depth
    }

    // The 3 mm lift can cross the ridge between its endpoints.
    private static func browSupport(_ forehead: [V], ridge: Float, x: Float, y: Float) throws -> ClosedRange<Float> {
        let rest = try faceDepth(forehead, x: x, y: y)
        let raised = try faceDepth(forehead, x: x, y: y+0.003)
        let peak = ridge > y && ridge < y+0.003 ? try faceDepth(forehead, x: x, y: ridge) : rest
        return min(rest,raised,peak)...max(rest,raised,peak)
    }

    // A strip can cut into the head between perfectly supported vertices.
    // Subdivide the diagonal too. The fitted arch crosses the orbital
    // ridge between the original quarter samples at full lift.
    private func checkFaceStrip(from start: Int, clearance: Float, steps: Int = 4,
                                supportAt: (Float, Float) throws -> ClosedRange<Float>) throws {
        for i in stride(from: start, to: indices.count, by: 3) {
            let a = vertices[Int(indices[i])].position - V(0,lift,0)
            let b = vertices[Int(indices[i+1])].position - V(0,lift,0)
            let c = vertices[Int(indices[i+2])].position - V(0,lift,0)
            for j in 0...steps {
                for k in 0...(steps-j) {
                    let p = a + (b-a)*(Float(j)/Float(steps)) + (c-a)*(Float(k)/Float(steps))
                    let support = try supportAt(p.x, p.y)
                    guard p.z > support.upperBound, p.z - support.lowerBound <= clearance
                    else { throw RenderError.badCommand("Invalid study face clearance") }
                }
            }
        }
    }

    private mutating func features(nose: [V], forehead: [V], ridge: Float, recess: Float, tailored: Bool, layered: Bool) throws {
        let fit = face
        for side: Float in [-1,1] {
            let opening = indices.count
            try patch(.mouth, .head, 2, 1) { u,v in
                let t = 2*u-1
                // Keep both rows below the fold at the tip of the nose.
                let x = 0.008*side+0.00425*t
                let y = 1.5717 + 0.0007*side*t + 0.0036*(v-0.5)*(1-0.31*t*t)
                let z = try Self.faceDepth(nose, x: x, y: y)
                return [x,y,z+0.00085]
            }
            try checkFaceStrip(from: opening, clearance: 0.0012) { x,y in
                let z = try Self.faceDepth(nose, x: x, y: y)
                return z...z
            }
            let cx: Float = side*0.0315
            // Seat the whole eye assembly together to preserve lid clearance.
            func eye(_ u: Float, _ v: Float) -> V {
                let t = 2*u-1
                let x = cx + 0.015*t
                // Close down the canthi without collapsing the end triangles.
                // The temporal corner sits a little higher. Keep the tear
                // line continuous and give the outer corner a smaller opening.
                let aperture = tailored ? 1 - 0.65*t*t - 0.065*side*t*(1-t*t) : 1 - 0.66*t*t
                let y = 1.619 + side*0.0016*t + 0.011*(v-0.46)*aperture
                let z = 0.104 - 0.006*side*t - 0.005*t*t - 0.006*(v-0.5)*(v-0.5)
                // Keep a visible arc of the globe between the iris and
                // the raised cheek, fading back into the temporal corner.
                let arc: Float = tailored ? 0.0016*RigMotion.ease(1-abs(side*t-0.6)/0.4) : 0
                return [x,y,z-recess+arc]
            }
            try patch(.sclera, .head, 5, 2, point: eye)
            try patch(.iris, .head, 3, 2, control: .gaze) { u,v in
                let t = 2*u-1, s = 2*v-1
                let x = t*sqrt(1-0.34*s*s), y = s*sqrt(1-0.34*t*t)
                return [cx+0.0061*x,1.6197+0.0051*y,0.106-recess-0.0023*side*x-0.0019*(x*x+y*y)]
            }
            try patch(.tear, .head, 5, 1) { u,v in
                let rim = 1 - 0.25*pow(2*u-1,2)
                if fit != nil {
                    // Roll the lower edge of the wet margin under the cheek.
                    // Retain depth across the strip as it narrows in front.
                    return eye(u,0) + V(0,0.001*(v-1)*rim,0.0004+0.0018*(v-1))
                }
                return eye(u,0) + V(0,0.0025*(v-1)*rim,0.0004)
            }
            func lid(_ u: Float, _ v: Float) -> V {
                // Keep the mobile centre clear of the gaze patch. Only
                // the outermost strip turns back into the orbital rim.
                let t = 2*u-1
                if tailored {
                    // Roll the rim back into the socket at both corners.
                    // Raise the central fold where the levator pulls the lid.
                    let inner = 1 - t*t
                    let fold = sin(.pi*v)*inner
                    let depth = 0.0054 - 0.0075*v*v + 0.0013*fold - 0.0031*t*t
                    // The nasal corner lies on a steeper part of the
                    // globe. Keep it forward across the whole closed hold.
                    let corner = (0.007 + 0.004*side*t)*pow(abs(t), 6)
                    let rise = 0.010*v - 0.0011 - 0.0007*t*t + 0.0012*fold
                    return eye(u,1) + V(0.0045*t, rise, depth - corner - 0.0019*t*side)
                }
                let end = max(0, 3*abs(t)-2)
                let depth = 0.0053 - 0.0075*v*v + 0.00085*sin(.pi*v) - 0.012*end - 0.003*t*t
                let rise = 0.010*v - 0.0011 - 0.001*t*t
                return eye(u,1) + V(0.004*t,rise,depth-0.0015*t*side)
            }
            // The corners travel less than the middle of a blink. Lash
            // vertices share both the position and weight of their lid anchors.
            func blink(_ u: Float) -> Float {
                let t = 2*u - 1
                return 1 - (tailored ? 0.68 : 0.54)*t*t
            }
            try patch(.face, .head, 6, 2, control: .lid, weight: { u,v in (1-v)*blink(u) }) { u,v in
                // Clear the highest iris point throughout the closed lid,
                // including the off-centre gaze at the second blink.
                lid(u,v)
            }
            func lashAnchor(_ u: Float) -> Float {
                if tailored { return u }
                if u < 0.25 { return u*2/3 }
                if u > 0.75 { return 1-(1-u)*2/3 }
                return 0.5+(u-0.5)*4/3
            }
            // Match all six lid spans on the tailored head. A chord across
            // two spans can leave a gap at partial closure.
            try patch(.hair, .head, tailored ? 6 : 4, 1, control: .lid, weight: { u,_ in blink(lashAnchor(u)) }) { u,v in
                let rim = lid(lashAnchor(u),0)
                if !tailored { return rim + V(0,0.00165*(v-0.55),0.0014) }
                let t = 2*u-1
                let length = 0.00159*(1-0.06*t*t + 0.02*side*t)
                if fit != nil {
                    // Sweep towards the temple and curl out from the
                    // lid, keeping the same six anchors through the blink.
                    let curl = 0.74 + 0.13*t*side + 0.09*sin(15*u)
                    return rim + V(0.00025*side*v, length*(v-0.5), 0.00042 + curl*length*v)
                }
                return rim + V(0.00025*side*v, length*(v-0.47), 0.00048 + 0.42*length*v)
            }
            if fit != nil {
                // Independent UV islands give each of the six spans a
                // triplet of filtered tips without flipping tangent space.
                // Lashes share the lid weights at both ends of every span.
                for span in 0..<6 {
                    func along(_ u: Float) -> Float { (Float(span)+u)/6 }
                    try patch(.wisps, .head, 1, 1, control: .lid, join: span > 0,
                              weight: { u,_ in blink(along(u)) }) { u,v in
                        let at = along(u)
                        let t = 2*at-1
                        let reach = 0.00185 + 0.00025*side*t
                        return lid(at,0) + V(side*(0.00015+0.00036*v),
                                             0.00016+reach*v,0.00120+0.00136*v)
                    }
                }
            }
            // Follow the spacing of the forehead columns from nose to temple.
            let anchors: [Float] = [0.009,0.0145,0.022,0.0305,0.039,0.048,0.056]
            let start = indices.count
            try patch(tailored && layered ? .wisps : .hair, .head, anchors.count-1, 1, control: .brow) { u,v in
                let f = (side > 0 ? u : 1-u) * Float(anchors.count-1)
                let i = min(Int(f),anchors.count-2)
                let x = side * (anchors[i] + (anchors[i+1]-anchors[i])*(f-Float(i)))
                let t = (x-cx)/0.025
                let width: Float = tailored ? 0.0040 : 0.0046
                let thickness = fit == nil ? width*(1-0.52*t*t-0.21*side*t)
                    : width*(1.26-0.77*t*t-0.26*side*t)
                let curve = 1.6305 + 0.0004*side + 0.0019*side*t - 0.0036*t*t
                let arch: Float = fit == nil ? 0 : 0.0019*exp(-pow((side*t-0.38)/0.45,2))
                let y = curve + thickness*v + arch
                let support = try Self.browSupport(forehead, ridge: ridge, x: x, y: y)
                // Seat the lower edge and tilt the upper edge away from
                // the ridge so the lifted arch clears the face.
                let gap: Float = fit == nil ? 0.0008 : 0.00074 + 0.00027*v
                return [x,y,support.upperBound + gap]
            }
            try checkFaceStrip(from: start, clearance: 0.0025, steps: fit == nil ? 4 : 12) { x,y in
                try Self.browSupport(forehead, ridge: ridge, x: x, y: y)
            }
        }
        try patch(.mouth, .head, 6, 1, control: .lower, weight: { u,v in
            (fit == nil ? 1-v : 1)*(1-pow(2*u-1,2))
        }) { u,v in
            let t = 2*u-1
            if fit != nil {
                // Keep the cavity inside the lips when both corners
                // lift in a smile. It shares a material with the nostrils.
                // Bring the lower lining up behind the rounded lip in
                // profile. Keep the corners and the upper edge in place.
                let lining = 0.0019*(1-v)*(1-t*t)
                return [0.042*(u-0.5),1.546+0.004*(v-0.5)*(1-0.58*t*t),0.108-0.005*t*t+lining]
            }
            return [0.048*(u-0.5),1.547+0.004*(v-0.5)*(1-0.58*t*t),0.108-0.006*t*t]
        }
        try patch(.enamel, .head, 4, 1) { u,v in
            [0.034*(u-0.5),1.547+0.003*v,0.1085-0.004*pow(2*u-1,2)]
        }
        for sign: Float in [-1,1] {
            try patch(.lip, .head, 8, 2, control: sign < 0 ? .lower : .upper,
                      weight: { u,_ in 1-pow(2*u-1,2) }) { u,v in
                let t = 2*u-1
                let taper = 1 - 0.78*t*t
                let bow: Float = sign > 0 ? 0.0018*exp(-pow((abs(t)-0.26)/0.19,2)) : 0
                let height = sign > 0 ? 0.004+bow : 0.0065
                let edge = sign > 0 ? v : 1-v
                // The centre seam must follow the actual lip weights so
                // opposing edges coincide at full press, even in a smile.
                let seam = fit == nil ? (0.0001+edge*height)*taper
                    : 0.0001*(1-t*t) + edge*height*taper
                let y = 1.548 + sign*seam - 0.0006*t*t + 0.00055*t
                // Seat both outer rims in the face without moving the
                // inner seam. The upper lip also masks the teeth from above.
                let roll: Float = sign > 0 ? 0.005 : 0.0025
                let inset: Float = fit == nil ? 0 : roll*edge*edge*edge
                let z = 0.1135-0.010*t*t-0.003*pow(2*v-1,2)-inset
                return [0.025*t,y,z]
            }
        }
    }
}
