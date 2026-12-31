import AegisCore
import AegisMetal
import AegisPlatform
import CryptoKit
import Foundation
import Metal
import ImageIO
import simd

/// Diagnostics for the original lab figure only. All distances are metres,
/// angles radians, durations milliseconds. No drawable or display is involved.
struct RigMeasurements: Encodable {
    var residentSkinBytes = 0, peakSkinBytes = 0
    typealias V = SIMD3<Float>
    var frames = 0, samples = 0, plants = 0, stances = 0, taggedPoseSteps = 0
    var stanceDrift: Float = 0
    var vertices = 0, indices = 0, joints = 0, keys = 0, logicalSkinBytes = 0, paletteBytes = 0
    var plant: Float = 0, uncontrolled: Float = 0, clearance: Float = 0, penetration: Float = 0
    var jointStep: Float = 0, rotationStep: Float = 0, rootStep: Float = 0
    var prePivotYaw: Float = 0, prePivotStep: Float = 0, settledYawError: Float = 0
    var cameraStep: Float = 0, cameraDelta: Float = 0
    var positionError: Float = 0, basisError: Float = 0
    var cpuP95 = 0.0, cpuP99 = 0.0, gpuP95 = 0.0, gpuP99 = 0.0
    var poseSHA256 = "", rootSHA256 = ""
    var history: RigHistory.Report?
    var neighborPoses = 0, attentionTicks = 0, yieldTicks = 0, tableBytes = 0
    var closest: Float?, unresponsive: Float?
    var neighborStep: Float = 0, glanceStep: Float = 0, peakGlance: Float = 0
    var neighborPixels = 0
    var bodySHA256 = "", expressionSHA256 = ""
    var movingSurfaces: RigMovingSurfaceCheck?
    var secondaryUpdates = 0, reducedTicks = 0, secondaryChanges = 0
    var clothContacts = 0
    var flapRelease: Float = 0, hemFlex: Float = 0
    var hairContacts = 0
    var fringeRelease: Float = 0
    var fringeDrop: Float = 0, flapDrop: Float = 0
    var fringePeak: Float = 0, flapPeak: Float = 0, secondaryStep: Float = 0
    var fringeClearance: Float?, flapClearance: Float?
    var faceKeys = 0, blinks = 0
    var faceStudy: FaceStudy?
    struct FaceStudy: Encodable {
        let shape: String
        let pupilRadius: Float
        var chestPitch = [Float]()
        var sealErrors = [Float]()
        var openings = [Float]()

        var jawSamples = 0
        var minimumJawInset = Float.greatestFiniteMagnitude

        // Both neck rings move rigidly, with the chest and head respectively.
        // Intersect their end planes with the inward half-spaces of the
        // rendered triangles. This conservative test also covers the edges
        // between the jaw vertices, even if the neck twists.
        mutating func checkJaw(_ output: SkinDeformationPass.Output, mesh: SceneMesh) throws {
            let sides = RigStudy.neckSides
            let count = mesh.vertices.count
            guard let neck = mesh.submeshes.first(where: { $0.material.rawValue == RigStudy.Surface.skin.rawValue }),
                  let head = mesh.submeshes.first(where: { $0.material.rawValue == RigStudy.Surface.face.rawValue }),
                  neck.indexRange.count == sides*6,
                  let base = mesh.indices[neck.indexRange].min().map(Int.init),
                  let jaw = mesh.indices[head.indexRange].min().map(Int.init),
                  base + 2*(sides+1) <= count, jaw+RigStudy.headColumns < count,
                  output.vertices.length >= count*MemoryLayout<SkinDeformationPass.Vertex>.stride
            else { throw RenderError.resources }
            let points = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
            func point(_ i: Int) -> SIMD3<Float> {
                let p = points[i].point
                return [p.x,p.y,p.z]
            }
            func plane(_ a: Int, _ b: Int, _ c: Int) throws -> Float {
                let p = point(a)
                let n = simd_normalize(simd_cross(point(b)-p,point(c)-p))
                var inset = Float.greatestFiniteMagnitude
                for i in jaw...(jaw+RigStudy.headColumns) {
                    let distance = simd_dot(n,p-point(i))
                    guard distance.isFinite, distance >= 0.001 else {
                        throw RenderError.badCommand("Exposed moving jaw rim")
                    }
                    inset = min(inset,distance)
                }
                return inset
            }
            let top = base+sides+1
            let bottomInset = try plane(base,base+sides/4,base+sides/2)
            let topInset = try plane(top,top+sides/2,top+sides/4)
            minimumJawInset = min(minimumJawInset,bottomInset,topInset)
            for i in stride(from: neck.indexRange.lowerBound, to: neck.indexRange.upperBound, by: 3) {
                let d = try plane(Int(mesh.indices[i]), Int(mesh.indices[i+1]), Int(mesh.indices[i+2]))
                minimumJawInset = min(minimumJawInset,d)
            }
            jawSamples += 1
        }

        // Two 8x2 grids. Measure all nine opposing edges after skinning,
        // including the less mobile corners. Units are world metres.
        mutating func mouth(_ output: SkinDeformationPass.Output, mesh: SceneMesh, tick: Int) throws {
            let lips = mesh.submeshes.filter { $0.material.rawValue == RigStudy.Surface.lip.rawValue }
            guard lips.count == 2, lips.allSatisfy({ $0.indexRange.count == 96 }),
                  let lower = mesh.indices[lips[0].indexRange].min().map(Int.init),
                  let upper = mesh.indices[lips[1].indexRange].min().map(Int.init),
                  lower+26 < mesh.vertices.count, upper+26 < mesh.vertices.count
            else { throw RenderError.resources }
            let v = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
            let distances = (0..<9).map { simd_distance(v[lower+18+$0].point,v[upper+$0].point) }
            guard distances.allSatisfy({ $0.isFinite }) else { throw RenderError.resources }
            if tick == 334 || tick == 351 {
                openings.append(distances[4])
            } else {
                guard let error = distances.max(), error <= 0.00001 else {
                    throw RenderError.badCommand("Lips failed to meet on a closed consonant")
                }
                sealErrors.append(error)
            }
        }
    }
    var visibleIrisPixels = [Int]()
    struct BlinkSample: Encodable {
        let tick: Int
        let front, left, right: Int
    }
    var blinkSamples: [BlinkSample]?
    struct IrisView: Encodable {
        let yawDegrees: Float
        var pixels = [Int]()
    }
    var turnedIrisPixels = [IrisView]()
    var facialStep: Float = 0, jawDrop: Float = 0, roundPeak: Float = 0
    var gazeMin: Float = 0, gazeMax: Float = 0, smileError: Float = 0
    var jawPeakTick = 0
    var setupMS = 0.0, transferMS = 0.0
    var contactTick: Int?
    var contactSpeed: Float?
    var recoveryTicks = [Int]()
    var eventTicks = [UInt64]()
    var eventIDs = [UInt32]()
    var peakReaction: Float = 0, residualReaction: Float = 0
    var slow = false, curb = false, warm = false, fixed = false
    var course = "legacy"
    var volume = false, study = false, portrait = false
    var lighting: String?, exposureStops: Float?, wetness: Float?
    var humanFinishes: Int?
    var materialCount = 0, submeshCount = 0, diffusionBytes = 0
    var legSegment: Float = 0, boneLengthError: Float = 0
    var massStep = 0.0, massHeight = 0.0, supportOffset = 0.0, bindingP99MS = 0.0
    var minimumSupportMargin = Double.infinity, maximumSupportMargin = -Double.infinity
    var singleSupportFrames = 0, doubleSupportFrames = 0, outsideSupportFrames = 0
    var supportP99MS = 0.0
    var meanSingleSupportExcursion = 0.0
    var minimumSupportTick: Float = 0
    var meanSupportExcursion = 0.0
    struct MovingSupport: Encodable, Equatable {
        var ticks = 0, outsideTicks = 0, projectedInsideOnlyTicks = 0
        var minimumMargin = Double.infinity, meanExcursion = 0.0
        var minimumTick = 0

        mutating func record(_ margins: SkeletalBody.Sample.SupportMargins, tick: Int) throws {
            guard tick == ticks + 1, margins.extrapolated.isFinite else { throw RenderError.resources }
            ticks = tick
            if margins.extrapolated < 0 {
                outsideTicks += 1
                if margins.projected >= 0 { projectedInsideOnlyTicks += 1 }
            }
            meanExcursion += (max(0, -margins.extrapolated) - meanExcursion) / Double(tick)
            if margins.extrapolated < minimumMargin {
                minimumMargin = margins.extrapolated
                minimumTick = tick
            }
        }
    }
    var movingSupport = MovingSupport()
    var maximumPelvisShift: Float = 0
    var rejectedWeightShifts = 0
    var landmarkError: Float = 0
    var footTiltError: Float = 0
    var strideError = 0.0
    private var extended: Bool { course != "legacy" }
    struct Surface: Encodable {
        let tick, pixels: Int
        let meanRGB: [Double]
        let nearBlack, clippedWhite: Int
    }
    var surfaces = [Surface]()

