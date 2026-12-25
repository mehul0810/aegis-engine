import AegisCore
import AegisMetal
import Foundation
import simd

/// One continuous field in the cook's centimetre coordinates, shared across
/// material seams, garment partitions, orbital layers and hair cards.
struct CharacterSculpt {
    typealias V = SIMD3<Float>
    typealias Point = CharacterDesign.Point
    typealias Trait = CharacterDesign.Trait
    typealias Edit = SceneSnapshotRenderer.PartEdit

    let eye: V
    private let span: Float
    private let length: Float
    private let depth: Float
    private let body: Float
    private let root: Float
    private let knee: Float
    private let shoulder: Float
    private let torso: Float
    private let ankle: Float
    private let activeFace: Bool
    private let activeBody: Bool
    private let values: [Float]
    private var offsets = [(center: V, scale: V, delta: V)]()
    var heightScale: Float { 1 + 0.095 * self[.stature] }
    private subscript(_ key: Trait) -> Float { values[key.rawValue] }

    init(_ design: CharacterDesign, model: CharacterLabAsset) {
        let j = model.joints
        eye = (j[11] + j[21]) * 0.5
        span = max(0.88, min(1.18, abs(j[11].x - j[21].x) / 6.04))
        length = model.name.hasPrefix("M") ? 7.67 / 6.74 : 1
        depth = model.name == "M01" && model.detailed ? 1.23 : 1
        body = model.height / 166
        root = j[0].y
        shoulder = j[8].y
        torso = max(24, shoulder - root)
        knee = j[6].y
        ankle = j[7].y
        values = Trait.allCases.map { Float(design[$0.key]) / 100 }
        activeFace = values[...Trait.cheekHeight.rawValue].contains { $0 != 0 } || design[Trait.volume.key] != 0
        activeBody = values[Trait.shoulders.rawValue...Trait.neck.rawValue].contains { $0 != 0 }
        for point in Point.allCases {
            let delta = V((0..<3).map { Float(design[point.key($0)]) * Self.travel(point) / 100 })
            guard delta != .zero else { continue }
            let (center, radius) = anchor(point)
            offsets.append((center, 1 / radius, delta))
        }
    }

    static func travel(_ p: Point) -> Float {
        switch p {
        case .leftNostril, .rightNostril, .leftCorner, .rightCorner: 0.43
        case .leftEye, .rightEye, .leftBrow, .rightBrow, .lip: 0.60
        default: 0.94
        }
    }

    // Relative to the midpoint of the two orbital pivots. +X is actor left.
    private func anchor(_ point: Point) -> (V, V) {
        let s = point.side
        switch point {
        case .forehead: return ([0, 4.5, 1.3], [6, 4.8, 5])
        case .bridge: return ([0, 0.1, 2.5], [2, 3, 3])
        case .tip: return ([0, -3.45, 4.0], [2.4, 2.6, 3.2])
        case .lip: return ([0, -6.74, 2.6], [3.6, 2.4, 3.6])
        case .chin: return ([0, -9.7, depth > 1 ? 2.8 : 1.9], [4.5, 3.4, 5])
        case .leftBrow, .rightBrow: return ([s*3.3, 1.55, 2.1], [3.2, 1.9, 3.3])
        case .leftEye, .rightEye: return ([s*3.02, -0.30, 1.28], [2.85, 2.2, 4.7])
        case .leftCheek, .rightCheek: return ([s*4.7, -3.1, 1.25], [4.3, 3.6, 4.9])
        case .leftNostril, .rightNostril: return ([s*1.24, -4.1, 3.0], [1.65, 1.45, 2.3])
        case .leftCorner, .rightCorner: return ([s*2.2, -6.74, 1.85], [2.2, 1.82, 3.1])
        case .leftJaw, .rightJaw: return ([s*5.1, -7.6, -1.1], [4.5, 4.5, 7.0])
        case .leftEar, .rightEar: return ([s*8.15, -2, -7.55], [3.6, 5.2, 4.5])
        }
    }

    private var units: V { [span, length, depth] }
    func landmark(_ point: Point) -> V { move(eye + anchor(point).0 * units, hair: false) }

    private func ramp(_ v: Float) -> Float {
        let x = min(1, max(0, v))
        return x * x * (3 - 2 * x)
    }

    private func band(_ x: Float, _ width: Float) -> Float {
        let k = max(0, 1 - (x / width) * (x / width))
        return k * k
    }

