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
    private let featuresEdited: Bool
    private let figureEdited: Bool
    private let hairstyle: CharacterHaircut.Style
    private let hairEdited: Bool
    private let styleStrength: Float
    private let browEdited: Bool
    private let complexionEdited: Bool
    private let irisEdited: Bool
    private let longHair: Bool
    private let ageing: Float
    private let shoulderX: Float
    private let elbow: V
    private let values: [Float]
    private var offsets = [(center: V, scale: V, delta: V)]()
    private var orbitalFit: Float = 0
    private var seat = SIMD2<Float>.zero
    private var globeScale: Float { 1 + 0.078 * self[.eyeSize] }
    // The lower lid slides forward over the curved globe as it rises.
    // Preserve the original endpoints for actors without an orbital fit.
    var lowerLidArc: Float { 0.27 * depth * orbitalFit }
    private(set) var lidTravel = SIMD2<Float>(repeating: 1)
    private(set) var swingAllowance: Float = 0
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
        shoulderX = abs(j[8].x)
        elbow = j[9]
        torso = max(24, shoulder - root)
        knee = j[6].y
        ankle = j[7].y
        values = Trait.allCases.map { Float(design[$0.key]) / 100 }
        // Opt in per surface. A chest edit must leave a saved actor's
        // hair, eyes and skin byte-identical, even across the V1 boundary.
        func edited(_ first: Trait, _ last: Trait) -> Bool {
            Trait.allCases[first.rawValue...last.rawValue].contains { design[$0.key] != 0 }
        }
        featuresEdited = edited(.cheekWidth, .asymmetry) || design[Trait.lipPress.key] != 0 || design.age != Trait.ageOrigin
        figureEdited = edited(.bust, .shoulderDrop)
        hairstyle = CharacterHaircut.Style(rawValue: design[Trait.hairstyle.key]) ?? .fitted
        hairEdited = edited(.cut, .sweep) || hairstyle != .fitted
        styleStrength = Float([Trait.cut, .fringe, .sweep, .wave].map { abs(design[$0.key]) }.max() ?? 0) / 100
        browEdited = edited(.browMass, .browSlant)
        complexionEdited = edited(.age, .fineLines)
        irisEdited = edited(.eyeFinish, .limbus)
        longHair = model.name == "F00" && model.detailed
        ageing = Float(design.age - Trait.ageOrigin) / 55
        activeFace = featuresEdited || hairEdited || browEdited || edited(.width, .cheekHeight) ||
            design[Trait.volume.key] != 0
        activeBody = figureEdited || edited(.shoulders, .neck)
        for point in Point.allCases {
            let delta = V((0..<3).map { Float(design[point.key($0)]) * Self.travel(point) / 100 })
            guard delta != .zero else { continue }
            let (center, radius) = anchor(point)
            offsets.append((center, 1 / radius, delta))
        }
        if model.detailed && (featuresEdited || browEdited) {
            let influences: [Trait] = [.opening, .socketFold, .asymmetry, .browMass, .browLength, .browSlant, .age]
            let strength = influences.map { abs(self[$0]) }.max() ?? 0
            let travel = SIMD2(closureScale(j[12]), closureScale(j[22]))
            orbitalFit = ramp(strength/0.12)
            lidTravel = .one + orbitalFit * (travel - .one)
            seat = SIMD2(clearance(j[11]), clearance(j[21]))
        }
        if figureEdited {
            // Estimate positive changes of the dressed hip at the palm's
            // swing height. Give the wrist target room before the IK solve.
            let hip = V(18 * body, root - 4 * body, 8 * body)
            let delta = build(hip)
            let amount = Trait.allCases[Trait.bust.rawValue...Trait.shoulderDrop.rawValue]
                .map { abs(self[$0]) }.max() ?? 0
            // A saved V1 actor may already have broad hips. Ease new fit
            // corrections in without a jump on the first single-step edit.
            swingAllowance = ramp(amount/0.25) * min(5, 1.2 * max(0, delta.x) + 0.4 * max(0, delta.z))
        }
    }

    // The cook weights a lid vertex by its distance from the closure
    // line. Measure the change in that distance after sculpting, including
    // nearby brow and landmark edits. Fit once, before the first blink.
    private func closureScale(_ seam: V) -> Float {
        var stretch: Float = 0
        for column in -6...6 {
            let u = Float(column) / 6
            let centre = seam + V(1.22 * span * u, 0, 0.19 - 0.38 * u * u)
            let height = (0.87 - 0.41 * u * u) * length
            let top = move(centre + V(0, 0.61 * height, 0), hair: false)
            let bottom = move(centre - V(0, 0.39 * height, 0), hair: false)
            stretch = max(stretch, (top.y - bottom.y) / height)
        }
        // Preserve a small overlap when viewed obliquely, keeping the
        // fitted endpoint within the support of the upper lid weights.
        return min(1.56, max(0.70, stretch + 0.025))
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

    var units: V { [span, length, depth] }
    func landmark(_ point: Point) -> V { move(eye + anchor(point).0 * units, hair: false) }

    private func ramp(_ v: Float) -> Float {
        let x = min(1, max(0, v))
        return x * x * (3 - 2 * x)
    }

    private func band(_ x: Float, _ width: Float) -> Float {
        let k = max(0, 1 - (x / width) * (x / width))
        return k * k
    }

    // Coordinates are normalised centimetres in the same orbital frame as
    // the original sculpt. Whole regions travel together, including the lip
    // seam and eyelid attachments. Never move one isolated vertex to fit.
    private func features(_ p: V, _ side: Float, _ front: Float) -> V {
        let x = p.x, a = abs(x), y = p.y, z = p.z
        var d = V.zero
        let cheek = band(a - 5.2, 4.3) * band(y + 2.9, 4)
        let jaw = band(y + 7, 3.9) * band(a - 5.3, 3.5) * band(z + 2, 8)
        d.x += side * 0.78 * cheek * self[.cheekWidth] * ramp((z + 8) / 5)
        d.y += jaw * 1.13 * self[.jawAngle]
        d.z -= jaw * 0.37 * self[.jawAngle]
        guard front > 0, a < 10 else { return d }
        let socket = band(a - 3.05, 2.4) * front
        let margin = socket * band(y + 0.3, 1.25)
        d.y += (y + 0.3) * 0.38 * self[.opening] * margin
        let lid = socket * band(y - 0.42, 0.89) * ramp((z - 0.2) / 1.5)
        d.y -= 0.13 * self[.socketFold] * lid
        d.z += 0.16 * self[.socketFold] * lid
        let nose = band(x, 2.2) * ramp((z - 1) / 2)
        d.x += x * nose * (0.34 * self[.noseRoot] * band(y + 1.4, 2.9)
                          + 0.36 * self[.tipWidth] * band(y + 3.7, 1.35) * ramp((z - 2) / 1.3))
        let bow = band(x, 1.45) * band(y + 6.22, 0.70) * ramp((z - 0.6) / 1.55)
        d.y += 0.14 * (band(a - 0.55, 0.55) - band(x, 0.50)) * bow * self[.cupid]
        // Vary resting contact while keeping both sides of the UV seam
        // in one smooth field. Let the corners follow the smile control.
        let press = self[.lipPress] * band(x, 2.82) * band(y + 6.74, 1.27) * front
        if press != 0 {
            let sideOfSeam = tanh((y + 6.74 + 0.029*x*x) * 2.9)
            d.y -= 0.159 * press * sideOfSeam
            d.z += (0.107 - 0.041 * sideOfSeam) * press
        }
        // A gentle counter-tilt, not a mirrored half-face copy. Keep the
        // globes and eyebrows on the same side of that field as their lids.
        let asymmetry = self[.asymmetry] * front
        d.y += side * asymmetry * (0.17 * band(y - 0.32, 3.2) - 0.15 * band(y + 6.6, 3.4))
        d.x += asymmetry * (0.17 * band(y + 3.4, 2) * nose - 0.24 * band(y + 8.8, 3))
        d.z += side * asymmetry * 0.23 * cheek

        // Adult soft tissue. Keep eye separation and the nose root stable
        // while distributing fullness from the upper cheek to the jaw.
        let years = ageing * front
        let lower = band(a - 3.95, 3.4) * band(y + 7.28, 3.3)
        let hollow = band(a - 3.7, 2.85) * band(y + 3.84, 2.4)
        let mouth = band(x, 3.35) * band(y + 6.8, 2.15)
        let trough = socket * band(y + 1.54, 0.89)
        let pouch = socket * band(y + 1.27, 0.71)
        let fold = band(a - (1.90 - 0.35*(y + 4.4)), 0.80) * band(y + 6.07, 2.28)
        let jowl = band(a - 3.42, 3.1) * band(y + 8.75, 2.74)
        d.x += years * side * (0.42 * lower - 0.39 * hollow - 0.32 * band(y - 2.4, 3) * band(a - 6, 3))
        d.y -= years * (0.41 * lower + 0.42 * cheek + 0.21 * lid + 0.30 * nose * band(y + 3.9, 2))
        d.y -= years * 0.41 * jowl
        d.y -= years * mouth * (0.25 + 0.17 * (y + 6.74))
        d.z += years * (0.27 * pouch - 0.15 * trough - 0.44 * hollow - 0.29 * mouth + 0.27 * lower)
        d.z -= years * (0.23 * fold + 0.18 * lid)
        d.y -= years * 0.19 * band(y - 1.73,1.43) * band(a - 4.32,2.6)
        return d
    }

    // Keep the fringe and the matching fine ribbons in the same field.
    // The longer cut hangs beside the jaw. Short, swept cuts build
    // most of their volume above the temples.
    private func haircut(_ p: V) -> V {
        let length = self[.cut], fringe = self[.fringe], wave = self[.wave], across = self[.sweep]
        let front = ramp((p.z + 2.8) / 4.5)
        let side = ramp((abs(p.x) - 3.8) / 4.2)
        let crown = ramp((p.y - 3.9) / 7)
        let fall = ramp((4.0 - p.y) / 12)
        let lock = band(p.y - 2.7, 5.8) * front
        let sideSign = ramp((p.x + 2) / 4) * 2 - 1
        let curve = sin(0.84 * p.y - 0.34 * p.z + sideSign)
        var d = V.zero
        if longHair {
            d.y += 0.33 * length * min(0, p.y - 1.5) * ramp((2.0 - p.y) / 6)
            d.x += sideSign * side * fall * (0.78 * length + 0.74 * curve * wave)
            d.z += 0.53 * wave * fall * cos(p.y * 0.8 + 0.21 * p.x)
            d.y -= lock * (min(0, fringe) * 2.45 + max(0, fringe) * ramp((p.y - 1.3) / 3))
            d.z += lock * (0.42 * fringe + 0.45 * abs(across))
        } else {
            d.y += crown * (1.4 + front) * max(0, length) - fall * 1.4 * length
            d.y -= lock * (0.9 * fringe + 0.45 * length)
            d.z += (length * 1.1 + fringe * 0.23) * front * band(p.y - 5, 6)
            d.x += sideSign * side * max(0, length) * 0.65
            d.y += wave * crown * 0.55 * sin(p.x * 1.15 + 0.37 * p.z)
        }
        d.x += across * (0.78 * crown + 1.2 * lock)
        d.y += across * p.x * 0.13 * (crown + lock)
        d.z += 0.33 * wave * curve * (crown + lock)
        // Slide the crown around the skull. Short styles can remove
        // lift, but never push the fitted cap into the underlying scalp.
        let radial = V(p.x, p.y, p.z + 7.3)
        let normal = radial / max(0.01, simd_length(radial))
        let inward = min(0, simd_dot(d, normal))
        d -= inward * normal * ramp((p.y + 0.4) / 4.0)
        return d
    }

    private func brow(_ p: V) -> V {
        let x = abs(p.x), side: Float = p.x < 0 ? -1 : 1
        let u = min(1, max(-1, (x - 3.25) / 2.25))
        let y = 1.01 + 0.39 * band(x - 3.82, 2.79)
        // Move the local skin and brow layers together. A free offset of
        // the strands alone can bury them in the curved orbital surface.
        let row = p.y-y
        let region = ramp((p.z+2.6)/2.4) * ramp((7.8-x)/2.3) * ramp(x/1.4)
        let dx = (x - 3.25) * 0.19 * self[.browLength]
        let dy = row * 0.64 * self[.browMass] * band(row, 1.03)
        let tilt = 0.33 * u * self[.browSlant]
        let lift = band(row, 1.61)
        return V(side * dx * lift, dy + tilt * lift, -dx * lift * (0.23 + 0.29 * u)) * region
    }

    private func face(_ p: V, hair: Bool) -> V {
        let x = p.x, y = p.y, z = p.z
        let a = abs(x)
        let side = min(1, max(-1, x * 0.9))
        let front = ramp((z + 4.7) / 5)
        let head = ramp((y + 15.0) / 6) * ramp((15 - a) / 5)
        var d = V.zero
        if activeFace {
            if featuresEdited { d = features(p, side, front) }
            if browEdited && y > -0.65 && y < 3.1 { d += brow(p) }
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
                var volume = self[.volume]
                if hairEdited && volume < 0 { volume *= 1 - ramp(y / 4)*ramp(styleStrength/0.34) }
                d += V(x, max(0, y), z + 6) * volume * 0.12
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
        let depthChange = 0.19 * girth + 0.24 * self[.depth] * band(t - 0.5, 0.84)
        var d = V(p.x * 0.17 * (girth * center + self[.shoulders] * top), 0,
                  (p.z - 1) * center * depthChange)
        let neck = band((p.y - shoulder) / body - 8.6, 8.0) * ramp((10 - x) / 4)
        d += V(p.x, 0, p.z) * 0.18 * neck * self[.neck]
        if figureEdited {
            // A single smooth field deforms the dressed body and both
            // garments together. Chest projection is independent of rib
            // width. The field falls to zero at the spine, arms and throat.
            let lateral = max(1, shoulderX)
            let sx = x / lateral
            let side = p.x < 0 ? Float(-1) : 1
            // Inward displacements consume part of the remaining depth.
            // At most 1.5 * 4.1 / 9.5 of a local unit can be compressed
            // by the front ramp, even at minimum waist and torso depth.
            let front = ramp((p.z / body - 1.5) / 9.5)
            let inward = min(1, 1 + depthChange * center)
            func projection(_ amount: Float) -> Float { amount < 0 ? amount * inward : amount }
            // Round the profile across the front panel. Let it bridge the
            // sternum and fall gradually below the fullest part. Moving
            // only the centre row produces a sharp fold at small sizes.
            let sternum = sqrt(sx*sx + 0.013)
            let across = 0.78*band(sternum-0.49,0.73) + 0.22*band(sx,1.08)
            let radius: Float = t < 0.755 ? 0.295 : 0.266
            let chest = band(t - 0.755, radius) * across * front
            let thorax = band(t - 0.72, 0.40) * center
            d.x += p.x * self[.ribs] * thorax * 0.11
            d.x += body * side * 1.48 * self[.bustSpacing] * chest * ramp(x / 4)
            d.y += (2.05 * self[.bustHeight] - 0.70 * self[.bust]) * body * chest
            d.z += 4.0 * projection(self[.bust]) * body * chest
            d.z += 4.1 * projection(self[.abdomen]) * body * band(t - 0.34, 0.37) * band(sx, 1.02) * front
            d.z -= 3.7 * projection(self[.seat]) * body * band(t + 0.075, 0.32) * band(sx - 0.43, 0.80)
                * ramp((1.5 - p.z / body) / 9)
            d.y -= self[.shoulderDrop] * body * 1.85 * band(t - 0.98, 0.37) * band(sx - 1, 0.64)
            let axis = V(abs(elbow.x) - lateral, elbow.y - shoulder, elbow.z - 1)
            let local = V(x - lateral, p.y - shoulder, p.z - 1)
            let u = simd_dot(local, axis) / max(1, simd_length_squared(axis))
            var radial = local - u * axis
            radial.x *= side * ramp((sx - 0.65) / 0.45)
            d += radial * (0.24 * self[.upperArm] * band(u - 0.45, 0.59) * band(simd_length(radial), 12))
        }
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
            let relative = (p - eye) / units
            q += face(relative, hair: hair)
        }
        // Preserve the collar while ageing the underside of the jaw
        // into the exposed throat. Use the same frame across neck seams.
        if ageing != 0 {
            let a = (p-eye)/units
            let throat = band(a.x, 5.3) * band(a.y+12.4, 4.9) * band(a.z+3.4, 4.9)
            q += V(0, -0.68, 0.64) * throat * max(0,ageing) * units
        }
        // The fitted cut can fall below the chin or outside the temples.
        // Apply it to the entire scalp partition, including normal taps.
        if hairEdited && hair { q += haircut((p - eye) / units) * units }
        if activeBody { q += build(p) }
        return q
    }

    // A narrowing rim can intersect the round globe beside the iris.
    // Measure the socket's inward motion along five lower-rim normals
    // in the original eye frame. Recess each globe by at most 2.2 mm
    // and move the rotation pivot with it.
    private func clearance(_ pivot: V) -> Float {
        let moved = move(pivot, hair: false)
        var required: Float = 0
        for i in -2...2 {
            let x = Float(i)*0.46
            let sample = V(x, -0.68+0.21*x*x, 1.14-0.42*x*x) * units
            let rim = move(pivot+sample, hair: false)
            let delta = moved + sample*globeScale - rim
            required = max(required, delta.z + 0.84*x*delta.x)
        }
        return min(0.22, 0.072 * depth + required)
    }

    private func inset(_ pivot: V) -> V {
        V(0,0,pivot.x > eye.x ? seat.x : seat.y)
    }

    func eyeCenter(_ pivot: V) -> V {
        move(pivot, hair: false) - orbitalFit*inset(pivot)
    }

    // The eyelid and orbital rim follow the skin field. Applying that
    // field per vertex on the globe would stretch its iris into an oval
    // and bend its optical axis. Fit the globe about the same moved
    // pivot as the eye rotation in CharacterLab.fittedPose. Ease in the
    // correction at the V1 boundary with the lid fit, never with pigment.
    private func globes(_ mesh: SceneMesh, _ joints: [V]) -> [SceneMesh.Vertex] {
        let left = joints[11], right = joints[21]
        let newLeft = move(left, hair: false) - inset(left)
        let newRight = move(right, hair: false) - inset(right)
        let scale = globeScale
        return mesh.vertices.map { v in
            let positive = v.position.x > eye.x
            let origin = positive ? left : right
            let target = positive ? newLeft : newRight
            let point = target + (v.position-origin)*scale
            if orbitalFit == 1 {
                return SceneMesh.Vertex(position: point, normal: v.normal, uv: v.uv)
            }
            let old = vertex(v, hair: false)
            let p = old.position + (point-old.position)*orbitalFit
            let n = old.normal + (v.normal-old.normal)*orbitalFit
            return SceneMesh.Vertex(position: p, normal: simd_normalize(n), uv: v.uv)
        }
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

    // Use the same transition as the orbital sculpt. A mouth-only change
    // to an older actor must leave the original brow vertices untouched.
    func brows(_ mesh: SceneMesh, fit: CharacterBrowFit?) throws -> [SceneMesh.Vertex] {
        guard orbitalFit > 0, let fit else { return mesh.vertices.map { vertex($0, hair: false) } }
        let fitted = try fit.fitted(mesh) { move($0, hair: false) }
        guard orbitalFit < 1 else { return fitted }
        return zip(mesh.vertices, fitted).map { base, target in
            let old = vertex(base, hair: false)
            let p = old.position + orbitalFit * (target.position - old.position)
            let n = old.normal + orbitalFit * (target.normal - old.normal)
            return .init(position: p, normal: simd_normalize(n), uv: old.uv)
        }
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
            let tone = slot == 5 ? 2.7 * self[.hair] : 1.7 * self[.hair] - 1.15 * self[.browTone]
            power = V(repeating: tone)
                    + V(1.1,0.1,-0.96) * self[.hairWarmth]
        case 2:
            power = V(repeating: 1.9 * self[.outfit]) + V(1.7,-0.33,-1.94) * self[.dye]
        default: return .one
        }
        return V(exp2(power.x), exp2(power.y), exp2(power.z))
    }

    private func appearance(_ slot: UInt16, _ scalp: Bool) throws -> SceneSnapshotRenderer.PortraitAppearance? {
        let greying = self[.silver]*0.80 + ramp((ageing-0.24)/0.81)*0.85 > 0
        let changes: [Trait] = [.wear, .freckles, .marks, .fineLines]
        let strongest = changes.map { abs(self[$0]) }.max() ?? 0
        let response = ramp(max(abs(ageing)*4, strongest*7))
        let brow = max(abs(self[.browMass]), abs(self[.browTone]), abs(self[.browSlant]), abs(self[.browLength]))
        let opacity = 0.53 + 0.27*self[.browMass] + 0.26*self[.browTone] - 0.16*self[.hair]
        let bed = min(1, max(0.12, opacity)) * (hairstyle == .fitted ? ramp(brow*5) : 1)
        typealias Adjustment = SceneSnapshotRenderer.PortraitAppearance
        let region: Adjustment.Surface
        switch slot {
        case 0 where complexionEdited || hairstyle != .fitted || bed > 0: region = .face
        case 1 where complexionEdited: region = .neck
        case 4 where irisEdited: region = .eye
        case 5 where greying || hairstyle != .fitted: region = .locks
        case 6 where greying || (scalp && hairstyle != .fitted): region = scalp ? .ribbons : .brows
        default: return nil
        }
        guard let result = Adjustment(surface: region, eyeMidpointCM: eye, scale: units,
            maturity: max(0, ageing), weathering: self[.wear], freckles: self[.freckles],
            pattern: self[.marks], creases: self[.fineLines], silver: self[.silver],
            iris: self[.iris], lightness: self[.irisLight], irisPattern: self[.irides], rim: self[.limbus],
            hairline: hairstyle == .fitted ? nil : (hairstyle.latitude, self[.fringe], self[.sweep]),
            complexion: response, browDensity: bed, eyeFinish: self[.eyeFinish])
        else { throw CharacterLabAsset.Failure.invalidPack }
        return result
    }

    @MainActor func fittedHair(in lab: CharacterLab) throws -> CharacterHaircut? {
        guard hairstyle != .fitted else { return nil }
        guard let map = lab.scalp else { throw CharacterLabAsset.Failure.invalidPack }
        return CharacterHaircut(style: hairstyle, map: map, sculpt: self, units: units,
                                length: self[.cut], wave: self[.wave], across: self[.sweep],
                                fringe: self[.fringe], volume: self[.volume])
    }

    @MainActor func apply(to lab: CharacterLab) throws {
        let restyle = try fittedHair(in: lab)
        var updates = [SceneRenderIdentifier: Edit]()
        var first = 0
        for (id, binding) in lab.model.bindings {
            let surface = binding.mesh
            let slot = surface.materials[0].handle.rawValue
            let scalp = CharacterLabAsset.isScalp(surface)
            let vertices: [SceneMesh.Vertex]
            var motion: [SkinBinding.Influences]?
            if let restyle, scalp {
                motion = try restyle.motion(binding, first: first)
                if slot == 5 { vertices = restyle.lining(surface) }
                else {
                    vertices = try restyle.ribbons(surface, first: first)
                    first += vertices.count / 34
                }
            } else if !activeFace && !activeBody && offsets.isEmpty { vertices = surface.vertices }
            else if slot == 4 && orbitalFit > 0 { vertices = globes(surface, lab.model.joints) }
            else if slot == 6 && !scalp { vertices = try brows(surface, fit: orbitalFit > 0 ? lab.browFit : nil) }
            else if slot == 8 { vertices = try lashes(surface) }
            else { vertices = surface.vertices.map { vertex($0, hair: scalp) } }
            let iris = slot == 4 && lab.model.detailed && (irisEdited || gain(slot: slot) != .one)
            updates[id] = Edit(vertices: vertices, gain: slot == 4 && !iris ? .one : gain(slot: scalp ? 5 : slot),
                               centers: iris ? V4(362,156,149,362) / 512 : .zero,
                               radii: iris ? SIMD2<Float>(18,59) / 512 : .zero,
                               appearance: try appearance(slot, scalp), groomInfluences: motion)
        }
        guard restyle == nil || first == 1_060 else { throw CharacterLabAsset.Failure.invalidPack }
        try lab.renderer.editParts(updates)
    }
    private typealias V4 = SIMD4<Float>
}