    // Same stage without the actor. Ignore edge noise smaller than 4 codes.
    mutating func surface(tick: Int, drawn: Data, empty: Data) throws {
        var rgb = SIMD3<Double>.zero
        var count = 0, black = 0, white = 0
        for i in stride(from: 0, to: drawn.count, by: 4) {
            let color = SIMD3(Double(drawn[i+2]), Double(drawn[i+1]), Double(drawn[i]))
            let background = SIMD3(Double(empty[i+2]), Double(empty[i+1]), Double(empty[i]))
            if simd_reduce_max(simd_abs(color - background)) > 3 {
                if simd_reduce_max(color) <= 3 { black += 1 }
                if simd_reduce_min(color) >= 252 { white += 1 }
                rgb += color
                count += 1
            }
        }
        guard count >= 1000 else { throw RenderError.badCommand("Actor missing at checkpoint") }
        let mean = rgb / Double(count)
        surfaces.append(Surface(tick: tick, pixels: count, meanRGB: [mean.x, mean.y, mean.z],
                                nearBlack: black, clippedWhite: white))
    }
    var handError: Float = 0, handAngle: Float = 0, releasedDistance: Float = 0
    var heldTicks = 0, highContacts = 0, lowContacts = 0
    var recoveredContacts = 0
    var gripCheck: RigGripCheck?
    var packedBodyKilograms: Double?

    var passed: Bool {
        (!(curb || extended) || (heldTicks >= 30 && handError <= 0.003 && handAngle <= 0.001 &&
                                  releasedDistance > 0.1 && recoveredContacts > 0))
            && (!curb || (highContacts > 0 && lowContacts > 0))
            && (!fixed || cameraStep == 0) && footTiltError <= 0.001 && strideError <= 0.001
            && stances == (extended ? 12 : 10) && stanceDrift <= 0.002
            && plant <= 0.002 && penetration <= 0.002 && clearance >= 0.05 && uncontrolled > 0.02 && plants > 0
            && jointStep <= 0.09 && rotationStep <= 0.3 && rootStep <= 0.025
            && (!extended || ((0.19...0.21).contains(prePivotYaw) && prePivotStep <= 0.020
                              && settledYawError <= 0.005))
            && cameraStep <= 0.025 && cameraDelta <= 0.004
            && boneLengthError <= 0.0001 && positionError <= 0.0001 && basisError <= 0.002 && samples >= 16
            && cpuP95 <= 3 && cpuP99 <= 8 && gpuP95 <= 33.34
            && massStep <= 0.09 && landmarkError <= 0.00001 && bindingP99MS <= 0.25
            && singleSupportFrames > 0 && doubleSupportFrames > 0
            && singleSupportFrames + doubleSupportFrames == frames && supportP99MS <= 0.25
            && movingSupport.ticks == (extended ? 576 : 480)
            && (gripCheck?.passed ?? true)
            && vertices <= 4096 && indices <= 12288 && keys <= (extended ? 2048 : 1024)
            && logicalSkinBytes <= 2 * 1024 * 1024
            && validPalette
    }

    private var validPalette: Bool {
        if movingSurfaces?.tailored != nil { return joints == 207 && paletteBytes == 13248 }
        if movingSurfaces != nil { return joints == 120 && paletteBytes == 7680 }
        if gripCheck?.opposition != nil { return joints == 26 && paletteBytes == 1664 }
        return joints <= 24 && paletteBytes <= 1536
    }

    private static func error(_ ankle: simd_float4x4, sole: V, anchor: SIMD4<Float>) -> Float {
        simd_distance(ankle * SIMD4(sole, 1), anchor)
    }