    private func face(_ p: V, hair: Bool) -> V {
        let x = p.x, y = p.y, z = p.z
        let a = abs(x)
        let side = min(1, max(-1, x * 0.9))
        let front = ramp((z + 4.7) / 5)
        let head = ramp((y + 15.0) / 6) * ramp((15 - a) / 5)
        var d = V.zero
        if activeFace {
            d.x += x * (0.116 * self[.width] + 0.1 * self[.temples] * band(y - 2.1, 5))
            d.y += y * 0.092 * self[.length]
            d.z += front * 1.12 * self[.forehead] * band(y - 4.5, 5)
            let jaw = band(y + 7.65, 5.1) * ramp((z + 10) / 5)
            d.x += 0.20 * x * jaw * self[.jaw]
            let chin = ramp((-y - 6.8) / 3.7) * ramp((z + 5) / 5)
            d += V(x * 0.25 * self[.chinWidth], -1.08 * self[.chinLength], 1.35 * self[.chinDepth]) * chin
            let ears = band(y + 2.0, 5.2) * band(z + 7.55, 5.5) * ramp((a - 4.7) / 3.1)
            d += (V(0.97 * side * self[.earSpread], self[.earHeight], 0)
                  + V(x - side * 6.5, y + 2, z + 7.55) * self[.earSize] * 0.23) * ears
            if hair {
                d += V(x, max(0, y), z + 6) * self[.volume] * 0.12
            }
            if z > -4.7 && a < 10 {
                let u = a - 3.02
                let orbit = ramp((3.1 - abs(u)) / 1.8) * ramp((2.45 - abs(y + 0.3)) / 1.66)
                let orbitalMove = V(side * self[.eyeGap] * 0.68, self[.eyeHeight] * 0.62, self[.eyeDepth] * 0.64)
                let local = V(side * u, y + 0.3, z - 0.7)
                d += (orbitalMove + local * V(0.20,0.14,0.1) * self[.eyeSize]
                      + V(0, u * self[.eyeTilt] * 0.26, 0)) * orbit * ramp((z + 3.8) / 3.2)
                let brow = band(y - 1.75, 1.96) * band(a - 3.25, 3.6) * front
                d.y += brow * (0.74 * self[.browHeight] + 0.48 * self[.browArch] * band(a - 4, 1.78))
                d.z += brow * 0.66 * self[.browRidge]
                let nose = band(x, 3.15) * band(y + 3.6, 3.3) * ramp((z - 0.4) / 2.35)
                d += V(x * 0.39 * self[.noseWidth], -0.81 * self[.noseLength], 1.14 * self[.tipDepth]) * nose
                d.y += 0.63 * self[.tipLift] * band(x, 1.85) * band(y + 3.42, 2.3) * ramp((z - 2.1) / 1.8)
                d.z += 0.8 * self[.bridge] * band(x, 1.95) * band(y + 0.8, 3.65) * front
                let lipY = y + 6.74
                let lips = band(x, 4.6) * band(lipY, 2.35) * ramp((z + 1.3) / 2.7)
                d += V(x * self[.lipWidth] * 0.44, self[.lipHeight] * 0.58, self[.lipDepth] * 0.76) * lips
                d.y += 0.59 * self[.corners] * band(a - 2.27, 2.0) * band(lipY, 1.8) * front
                let upper = self[.upperLip] * band(lipY - 0.46, 0.92)
                let lower = self[.lowerLip] * band(lipY + 0.52, 1.08)
                d += V(0, 0.18 * (upper - lower), 0.38 * (upper + lower)) * lips
                let cheek = band(a - 4.6, 4.5) * band(y + 3.35, 3.8) * front
                d += V(side * 0.63 * self[.cheeks], self[.cheekHeight], 1.05 * self[.cheeks]) * cheek
            }
        }
        for edit in offsets {
            let v = (p - edit.center) * edit.scale
            let k = max(0, 1 - simd_length_squared(v))
            d += edit.delta * k * k
        }
        return d * head * units
    }

    private func build(_ p: V) -> V {
        let x = abs(p.x)
        let t = (p.y - root) / torso
        let center = ramp((29 * body - x) / (10 * body))
        let girth = band(t - 0.76, 0.39) * self[.chest] + band(t - 0.35, 0.35) * self[.waist]
                    + band(t, 0.39) * self[.hips]
        let top = band(t - 0.98, 0.33) * ramp((33 * body - x) / (12 * body))
        var d = V(p.x * 0.17 * (girth * center + self[.shoulders] * top), 0,
                  (p.z - 1) * center * (0.19 * girth + 0.24 * self[.depth] * band(t - 0.5, 0.84)))
        let neck = band((p.y - shoulder) / body - 8.6, 8.0) * ramp((10 - x) / 4)
        d += V(p.x, 0, p.z) * 0.18 * neck * self[.neck]
        if p.y < root && p.y > ankle {
            let above = p.y >= knee
            let h = above ? (p.y - knee) / max(1, root - knee) : (p.y - ankle) / max(1, knee - ankle)
            let width = band(h - 0.5, 0.5) * (above ? self[.thighs] : self[.calves])
            let axis = body * (above ? 14 - 4*h : 17 - 3*h)
            d += V((p.x < 0 ? -1 : 1) * (x - axis) * ramp(x / 4), 0, p.z - 3) * width * 0.24
        }
        return d
    }