    mutating func measure(_ motion: RigMotion, body: SkeletalBody.Sample, velocity: SIMD2<Float>?,
                          previous: RigMotion, eyeStep: V, priorStep: V,
                          anchors: inout [Int: simd_float4x4], supportTimes: inout [Double]) throws {
        let current = body.globals
        guard let prior = motion.rig.globalMatrices(for: previous.pose),
              let raw = motion.rig.globalMatrices(for: motion.uncorrected) else { throw RenderError.resources }
        // Check the final skinned pose's facing, independently of clip time
        // and the look controller. The base must stay planted until tick 246.
        if motion.extended && ((230...246).contains(motion.sampleTime) || motion.sampleTime == 310) {
            let head = RigMotion.Bone.head.rawValue
            let forward = current[head].columns.2
            let yaw = atan2(forward.x, forward.z)
            if motion.sampleTime == 310 {
                settledYawError = abs(yaw - .pi / 2)
            } else {
                let last = prior[head].columns.2
                prePivotStep = max(prePivotStep, abs(yaw - atan2(last.x, last.z)))
                guard abs(current[0].columns.2.x) <= 0.001,
                      motion.sampleTime != 230 || abs(yaw) <= 0.005,
                      motion.sampleTime != 238 || abs(yaw - 0.10) <= 0.005
                else { throw RenderError.badCommand("Unexpected pre-pivot facing") }
                if motion.sampleTime == 246 { prePivotYaw = yaw }
            }
        }
        if let observer = motion.neighbor, let prior = previous.neighbor {
            let dz = RigNeighbor.lane - motion.travel
            let separation = simd_length(SIMD2(observer.x,dz))
            closest = min(closest ?? separation,separation)
            let still = simd_length(SIMD2(RigNeighbor.home,dz))
            unresponsive = min(unresponsive ?? still,still)
            neighborStep = max(neighborStep,abs(observer.x-prior.x))
            peakGlance = max(peakGlance,abs(observer.glance))
            glanceStep = max(glanceStep,abs(observer.glance-prior.glance))
            if motion.sampleTime == Float(motion.tick) {
                if observer.attention { attentionTicks += 1 }
                if observer.phase == 64 { yieldTicks += 1 }
            }
        }
        if let secondary = motion.secondary {
            clothContacts = secondary.clothContacts
            hairContacts = secondary.hairContacts
            secondaryUpdates = secondary.updates
            secondaryChanges = secondary.changes
            if secondary.reduced && motion.sampleTime == Float(motion.tick) { reducedTicks += 1 }
            for part in RigSecondary.Joint.allCases {
                let offset = motion.pose.locals[part.rawValue].translation
                let value = simd_length(offset)
                if part == .fringe {
                    if hairContacts > 0 { fringeRelease = max(fringeRelease, offset.z) }
                    fringePeak = max(fringePeak,value)
                    fringeDrop = max(fringeDrop, -offset.y)
                } else {
                    if clothContacts > 0 { flapRelease = max(flapRelease, offset.z) }
                    flapPeak = max(flapPeak,value)
                    flapDrop = max(flapDrop, -offset.y)
                }
                secondaryStep = max(secondaryStep,simd_distance(offset,previous.pose.locals[part.rawValue].translation))
                if motion.tick == motion.end && value > 0.001 {
                    throw RenderError.badCommand("Secondary movement did not settle")
                }
            }
        }
        if motion.performance != nil {
            func delta(_ part: RigExpression, _ state: RigMotion) -> V {
                state.pose.locals[part.rawValue].translation
            }
            for part in RigExpression.allCases {
                facialStep = max(facialStep, simd_distance(delta(part, motion), delta(part, previous)))
            }
            if delta(.lid,motion).y <= -0.0125 && delta(.lid,previous).y > -0.0125 { blinks += 1 }
            let gaze = delta(.gaze,motion).x
            gazeMin = min(gazeMin,gaze)
            gazeMax = max(gazeMax,gaze)
            let lower = delta(.lower,motion)
            if -lower.y > jawDrop { jawDrop = -lower.y; jawPeakTick = motion.tick }
            roundPeak = max(roundPeak, lower.z)
            if (324...377).contains(motion.sampleTime) {
                smileError = max(smileError,abs(delta(.corner,motion).y - 0.004))
            }
        }
        if let reaction = motion.reaction {
            let i = RigMotion.Bone.chest.rawValue
            let relative = simd_quatf(vector: motion.pose.locals[i].rotationXYZW)
                * simd_quatf(vector: motion.sourcePose.locals[i].rotationXYZW).inverse
            let angle = 2 * atan2(simd_length(relative.imag), abs(relative.real))
            let age = motion.sampleTime - Float(reaction.onset)
            guard angle.isFinite, relative.imag.z * relative.real < 0.0001,
                  reaction.delivered.allSatisfy({ $0.tick <= UInt64(motion.tick) })
            else { throw RenderError.badCommand("Premature or reversed reaction") }
            if age <= 0 || age >= 30 { residualReaction = max(residualReaction, angle) }
            peakReaction = max(peakReaction, angle)
        }
        strideError = max(strideError, motion.strideError)
        cameraStep = max(cameraStep, simd_length(eyeStep))
        cameraDelta = max(cameraDelta, simd_distance(eyeStep, priorStep))
        rootStep = max(rootStep, simd_distance(current[0].columns.3, prior[0].columns.3))
        for i in current.indices {
            let delta = simd_distance(current[i].columns.3, prior[i].columns.3)
            let dot = simd_dot(motion.pose.locals[i].rotationXYZW, previous.pose.locals[i].rotationXYZW)
            guard delta.isFinite, dot.isFinite else { throw RenderError.resources }
            jointStep = max(jointStep, delta)
            rotationStep = max(rotationStep, 2 * acos(min(1, abs(dot))))
        }
        for tip in [RigMotion.Bone.leftKnee, .leftAnkle, .rightKnee, .rightAnkle] {
            let joint = tip.rawValue
            guard let parent = motion.rig.joints[joint].parentIndex else { throw RenderError.resources }
            let length = simd_distance(current[parent].columns.3, current[joint].columns.3)
            boneLengthError = max(boneLengthError, abs(length - legSegment))
        }
        if motion.curb || motion.extended {
            let holding = (370...415).contains(motion.sampleTime)
            if holding && motion.sampleTime == Float(motion.tick) { heldTicks += 1 }
            if motion.tick == motion.end { releasedDistance = .greatestFiniteMagnitude }
            for hand in motion.hands {
                let m = current[hand.rawValue]
                let p = m * SIMD4(motion.grip?.palm ?? RigMotion.palmOffset, 1)
                guard let palm = body.landmarks[UInt32(hand.rawValue)] else { throw RenderError.resources }
                landmarkError = max(landmarkError, simd_distance(p, SIMD4(palm.point, 1)))
                let distance = simd_distance(p, SIMD4(motion.handTarget(hand), 1))
                if holding {
                    handError = max(handError, distance)
                    let relative = simd_quatf(m).inverse * motion.palmOrientation(hand)
                    handAngle = max(handAngle, 2 * atan2(simd_length(relative.imag), abs(relative.real)))
                }
                if motion.tick == motion.end { releasedDistance = min(releasedDistance, distance) }
            }
        }
        var nearest = Double.infinity
        var contacts = [V]()
        contacts.reserveCapacity(32)
        for foot in motion.feet {
            let i = foot.ankle.rawValue
            // Independent take-off schedule. Latch the measured ankle on first
            // contact and keep it fixed until lift-off, even if a target moves.
            let starts: [Float] = foot.ankle == .rightAnkle ? [30, 94, 158, 246, 480] : [62, 126, 190, 278, 512]
            let inset: Float = motion.swingWindow.liftOff > 0 ? 3 : 0
            let swinging = starts.contains { motion.sampleTime > $0 + inset && motion.sampleTime < $0 + 32 - inset }
            guard foot.planted != swinging else { throw RenderError.badCommand("Contact schedule mismatch") }
            if let reaction = motion.reaction, motion.tick > 0, motion.sampleTime == Float(motion.tick) {
                let landed = foot.planted && anchors[i] == nil
                let id: UInt32 = foot.ankle == .rightAnkle ? 1 : 2
                let emitted = reaction.delivered.contains { $0.id == id && $0.tick == UInt64(motion.tick) }
                guard emitted == landed else { throw RenderError.badCommand("Footfall out of sync") }
            }
            if swinging {
                anchors[i] = nil
            } else if anchors[i] == nil {
                anchors[i] = current[i]
                stances += 1
            }
            if foot.planted {
                let up = current[i].columns.1
                let normal = course == "ramp" ? simd_normalize(V(0,1,-0.08)) : RigMotion.y
                footTiltError = max(footTiltError, simd_distance(up, SIMD4(normal, 0)))
                guard let sole = body.landmarks[UInt32(i)] else { throw RenderError.resources }
                let expected = foot.target + foot.orientation.act([0, -0.08, 0])
                landmarkError = max(landmarkError, simd_distance(sole.point, expected))
                footTiltError = max(footTiltError, simd_distance(sole.axis, normal))
                let offset = body.centerOfMass - SIMD3<Double>(sole.point)
                nearest = min(nearest, simd_length(SIMD2(offset.x, offset.z)))
            }
            // All vertices of the lowest boot ring and the ankle projection.
            for k in 0...16 {
                let a = Float(k) * .pi / 8
                let sole = k == 16 ? V(0,-0.08,0) : V(0.058*cos(a),-0.08,0.042 + 0.123*sin(a))
                let p = current[i] * SIMD4(sole, 1)
                let ground: Float
                if course == "ramp" { ground = p.z * 0.08 }
                else if course == "stairs" && p.z >= 1.26 { ground = 0.20 }
                else { ground = motion.curb && p.z >= 0.90 ? 0.10 : 0 }
                penetration = max(penetration, ground - p.y)
                if foot.planted {
                    if k < 16 { contacts.append(V(p.x, p.y, p.z)) }
                    if ground == 0 { lowContacts += 1 } else { highContacts += 1 }
                    plant = max(plant, abs(p.y - ground))
                    let anchor = SIMD4(foot.target + foot.orientation.act(sole), 1)
                    plant = max(plant, Self.error(current[i], sole: sole, anchor: anchor))
                    if plants == 0 {
                        var displaced = current[i]
                        displaced.columns.3.x += 0.02
                        guard Self.error(displaced, sole: sole, anchor: anchor) > 0.002
                        else { throw RenderError.badCommand("Missed displaced contact") }
                    }
                    guard let first = anchors[i] else { throw RenderError.resources }
                    stanceDrift = max(stanceDrift, simd_distance(p, first * SIMD4(sole, 1)))
                    uncontrolled = max(uncontrolled, simd_distance(raw[i] * SIMD4(sole, 1), anchor))
                    plants += 1
                } else if motion.tick < 94 { clearance = max(clearance, p.y - ground) }
            }
        }
        if nearest.isFinite { supportOffset = max(supportOffset, nearest) }
        let start = DispatchTime.now().uptimeNanoseconds
        let margin: Double
        if let velocity {
            guard let margins = body.supportMargins(contacts: contacts, velocityXZMetresPerSecond: velocity,
                legLengthMetres: 2 * legSegment, gravityMetresPerSecondSquared: 9.81) else { throw RenderError.resources }
            try movingSupport.record(margins, tick: motion.tick)
            margin = margins.projected
        } else {
            guard let projected = body.supportMargin(contacts: contacts) else { throw RenderError.resources }
            margin = projected
        }
        supportTimes.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        let shift = simd_length(motion.pelvisShift)
        guard shift <= 0.045001, motion.pelvisShift.y == 0 else { throw RenderError.resources }
        maximumPelvisShift = max(maximumPelvisShift, shift)
        if motion.rejectedShift { rejectedWeightShifts += 1 }
        if contacts.count == 16 {
            singleSupportFrames += 1
            meanSingleSupportExcursion += (max(0, -margin) - meanSingleSupportExcursion) / Double(singleSupportFrames)
        } else {
            guard shift == 0 else { throw RenderError.badCommand("Residual pelvis correction") }
            doubleSupportFrames += 1
        }
        if margin < 0 { outsideSupportFrames += 1 }
        meanSupportExcursion += (max(0, -margin) - meanSupportExcursion) / Double(frames + 1)
        if margin < minimumSupportMargin {
            minimumSupportMargin = margin
            minimumSupportTick = motion.sampleTime
        }
        maximumSupportMargin = max(maximumSupportMargin, margin)
        frames += 1
    }