    func move(_ p: V, hair: Bool) -> V {
        var q = p
        if (activeFace || !offsets.isEmpty) && p.y > eye.y - 15 * length && abs(p.x - eye.x) < 15 * span {
            q += face((p - eye) / units, hair: hair)
        }
        if activeBody { q += build(p) }
        return q
    }

    private func vertex(_ v: SceneMesh.Vertex, hair: Bool) -> SceneMesh.Vertex {
        let p = v.position
        let q = move(p, hair: hair)
        if q == p { return v }
        // Rotate each authored normal using two deformed tangents. Rebuilding
        // normals from split indices would introduce new seams at UV boundaries.
        let n = v.normal
        let axis: V = abs(n.x) < 0.8 ? [1,0,0] : [0,1,0]
        let u = simd_normalize(simd_cross(n, axis)) * 0.015
        let w = simd_cross(n, u)
        let a = move(p + u, hair: hair) - q
        let b = move(p + w, hair: hair) - q
        let cross = simd_cross(a, b)
        let normal = cross / simd_length(cross)
        return SceneMesh.Vertex(position: q, normal: normal, uv: v.uv)
    }

    // The ACL3 cook emits independent, tapered six-pair ribbons. Move the
    // whole ribbon with its lid root. Warping its near-zero-width tip like
    // skin would collapse triangles when several controls pull inward.
    private func lashes(_ mesh: SceneMesh) throws -> [SceneMesh.Vertex] {
        let input = mesh.vertices
        guard input.count.isMultiple(of: 12), mesh.indices.count == input.count / 12 * 30 else {
            throw CharacterLabAsset.Failure.invalidPack
        }
        var result = input
        for start in stride(from: 0, to: input.count, by: 12) {
            let first = start / 12 * 30
            guard mesh.indices[first..<(first+30)].allSatisfy({ (start..<(start+12)).contains(Int($0)) })
            else { throw CharacterLabAsset.Failure.invalidPack }
            let root = (input[start].position + input[start+1].position) * 0.5
            let delta = move(root, hair: false) - root
            for index in start..<(start+12) {
                let v = input[index]
                result[index] = .init(position: v.position + delta, normal: v.normal, uv: v.uv)
            }
        }
        return result
    }

    private func gain(slot: UInt16) -> V {
        let power: V
        switch slot {
        case 0, 1, 7:
            power = V(repeating: -1.75 * self[.skin]) + V(0.22,0,-0.48) * self[.warmth]
                    + V(0.24,-0.22,-0.13) * self[.flush]
        case 4:
            let hue = self[.iris]
            power = V(repeating: 1.85 * self[.irisLight]) + V(-1.64, 0.72, 2.1) * hue
        case 5, 6:
            power = V(repeating: (slot == 5 ? 2.7 : 1.7) * self[.hair])
                    + V(1.1,0.1,-0.96) * self[.hairWarmth]
        case 2:
            power = V(repeating: 1.9 * self[.outfit]) + V(1.7,-0.33,-1.94) * self[.dye]
        default: return .one
        }
        return V(exp2(power.x), exp2(power.y), exp2(power.z))
    }

    @MainActor func apply(to lab: CharacterLab) throws {
        var updates = [SceneRenderIdentifier: Edit]()
        for (id, binding) in lab.model.bindings {
            let surface = binding.mesh
            let slot = surface.materials[0].handle.rawValue
            let scalp = CharacterLabAsset.isScalp(surface)
            let vertices: [SceneMesh.Vertex]
            if !activeFace && !activeBody && offsets.isEmpty { vertices = surface.vertices }
            else if slot == 8 { vertices = try lashes(surface) }
            else { vertices = surface.vertices.map { vertex($0, hair: scalp) } }
            let iris = slot == 4 && lab.model.detailed && gain(slot: slot) != .one
            updates[id] = Edit(vertices: vertices, gain: slot == 4 && !iris ? .one : gain(slot: scalp ? 5 : slot),
                               centers: iris ? V4(362,156,149,362) / 512 : .zero,
                               radii: iris ? SIMD2<Float>(18,59) / 512 : .zero)
        }
        try lab.renderer.editParts(updates)
    }
    private typealias V4 = SIMD4<Float>
}