    static func referencePoint(_ position: SIMD3<Float>, row: SkinBinding.Influences,
                               palette: [simd_float4x4], volume: Bool) throws -> SIMD4<Float> {
        var expected = SIMD4<Float>.zero
        if volume {
            // Double-precision reference from the ordinary affine palette.
            var real = SIMD4<Double>.zero, dual = SIMD4<Double>.zero
            let weight = simd_reduce_max(row.weights)
            guard let lane = (0..<4).first(where: { row.weights[$0] == weight }) else { throw RenderError.resources }
            let pivot = simd_quatf(palette[Int(row.jointIndices[lane])]).vector
            for k in 0..<4 where row.weights[k] > 0 {
                let m = palette[Int(row.jointIndices[k])]
                let q = simd_quatd(vector: SIMD4<Double>(simd_quatf(m).vector)).normalized
                let t = m.columns.3
                let signed = simd_dot(q.vector, SIMD4<Double>(pivot)) < 0 ? -row.weights[k] : row.weights[k]
                let offset = simd_quatd(real: 0, imag: SIMD3<Double>(SIMD3(t.x,t.y,t.z)))
                real += Double(signed) * q.vector
                dual += Double(signed) * (offset * q).vector / 2
            }
            let rotation = simd_quatd(vector: real).normalized
            let offset = (simd_quatd(vector: dual) * rotation.inverse).imag * (2 / simd_length(real))
            expected = SIMD4(SIMD3<Float>(rotation.act(SIMD3<Double>(position)) + offset), 1)
        } else {
            for k in 0..<4 {
                expected += (palette[Int(row.jointIndices[k])] * SIMD4(position, 1)) * row.weights[k]
            }
        }
        return expected
    }

    mutating func compare(_ output: SkinDeformationPass.Output, skin: SkinBinding, motion: RigMotion) throws {
        let pose = motion.renderPose
        guard let palette = skin.palette(for: pose) else { throw RenderError.resources }
        let vertices = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
        let tangents = output.tangents.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        // Transform sampled GPU positions back into the rigid parent frame
        // to compare against the chest front and maximum brow envelopes.
        guard let globals = skin.skeleton.globalMatrices(for: pose) else { throw RenderError.resources }
        let head = globals[RigMotion.Bone.head.rawValue].inverse
        let chest = globals[RigMotion.Bone.chest.rawValue].inverse
        if let detail = motion.surfaces {
            try movingSurfaces?.tailored?.checkGPU(detail, volume: volume, vertices: vertices)
            movingSurfaces?.checkAttachment(detail, globals: globals, vertices: vertices)
        }
        var hemMin = Float.infinity, hemMax = -Float.infinity
        for (i, rest) in skin.mesh.vertices.enumerated() {
            let row = skin.influences[i]
            var part = RigSecondary.Joint(rawValue: Int(row.jointIndices.x))
            var isLining = false
            if let detail = motion.surfaces, i >= detail.first {
                let offset = i - detail.first
                let cloth = RigMovingSurfaces.vertex(RigMovingSurfaces.hair)
                part = offset < cloth ? .fringe : .flap
                isLining = offset < cloth + RigMovingSurfaces.sheet
            }
            if gripCheck == nil, let part {
                if part == .fringe {
                    let gap = (head * vertices[i].point).y - 0.120
                    fringeClearance = min(fringeClearance ?? gap, gap)
                } else {
                    let depth = (chest * vertices[i].point).z
                    if !isLining && rest.uv.y == 0 {
                        // Subtract the authored relief so a rigidly lifted
                        // flap cannot satisfy the differential motion gate.
                        let shift = depth - rest.position.z
                        hemMin = min(hemMin, shift)
                        hemMax = max(hemMax, shift)
                    }
                    let gap = depth - 0.140
                    flapClearance = min(flapClearance ?? gap, gap)
                }
            }
            let expected = try Self.referencePoint(rest.position, row: row, palette: palette, volume: volume)
            let error = simd_distance(expected, vertices[i].point)
            let n = vertices[i].normal, t = tangents[i]
            let tangent = V(t.x,t.y,t.z)
            guard error.isFinite, simd_length(n).isFinite, simd_length(tangent).isFinite,
                  n.w == 0, t.w == rest.tangent?.w else { throw RenderError.resources }
            positionError = max(positionError, error)
            basisError = max(basisError, abs(simd_length(n) - 1), abs(simd_length(tangent) - 1), abs(simd_dot(V(n.x,n.y,n.z), tangent)))
        }
        if clothContacts > 0, hemMin <= hemMax { hemFlex = max(hemFlex, hemMax - hemMin) }
        samples += 1
    }
}

extension RigLab {
    struct Photo {
        let tick: Int
        let yaw, pitch, scale: Float

        init?(_ values: [String]) {
            guard values.count == 4, let tick = Int(values[0]), (0...576).contains(tick),
                  let yaw = Float(values[1]), (-45...45).contains(yaw),
                  let pitch = Float(values[2]), (-10...20).contains(pitch),
                  let scale = Float(values[3]), (0.65...1.5).contains(scale) else { return nil }
            self.tick = tick
            self.yaw = yaw
            self.pitch = pitch
            self.scale = scale
        }
    }

    private static func prepare(_ lab: RigPlayback) throws ->
        (OffscreenFramePlan, ToneMapPass?, StreetRenderer, StreetOffscreenBindings) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let plan = OffscreenFramePlan(width: 640, height: 360, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 8 * 1024 * 1024, hdr: lab.lighting != nil),
              plan.readbackBytes == 640 * 360 * 4 else { throw RenderError.resources }
        let resolve = try lab.lighting.map { try ToneMapPass(device: device, style: .pbrNeutral(exposure: $0.exposure)) }
        let format = resolve == nil ? ToneMapPass.outputFormat : ToneMapPass.sceneFormat
        let renderer = try StreetRenderer(device: device, color: format, layout: layout,
                                          pointLight: lab.light, diffuseProbe: lab.lighting?.probe,
                                          meshTable: lab.table, skin: lab.skin)
        let frame = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        return (plan, resolve, renderer, frame)
    }

    private static func orbitEye(target: SIMD3<Float>, offset: SIMD3<Float>,
                                 yaw: Float, pitch: Float, scale: Float) -> SIMD3<Float> {
        let right = simd_normalize(simd_cross(RigMotion.y, offset))
        let tilt = simd_quatf(angle: -pitch * .pi / 180, axis: right)
        let orbit = simd_quatf(angle: yaw * .pi / 180, axis: RigMotion.y)
        return target + orbit.act(tilt.act(offset)) * scale
    }

    static func still(_ lab: RigPlayback, _ photo: Photo) throws -> Data {
        guard photo.tick <= lab.initial.end else { throw RenderError.badCommand("Tick outside take") }
        let session = NativeStreetSceneSession(scene: try lab.scene())
        let step = NativeStreetSceneInput(elapsedSeconds: RigMotion.delta)
        for _ in 0..<photo.tick {
            guard session.advance(step) == .updated else { throw RenderError.resources }
        }
        let original = session.snapshot
        let toggle = NativeStreetSceneInput(elapsedSeconds: 0, action: true)
        guard session.advance(toggle) == .unchanged, session.advance(step) == .unchanged,
              lab.displayed.tick == photo.tick, let pose = session.pose else { throw RenderError.resources }
        var paused = true
        defer { if paused { session.advance(toggle) } }
        let target = lab.initial.grip == nil ? original.target : lab.displayed.gripCenter
        let closeOffset = lab.initial.cup == nil ? SIMD3<Float>(0.21,0.14,0.14) : SIMD3<Float>(-0.06,0.15,0.35)
        let offset = lab.initial.grip == nil ? original.eye - original.target : closeOffset
        let eye = lab.initial.grip == nil && photo.yaw == 0 && photo.pitch == 0 && photo.scale == 1
            ? original.eye : orbitEye(target: target, offset: offset, yaw: photo.yaw, pitch: photo.pitch, scale: photo.scale)
        let (plan, resolve, renderer, frame) = try prepare(lab)
        guard let view = BoxSceneSnapshot(eye: eye, target: target, boxes: original.boxes,
                                         meshPlacements: original.meshPlacements),
              let command = renderer.queue.makeCommandBuffer(),
              try renderer.encodeSkinned(snapshot: view, pose: pose, slot: 0, aspect: 640.0 / 360,
                  pass: frame.makeScenePass(), command: command) == .sceneEncoded else { throw RenderError.resources }
        if let resolve {
            guard let source = frame.radiance,
                  resolve.encode(source: source, output: frame.output, command: command) else { throw RenderError.resources }
        }
        try frame.encodeReadback(command)
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed, session.snapshot.eye == original.eye,
              session.pose?.locals == pose.locals else { throw RenderError.resources }
        let pixels = Data(bytes: frame.readback.contents(), count: plan.readbackBytes)
        let png = NSMutableData()
        let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        guard let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: 640, height: 360, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: 2560, space: space, bitmapInfo: bitmap, provider: provider,
                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)
        else { throw RenderError.resources }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), png.length <= 2 * 1024 * 1024 else { throw RenderError.resources }
        let resumed = session.advance(toggle)
        paused = false
        guard photo.tick == lab.initial.end || (resumed == .updated && session.advance(step) == .updated
              && lab.displayed.tick == photo.tick + 1) else { throw RenderError.resources }
        return png as Data
    }

    static func replay(_ lab: RigPlayback, frames: Bool, history: Bool) throws -> RigMeasurements {
        let (plan, resolve, renderer, frame) = try prepare(lab)
        let session = NativeStreetSceneSession(scene: try lab.replayScene())
        let binding = lab.skin.binding
        do {
            _ = try SkinDeformationPass(skin: binding, queue: renderer.queue, framesInFlight: 3, budgetBytes: 1)
            throw RenderError.badCommand("Undersized skin budget accepted")
        } catch SkinDeformationPass.Rejection.invalidBudget {}
        // Separate readback probe. It never lends a slot to the live renderer.
        let probe = try SkinDeformationPass(skin: binding, queue: renderer.queue, framesInFlight: 3,
                                            budgetBytes: lab.skin.budgetBytes, deformation: lab.skin.deformation,
                                            sharedBudget: lab.skinLedger)
        var result = RigMeasurements()
        if let detail = lab.initial.surfaces {
            result.movingSurfaces = .init()
            if detail.tailoring != nil { result.movingSurfaces?.tailored = .init() }
        }
        result.slow = lab.slow
        result.neighborPoses = lab.neighbor?.entries.count ?? 0
        result.tableBytes = lab.table.estimatedLogicalBytes
        result.fixed = lab.fixed
        result.course = lab.initial.course.rawValue
        result.lighting = lab.lighting?.setup.rawValue
        result.exposureStops = lab.lighting?.exposure.stops
        result.wetness = lab.lighting?.wetness
        result.study = lab.study
        result.portrait = lab.portrait
        if lab.portrait, lab.initial.performance != nil {
            result.turnedIrisPixels = [.init(yawDegrees: -35), .init(yawDegrees: 45)]
        }
        result.humanFinishes = lab.skin.finishes.isEmpty ? nil : lab.skin.finishes.count
        result.diffusionBytes = (lab.skin.diffusion?.samples.count ?? 0) * MemoryLayout<SIMD4<Float>>.stride
        result.materialCount = binding.mesh.materials.count
        result.submeshCount = binding.mesh.submeshes.count
        result.volume = lab.skin.deformation == .rigidDualQuaternion
        result.warm = lab.warm
        result.curb = lab.initial.curb
        result.logicalSkinBytes = probe.logicalBufferBytes
        let ledger = lab.skinLedger.snapshot
        result.residentSkinBytes = ledger.resident.estimatedByteCount
        result.peakSkinBytes = ledger.peakEstimatedByteCount
        guard ledger.liveLeaseCount == 2, ledger.staging.estimatedByteCount == 0,
              result.residentSkinBytes == 2 * probe.logicalBufferBytes else {
            throw RenderError.badCommand("Skin buffer accounting mismatch")
        }
        result.gripCheck = lab.initial.grip.map {
            RigGripCheck(size: $0.size.rawValue, opposition: $0.opposed ? .init() : nil,
                         cup: lab.initial.cup == nil ? nil : RigCupCheck())
        }
        result.vertices = binding.mesh.vertices.count
        result.indices = binding.mesh.indices.count
        result.joints = binding.skeleton.joints.count
        result.legSegment = -binding.skeleton.joints[RigMotion.Bone.leftKnee.rawValue].restLocal.translation.y
        result.keys = lab.initial.keyCount
        result.faceKeys = lab.initial.performance?.keyCount ?? 0
        if let fit = lab.portraitFit {
            result.faceStudy = .init(shape: fit.shape.rawValue, pupilRadius: fit.pupilRadius)
        }
        result.transferMS = lab.initial.transferMS
        result.paletteBytes = result.joints * MemoryLayout<simd_float4x4>.stride

        @MainActor func deformed(_ pose: Skeleton.Pose) throws -> SkinDeformationPass.Output {
            guard let cmd = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
            let output = try probe.encode(pose: pose, slot: 0, command: cmd)
            cmd.commit()
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else { throw RenderError.resources }
            return output
        }
        @MainActor func readback(_ cmd: any MTLCommandBuffer) throws {
            if let resolve {
                guard let source = frame.radiance,
                      resolve.encode(source: source, output: frame.output, command: cmd) else { throw RenderError.resources }
            }
            try frame.encodeReadback(cmd)
        }

        @MainActor func draw(_ slot: Int, override: Skeleton.Pose? = nil, view: BoxSceneSnapshot? = nil) throws -> (Data, Double) {
            guard let pose = override ?? session.pose, let cmd = renderer.queue.makeCommandBuffer(),
                  try renderer.encodeSkinned(snapshot: view ?? session.snapshot, pose: pose, slot: slot, aspect: 640.0 / 360,
                                             pass: frame.makeScenePass(), command: cmd) == .sceneEncoded
            else { throw RenderError.badCommand("Missing skinned draw") }
            try readback(cmd)
            cmd.commit()
            cmd.waitUntilCompleted()
            let ms = (cmd.gpuEndTime - cmd.gpuStartTime) * 1000
            guard cmd.status == .completed, ms > 0, ms.isFinite else { throw RenderError.resources }
            return (Data(bytes: frame.readback.contents(), count: plan.readbackBytes), ms)
        }

        func changedPixels(_ a: Data, _ b: Data) -> Int {
            var count = 0
            for p in Swift.stride(from: 0, to: a.count, by: 4) {
                for k in 0..<3 where abs(Int(a[p+k]) - Int(b[p+k])) > 3 {
                    count += 1
                    break
                }
            }
            return count
        }

        @MainActor func shiftedDraw(_ shift: SIMD2<Float>) throws -> Data {
            guard let pose = session.pose, let cmd = renderer.queue.makeCommandBuffer(),
                  try renderer.encodeSkinRasterReference(snapshot: session.snapshot, pose: pose, slot: 0,
                    pass: frame.makeScenePass(), command: cmd, shift: shift) == .sceneEncoded
            else { throw RenderError.resources }
            try readback(cmd)
            cmd.commit()
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else { throw RenderError.resources }
            return Data(bytes: frame.readback.contents(), count: plan.readbackBytes)
        }

        @MainActor func background(_ shift: SIMD2<Float> = .zero, omitNeighbor: Bool = false) throws -> Data {
            let view = session.snapshot
            guard let empty = BoxSceneSnapshot(eye: view.eye, target: view.target, boxes: view.boxes,
                                               meshPlacements: view.meshPlacements?.filter {
                                                   $0.resource != lab.skin.handle && (!omitNeighbor || $0.actorID?.rawValue != 2)
                                               }),
                  let cmd = renderer.queue.makeCommandBuffer(),
                  renderer.encodeBoxRasterReference(snapshot: empty, pass: frame.makeScenePass(), command: cmd, rasterShiftPixels: shift)
            else { throw RenderError.resources }
            try readback(cmd)
            cmd.commit()
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else { throw RenderError.resources }
            return Data(bytes: frame.readback.contents(), count: plan.readbackBytes)
        }

        for _ in 0..<5 { _ = try draw(0) }
        let start = try draw(0).0
        // Compare across all allocations before the first state change.
        for slot in [1, 2, 0] {
            guard try draw(slot).0 == start else { throw RenderError.badCommand("Unstable initial skin draw") }
        }
        let reset = NativeStreetSceneInput(elapsedSeconds: 0, reset: true)
        let initialView = session.snapshot
        @MainActor func verifyReset(_ label: String, slot: Int) throws {
            guard session.advance(reset) == .updated, lab.displayed.tick == 0,
                  session.pose?.locals == lab.initial.renderPose.locals else {
                throw RenderError.badCommand("\(label) reset did not restore the pose")
            }
            guard session.snapshot.eye == initialView.eye, session.snapshot.target == initialView.target,
                  session.snapshot.boxes == initialView.boxes, session.snapshot.meshPlacements == initialView.meshPlacements
            else { throw RenderError.badCommand("\(label) reset changed camera or geometry") }
            let image = try draw(slot).0
            if image != start {
                var count = 0, first = 0
                for i in start.indices where image[i] != start[i] {
                    if count == 0 { first = i }
                    count += 1
                }
                throw RenderError.badCommand("\(label) reset differed in \(count) bytes starting at byte \(first), \(start[first]) to \(image[first])")
            }
        }
        let input = NativeStreetSceneInput(elapsedSeconds: RigMotion.delta)
        // Exercise native action, pause, restart inside a transition and bounded catch-up.
        guard session.advance(.init(elapsedSeconds: 10)) == .updated, lab.displayed.tick == (lab.slow ? 3 : 6),
              session.advance(.init(elapsedSeconds: 0, action: true)) == .unchanged,
              session.advance(input) == .unchanged,
              session.advance(.init(elapsedSeconds: 0, action: true)) == .updated else { throw RenderError.resources }
        for _ in 0..<(35 * (lab.slow ? 2 : 1)) where lab.displayed.tick < 35 {
            guard session.advance(input) == .updated else { throw RenderError.resources }
        }
        guard lab.displayed.tick == 35, session.pose?.locals != lab.initial.renderPose.locals, try draw(1).0 != start
        else { throw RenderError.badCommand("Interrupted transition did not move") }
        try verifyReset("Interrupted", slot: 2)
        let massBinding = lab.initial.body
        if lab.initial.usesPackedBody { result.packedBodyKilograms = massBinding.kilograms }
        var lastCenter: SIMD3<Double>?
        var acceptedCenter: SIMD3<Double>?
        var bindingTimes = [Double](), digitTimes = [Double](), supportTimes = [Double]()
        var cpu = [Double](), gpu = [Double]()
        var previous = lab.initial, eye = session.snapshot.eye
        var step = SIMD3<Float>.zero
        let stride = lab.slow ? 2 : 1
        var anchors = [Int: simd_float4x4]()
        // Check one walk loop seam, a reach and the contact response against
        // the live take. Restored pose state never owns committed effects.
        var checkpoints = [Int: RigMotion]()
        var lastWalkTime: Double?
        var crossedLoop = false
        var motionCheck = RigHistory()
        var hash = SHA256(), rootHash = SHA256(), body = SHA256(), expression = SHA256()
        for i in 0...(lab.initial.end * stride) {
            if i > 0 {
                let before = DispatchTime.now().uptimeNanoseconds
                let update = session.advanceFrame(liveInput: .init(elapsedSeconds: 0))
                cpu.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6)
                guard update.result == .updated, case let .skinned(_, pose, id) = update.frame,
                      pose.locals == lab.displayed.renderPose.locals,
                      id == (pose.locals != previous.renderPose.locals ? UInt64(i) : nil)
                else { throw RenderError.badCommand("Skinned replay step mismatch") }
                if id != nil { result.taggedPoseSteps += 1 }
            }
            let current = lab.displayed
            try result.movingSurfaces?.measure(current, previous: previous)
            if i == 35 * stride { try current.verifyPlaybackCheckpoint() }
            if current.digitSolveMS > 0 { digitTimes.append(current.digitSolveMS) }
            guard current.sampleTime == Float(i) / Float(stride),
                  session.pose?.locals == current.renderPose.locals else { throw RenderError.badCommand("Replay clock mismatch") }
            let displacement = session.snapshot.eye - eye
            let startBinding = DispatchTime.now().uptimeNanoseconds
            guard let sample = massBinding.sample(current.pose) else { throw RenderError.resources }
            bindingTimes.append(Double(DispatchTime.now().uptimeNanoseconds - startBinding) / 1e6)
            if let lastCenter {
                result.massStep = max(result.massStep, simd_distance(sample.centerOfMass, lastCenter))
            } else {
                result.massHeight = sample.centerOfMass.y
            }
            lastCenter = sample.centerOfMass
            // The slow replay inserts half ticks. Never let them become the
            // previous authoritative position or change the velocity interval.
            var velocity: SIMD2<Float>?
            if i.isMultiple(of: stride) {
                if let acceptedCenter {
                    let v = (sample.centerOfMass - acceptedCenter) / RigMotion.delta
                    velocity = SIMD2(Float(v.x), Float(v.z))
                }
                acceptedCenter = sample.centerOfMass
            }
            try result.measure(current, body: sample, velocity: velocity, previous: previous, eyeStep: displacement,
                               priorStep: step, anchors: &anchors, supportTimes: &supportTimes)
            if current.cup != nil {
                try result.gripCheck?.cup?.measure(current, session.snapshot, previous: previous)
                if i == 354 * stride || i == 392 * stride {
                    let cases: [RigCup.Interruption] = current.tick == 354 ? [.cancelled] : [.displaced, .unloaded]
                    for reason in cases {
                        guard let recovered = try result.gripCheck?.cup?.interrupt(current, reason: reason, lab: lab)
                        else { throw RenderError.resources }
                        _ = try draw((i+1)%3, override: recovered.pose, view: recovered.snapshot)
                    }
                }
            }
            step = displacement
            previous = current
            eye = session.snapshot.eye
            if i.isMultiple(of: stride) {
                let globals = sample.globals
                withUnsafeBytes(of: globals[0]) { rootHash.update(bufferPointer: $0) }
                globals.withUnsafeBytes { hash.update(bufferPointer: $0) }
                if let detail = current.surfaces {
                    for point in detail.points + (detail.tailoring?.positions ?? []) {
                        withUnsafeBytes(of: SIMD4(point,1)) { hash.update(bufferPointer: $0) }
                    }
                }
                globals.prefix(RigMotion.Bone.allCases.count).withUnsafeBytes { body.update(bufferPointer: $0) }
                if current.performance != nil {
                    for part in [RigExpression.gaze, .lid, .brow, .corner] {
                        withUnsafeBytes(of: globals[part.rawValue]) { expression.update(bufferPointer: $0) }
                    }
                }
            }
            var points = [SIMD4<Float>]()
            let shift = history && i.isMultiple(of: stride) ? RigHistory.shift(current.tick) : nil
            let checkingGrip = current.grip != nil && (335...455).contains(current.sampleTime)
            let checkingMouth = result.faceStudy != nil && i.isMultiple(of: stride)
                && [324,334,341,351,377].contains(current.tick)
                && (current.performance?.sample(at: 334)?.jaw ?? 0) > 0
            if result.faceStudy != nil && i.isMultiple(of: stride) && [382,478].contains(current.tick) {
                let q = current.pose.locals[RigMotion.Bone.chest.rawValue].rotationXYZW
                result.faceStudy?.chestPitch.append(2*atan2(q.x,q.w))
            }
            if checkingGrip || checkingMouth || i.isMultiple(of: 24 * stride) {
                let output = try deformed(current.renderPose)
                try result.compare(output, skin: binding, motion: current)
                if i.isMultiple(of: 24 * stride) {
                    try result.faceStudy?.checkJaw(output, mesh: binding.mesh)
                }
                if checkingMouth {
                    try result.faceStudy?.mouth(output, mesh: binding.mesh, tick: current.tick)
                }
                if checkingGrip {
                    try result.gripCheck?.measure(output, binding: binding, motion: current, scene: session.snapshot)
                }
                if shift != nil {
                    let v = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
                    points = binding.mesh.vertices.indices.map { v[$0].point }
                }
            }
            let (pixels, ms) = try draw(i % 3)
            gpu.append(ms)
            if let detail = current.surfaces, i == 432 * stride {
                try detail.verifyRecovery(body: current.pose)
                try result.movingSurfaces?.tailored?.checkRecovery(detail, body: current.pose)
                guard let press = try result.movingSurfaces?.checkPalm(current) else { throw RenderError.resources }
                try result.movingSurfaces?.checkPressedVertices(deformed(press), binding: binding, pose: press)
                result.movingSurfaces?.recovered = true
                for hair in [true,false] {
                    let parent = sample.globals[(hair ? RigMotion.Bone.head : .chest).rawValue]
                    let focus = parent * SIMD4<Float>(0,hair ? 0.165 : 0.17,hair ? 0.1 : 0.15,1)
                    let offset = parent * SIMD4<Float>(0.09,0.01,0.17,0)
                    let target = SIMD3(focus.x,focus.y,focus.z)
                    guard let close = BoxSceneSnapshot(eye: target + SIMD3(offset.x,offset.y,offset.z), target: target,
                        boxes: session.snapshot.boxes, meshPlacements: session.snapshot.meshPlacements)
                    else { throw RenderError.resources }
                    let active = try draw(0, view: close).0
                    let resting = try draw(1, override: detail.control(hair ? .strands : .panels), view: close).0
                    let label = hair ? "strands" : "panels"
                    try writeWeatherCaptures([(label,active),(label+"-rest",resting)], width: 640, height: 360)
                    if detail.tailoring != nil {
                        let distance = hair ? SIMD3<Float>(0.155,0.06,0.195) : SIMD3<Float>(0.23,-0.085,0.66)
                        let orbit = parent * SIMD4(distance,0)
                        let point = hair ? target : target - SIMD3<Float>(0,0.19,0)
                        guard let view = BoxSceneSnapshot(eye: point+SIMD3(orbit.x,orbit.y,orbit.z), target: point,
                            boxes: [], meshPlacements: session.snapshot.meshPlacements)
                        else { throw RenderError.resources }
                        let live = try draw(0, view: view).0
                        let still = try draw(1, override: detail.control(hair ? .locks : .jacket), view: view).0
                        let name = hair ? "locks" : "jacket"
                        try writeWeatherCaptures([(name,live),(name+"-rest",still)], width: 640, height: 360)
                        if hair { result.movingSurfaces?.tailored?.lockPixels = changedPixels(live,still) }
                        else { result.movingSurfaces?.tailored?.jacketPixels = changedPixels(live,still) }
                    }
                    if hair { result.movingSurfaces?.strandPixels = changedPixels(active,resting) }
                    else {
                        result.movingSurfaces?.panelPixels = changedPixels(active,resting)
                        let frozen = try draw(2, override: detail.control(.shading), view: close).0
                        let hand = try draw(1, override: press, view: close).0
                        try writeWeatherCaptures([("panels-frozen",frozen),("panels-pressed",hand)], width: 640, height: 360)
                        result.movingSurfaces?.shadingPixels = changedPixels(active,frozen)
                    }
                }
            }
            if current.grip != nil, i == 394 * stride {
                // Keep the wrist, object and cameras fixed. Open just the four digits.
                var locals = current.pose.locals
                for j in RigGrip.start..<RigGrip.thumb { locals[j] = current.rig.joints[j].restLocal }
                let target = current.gripCenter
                let closeOffset = current.cup == nil ? SIMD3<Float>(0.21,0.14,0.14) : SIMD3<Float>(-0.06,0.15,0.35)
                guard let open = current.rig.pose(localTransforms: locals),
                      let close = BoxSceneSnapshot(eye: target + closeOffset, target: target,
                          boxes: session.snapshot.boxes, meshPlacements: session.snapshot.meshPlacements)
                else { throw RenderError.resources }
                let control = try draw(0, override: open).0
                let detail = try draw(1, view: close).0
                let openDetail = try draw(2, override: open, view: close).0
                if current.grip?.opposed == true {
                    var released = current.pose.locals
                    // One unlocked link is individually legal but incompatible
                    // with its still-flexed parent. Never publish this probe.
                    let tip = RigGrip.thumb + 1
                    released[tip] = current.rig.joints[tip].restLocal
                    guard let broken = current.rig.pose(localTransforms: released),
                          massBinding.sample(broken) == nil, massBinding.sample(current.pose) != nil
                    else { throw RenderError.badCommand("Thumb coupling failed to reject or recover") }
                    result.gripCheck?.opposition?.rejectedUncoupledPose = true
                    for j in RigGrip.thumb..<released.count { released[j] = current.rig.joints[j].restLocal }
                    guard let thumb = current.rig.pose(localTransforms: released) else { throw RenderError.resources }
                    let reference = try draw(0, override: thumb, view: close).0
                    result.gripCheck?.opposition?.closePixels = changedPixels(detail, reference)
                }
                if current.cup != nil {
                    guard let hidden = BoxSceneSnapshot(eye: close.eye, target: close.target, boxes: close.boxes,
                        meshPlacements: close.meshPlacements?.filter { $0.actorID != RigCup.actor })
                    else { throw RenderError.resources }
                    let empty = try draw(0, view: hidden).0
                    result.gripCheck?.cup?.visiblePixels = changedPixels(detail, empty)
                }
                result.gripCheck?.gameplayPixels = changedPixels(pixels, control)
                result.gripCheck?.closePixels = changedPixels(detail, openDetail)
            }
            if (current.curb || current.extended) && i == 384 * stride {
                // Reconstruct the input to the hold without disturbing leg IK.
                var locals = current.pose.locals
                for hand in current.hands {
                    var index = hand.rawValue
                    for _ in 0..<3 {
                        locals[index] = current.uncorrected.locals[index]
                        guard let parent = current.rig.joints[index].parentIndex else { throw RenderError.resources }
                        index = parent
                    }
                }
                let targets = try current.handContacts()
                guard let input = current.rig.pose(localTransforms: locals), let last = targets.last,
                      let miss = SkeletalBody.Contact(landmarkID: last.landmarkID, target: last.target + [0,3,0],
                          orientationXYZW: last.orientationXYZW, bendDirection: last.bendDirection)
                else { throw RenderError.resources }
                var displaced = targets
                displaced[targets.count - 1] = miss
                guard massBinding.fitting(input, contacts: displaced, positionToleranceMetres: 0.003,
                                          angleToleranceRadians: 0.001) == nil,
                      let retry = massBinding.fitting(input, contacts: targets, positionToleranceMetres: 0.003,
                                                       angleToleranceRadians: 0.001),
                      retry.locals == current.pose.locals,
                      let retryView = binding.skeleton.pose(localTransforms:
                        retry.locals + current.renderPose.locals.dropFirst(retry.locals.count)),
                      try draw((i+1) % 3, override: retryView).0 == pixels
                else { throw RenderError.badCommand("Contact miss or recovery mismatch") }
                result.recoveredContacts = targets.count
            }
            if let reaction = current.reaction, i.isMultiple(of: stride) {
                if let time = current.walkTime, let lastWalkTime, time < lastWalkTime,
                   (93...95).contains(current.tick) { crossedLoop = true }
                lastWalkTime = current.walkTime
                if [61, 360, 455].contains(current.tick) { checkpoints[current.tick] = current }
                if [93, 94, 95, 370, 371, 466, 467].contains(current.tick) {
                    let base = current.tick < 360 ? 61 : current.tick < 455 ? 360 : 455
                    guard var restored = checkpoints[base] else { throw RenderError.resources }
                    for _ in base..<current.tick { try restored.step() }
                    guard restored.renderPose.locals == current.renderPose.locals,
                          restored.reaction?.delivered == reaction.delivered,
                          try draw((i+1) % 3, override: restored.renderPose).0 == pixels
                    else { throw RenderError.badCommand("Rollback changed the rendered pose") }
                    if current.tick == 466 || current.tick == 467 {
                        guard try lab.seekFrame(to: lab.initial.end + 1) == nil,
                              let sought = try lab.seekFrame(to: current.tick),
                              sought.pose.locals == current.renderPose.locals,
                              try draw((i+2) % 3, override: sought.pose, view: sought.snapshot).0 == pixels
                        else { throw RenderError.badCommand("Seek changed the rendered pose or camera") }
                    }
                    result.recoveryTicks.append(current.tick)
                }
            }
            if let shift {
                try motionCheck.measure(points: points, view: session.snapshot, shift: shift, color: pixels,
                                        empty: background(), shifted: shiftedDraw(shift), shiftedEmpty: background(shift))
            }
            let checkpoint = [80,84,346].contains(current.sampleTime)
            // Sample each authored tick, including the closed hold and
            // reopening. Half-speed playback uses the same integer ticks.
            let blinkWindow = result.humanFinishes != nil && i.isMultiple(of: stride)
                && ((80...93).contains(current.tick) || (342...352).contains(current.tick))
            if lab.portrait, current.performance != nil, checkpoint || blinkWindow {
                // Compare the same view with only the iris patches tucked
                // inside the skull. A fully closed lid must hide both patches.
                var locals = current.renderPose.locals
                guard let hidden = Skeleton.Transform(translation: [0,0,-0.04]) else { throw RenderError.resources }
                locals[RigExpression.gaze.rawValue] = hidden
                guard let control = binding.skeleton.pose(localTransforms: locals) else { throw RenderError.resources }
                let other = try draw(i % 3, override: control).0
                let visible = changedPixels(pixels, other)
                if checkpoint { result.visibleIrisPixels.append(visible) }
                var turned = [Int]()
                let front = session.snapshot
                for index in result.turnedIrisPixels.indices {
                    let eye = orbitEye(target: front.target, offset: front.eye - front.target,
                                       yaw: result.turnedIrisPixels[index].yawDegrees, pitch: 0, scale: 0.85)
                    guard let view = BoxSceneSnapshot(eye: eye, target: front.target, boxes: front.boxes,
                                                      meshPlacements: front.meshPlacements) else { throw RenderError.resources }
                    let posed = try draw(i % 3, view: view).0
                    let hidden = try draw(i % 3, override: control, view: view).0
                    let count = changedPixels(posed, hidden)
                    if checkpoint { result.turnedIrisPixels[index].pixels.append(count) }
                    turned.append(count)
                }
                if blinkWindow {
                    guard turned.count == 2 else { throw RenderError.resources }
                    if (84...86).contains(current.tick) || current.tick == 346 {
                        guard visible == 0, turned.allSatisfy({ $0 == 0 }) else {
                            throw RenderError.badCommand("Visible iris during closed hold at tick \(current.tick)")
                        }
                    }
                    if result.blinkSamples == nil { result.blinkSamples = [] }
                    result.blinkSamples?.append(.init(tick: current.tick, front: visible, left: turned[0], right: turned[1]))
                }
            }
            if lab.neighbor != nil && current.sampleTime == 110 {
                let a = try background(), b = try background(omitNeighbor: true)
                for p in Swift.stride(from: 0, to: a.count, by: 4) {
                    if (0..<3).contains(where: { abs(Int(a[p+$0])-Int(b[p+$0])) > 3 }) {
                        result.neighborPixels += 1
                    }
                }
            }
            if [0, 110, 390].contains(current.sampleTime) {
                try result.surface(tick: current.tick, drawn: pixels, empty: background())
            }
            if frames { try FileHandle.standardOutput.write(contentsOf: pixels) }
        }
        let exhausted = session.advanceFrame(liveInput: reset)
        guard result.taggedPoseSteps >= 3, exhausted.result == .unchanged,
              case let .skinned(_, held, nil) = exhausted.frame, held.locals == previous.renderPose.locals
        else { throw RenderError.badCommand("Missing or stale skinned replay steps") }
        if let reaction = previous.reaction {
            // Build an independent effect sink. A rewind must not play a
            // landing twice. A forward seek discards skipped interactions.
            guard var sink = SkeletalEventCursor(markers: reaction.delivered,
                      duration: UInt64(previous.end), looping: false, maximumDeliveries: 16),
                  let before = sink.advance(through: 95) else { throw RenderError.resources }
            sink.seek(to: 58)
            guard sink.advance(through: 95) == [], before == Array(reaction.delivered.prefix(2))
            else { throw RenderError.badCommand("Rewind repeated a landing") }
            sink.seek(to: 416)
            guard sink.advance(through: 467) == [.init(tick: UInt64(reaction.onset), id: 5)],
                  crossedLoop, result.recoveryTicks == [93,94,95,370,371,466,467]
            else { throw RenderError.badCommand("Seek replayed discarded effects") }
            result.contactTick = reaction.onset
            result.contactSpeed = reaction.speed
            result.eventTicks = reaction.delivered.map(\.tick)
            result.eventIDs = reaction.delivered.map(\.id)
            guard Array(result.eventTicks.dropFirst(8).prefix(3)) == [370,416,UInt64(reaction.onset)],
                  result.eventIDs == [1,2,1,2,1,2,1,2,3,4,5,1,2],
                  (0.08...0.121).contains(result.peakReaction), result.residualReaction <= 0.001,
                  session.advance(reset) == .updated, lab.displayed.reaction?.delivered.isEmpty == true
            else { throw RenderError.badCommand("Reaction or event timeline mismatch") }
            // Drive the same native input through capped stalls, pausing in recovery.
            var paused = false
            for _ in 0..<(100 * stride) where lab.displayed.tick < previous.end {
                guard session.advance(.init(elapsedSeconds: 1)) == .updated else { throw RenderError.resources }
                if !paused, lab.displayed.tick > reaction.onset {
                    let before = lab.displayed
                    guard session.advance(.init(elapsedSeconds: 0, action: true)) == .unchanged,
                          session.advance(input) == .unchanged,
                          lab.displayed.reaction?.delivered == before.reaction?.delivered,
                          lab.displayed.renderPose.locals == before.renderPose.locals,
                          session.advance(.init(elapsedSeconds: 0, action: true)) == .updated
                    else { throw RenderError.badCommand("Reaction pause mismatch") }
                    paused = true
                }
            }
            guard paused, lab.displayed.tick == previous.end, lab.displayed.renderPose.locals == previous.renderPose.locals,
                  lab.displayed.reaction?.delivered == reaction.delivered else {
                throw RenderError.badCommand("Catch-up duplicated or lost events")
            }
        }
        guard abs(previous.travel - (previous.extended ? 1.56 : 1.8)) <= 0.001,
              abs(previous.heading - .pi / 2) <= 0.001 else { throw RenderError.badCommand("Endpoint mismatch") }
        try verifyReset("Endpoint", slot: 0)
        if history {
            result.history = motionCheck.report
            guard motionCheck.report.passed else { throw RenderError.badCommand("Skinned history controls failed") }
        }
        result.bodySHA256 = body.finalize().map { String(format: "%02x", $0) }.joined()
        if let observer = previous.neighbor {
            guard observer.avoided, observer.resumed, observer.phase == 0, !observer.attention,
                  result.attentionTicks >= 20, result.yieldTicks >= 10, result.neighborPixels >= 500,
                  Double(result.closest ?? 0) >= 2 * RigNeighbor.radius, (result.unresponsive ?? 1) < 0.55,
                  result.neighborStep <= 0.018, result.glanceStep <= 0.06, result.peakGlance > 0.1,
                  result.neighborPoses == (lab.fixed ? 3 : 7), result.tableBytes <= 8 * 1024 * 1024
            else { throw RenderError.badCommand("Neighbor did not yield, clear and resume") }
        }
        try result.movingSurfaces?.tailored?.validate()
        try result.movingSurfaces?.validate(end: previous.end, reduced: result.reducedTicks)
        if previous.secondary != nil {
            guard (0.001...0.008).contains(result.fringePeak), (0.001...0.015).contains(result.flapPeak),
                  result.clothContacts > 0, result.flapRelease > 0.004, result.hemFlex > 0.002,
                  result.hairContacts > 0, result.fringeRelease > 0.002,
                  result.secondaryStep <= 0.003,
                  (result.fringeClearance ?? 0) >= 0.001, (result.flapClearance ?? 0) >= 0.001,
                  lab.fixed ? (result.reducedTicks > 0 && result.reducedTicks < previous.end
                               && result.secondaryUpdates < previous.end) : result.secondaryUpdates == previous.end
            else { throw RenderError.badCommand("Secondary movement or clearance mismatch") }
        }
        if let take = previous.performance {
            if lab.portrait {
                func checkIris(_ counts: [Int], yaw: Float) throws {
                    guard counts.count == 3, counts[0] >= 20, counts[1] == 0, counts[2] == 0 else {
                        throw RenderError.badCommand("Iris visibility mismatch \(counts) at yaw \(yaw)")
                    }
                }
                try checkIris(result.visibleIrisPixels, yaw: 0)
                guard result.turnedIrisPixels.count == 2 else { throw RenderError.resources }
                for view in result.turnedIrisPixels { try checkIris(view.pixels, yaw: view.yawDegrees) }
            }
            let voiced = (take.sample(at: 334)?.jaw ?? 0) > 0
            if let face = result.faceStudy {
                guard face.chestPitch.count == 2, face.jawSamples == 1 + lab.initial.end/24,
                      face.sealErrors.count == (voiced ? 3 : 0),
                      face.openings.count == (voiced ? 2 : 0),
                      !voiced || (abs(face.openings[0]-0.0097) <= 0.00001 &&
                                  abs(face.openings[1]-0.00381) <= 0.00001)
                else { throw RenderError.badCommand("Incomplete face sample or incorrect lip opening") }
            }
            guard result.faceKeys <= 64, result.blinks == 2, result.gazeMin < -0.001, result.gazeMax > 0.001,
                  result.facialStep <= 0.006, result.smileError <= 0.00001,
                  voiced ? (result.jawPeakTick == 334 && (0.004...0.012).contains(result.jawDrop)
                            && result.roundPeak >= 0.003) : (result.jawDrop == 0 && result.roundPeak == 0)
            else { throw RenderError.badCommand("Expression, blink or visual speech timing mismatch") }
            result.expressionSHA256 = expression.finalize().map { String(format: "%02x", $0) }.joined()
        }
        result.rootSHA256 = rootHash.finalize().map { String(format: "%02x", $0) }.joined()
        result.poseSHA256 = hash.finalize().map { String(format: "%02x", $0) }.joined()
        func percentile(_ values: [Double], _ p: Double) -> Double {
            values.sorted()[Int(ceil(Double(values.count) * p)) - 1]
        }
        if !digitTimes.isEmpty { result.gripCheck?.solveP99MS = percentile(digitTimes, 0.99) }
        result.cpuP95 = percentile(cpu, 0.95)
        result.bindingP99MS = percentile(bindingTimes, 0.99)
        result.supportP99MS = percentile(supportTimes, 0.99)
        result.cpuP99 = percentile(cpu, 0.99)
        result.gpuP95 = percentile(gpu, 0.95)
        result.gpuP99 = percentile(gpu, 0.99)
        return result
    }
}
