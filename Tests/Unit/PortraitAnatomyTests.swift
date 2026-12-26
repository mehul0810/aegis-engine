import AegisCore
import simd
import XCTest

final class PortraitAnatomyTests: XCTestCase {
    private let rig = PortraitAnatomy(
        negativeEye: [-0.031, 0, 0], positiveEye: [0.031, 0.0003, 0],
        globeRadius: 0.012, irisRadius: 0.0054, lidHalfWidth: 0.012,
        upperOpening: 0.005, lowerOpening: 0.004, mouth: [0, -0.060, 0.025], mouthHalfWidth: 0.022)!

    private func expression(gaze: SIMD2<Float> = .zero, blink: Float = 0,
                            jaw: Float = 0, smile: Float = 0) throws -> FacialPerformance.Sample {
        let performance = try XCTUnwrap(FacialPerformance(
            expressions: [.init(tick: 0, gaze: gaze, blink: blink, smile: smile)],
            visemes: [.init(tick: 0, jaw: jaw)], maximumKeys: 2))
        return try XCTUnwrap(performance.sample(at: 0))
    }

    func testNearFixationConvergesWithoutParallelEyes() throws {
        let pose = try XCTUnwrap(PortraitExpression(sample: expression(gaze: [0.6, -0.3]), focusMetres: 0.36))
        let target = (rig.negativeEye + rig.positiveEye) * 0.5 + pose.fixation
        var axes = [SIMD3<Float>]()
        for side in [false, true] {
            let center = side ? rig.positiveEye : rig.negativeEye
            let axis = rig.eyeRotation(positive: side, pose: pose).act([0, 0, 1])
            XCTAssertLessThan(simd_distance(axis, simd_normalize(target - center)), 0.00001)
            axes.append(axis)
        }
        XCTAssertGreaterThan(axes[0].x - axes[1].x, 0.1)
    }

    func testBlinkWinsOverSpeechSmileAndPitch() throws {
        for pitch: Float in [-1, 0, 1] {
            let sample = try expression(gaze: [1, pitch], blink: 1, jaw: 1, smile: 1)
            let pose = try XCTUnwrap(PortraitExpression(sample: sample, squint: 0.7))
            for step in -20...20 {
                let rims = try XCTUnwrap(rig.lidMargins(positive: true, across: Float(step)/20, pose: pose))
                XCTAssertEqual(rims.x, rims.y, accuracy: 0.00001)
            }
        }
        let wink = try XCTUnwrap(PortraitExpression(sample: expression(), unilateralClosure: [1, 0]))
        let open = try XCTUnwrap(rig.lidMargins(positive: true, across: 0, pose: wink))
        let shut = try XCTUnwrap(rig.lidMargins(positive: false, across: 0, pose: wink))
        XCTAssertGreaterThan(open.x - open.y, 0.008)
        XCTAssertEqual(shut.x, shut.y)
    }

    func testActualRimVerticesMeetWithoutCrossingAndNeckStaysAttached() throws {
        for side in [false, true] {
            let center = side ? rig.positiveEye : rig.negativeEye
            for pitch: Float in [-1, 0, 1] {
                let pose = try XCTUnwrap(PortraitExpression(
                    sample: expression(gaze: [0.4, pitch], jaw: 1, smile: 1),
                    unilateralClosure: side ? [0,1] : [1,0]))
                for step in -9...9 {
                    let x = Float(step) / 10
                    let d = x * rig.lidHalfWidth * (side ? 1 : -1)
                    let rest = try XCTUnwrap(rig.lidMargins(positive: side, across: x, pose: .neutral))
                    func edge(_ y: Float) throws -> SIMD3<Float> {
                        let v = SceneMesh.Vertex(position: center + [d,y,0.013], normal: [0,0,1])
                        return try XCTUnwrap(rig.deform(v, region: .face, pose: pose)).position
                    }
                    let upper = try edge(rest.x), lower = try edge(rest.y)
                    XCTAssertGreaterThanOrEqual(upper.y - lower.y, -0.000001)
                    XCTAssertLessThan(abs(upper.y-lower.y), 0.00025)
                }
                let neck = SceneMesh.Vertex(position: rig.mouth + [0,-0.11,-0.05], normal: [0,0,1])
                XCTAssertEqual(rig.deform(neck, region: .face, pose: pose), neck)
            }
        }
    }

    func testCornealCapAndJawUseIndependentPivots() throws {
        let eye = SceneMesh.Vertex(position: rig.positiveEye + [0, 0, 0.011], normal: [0, 0, 1])
        let cap = try XCTUnwrap(rig.fitEye(eye, iris: true))
        let ball = try XCTUnwrap(rig.fitEye(eye, iris: false))
        XCTAssertGreaterThan(cap.position.z, ball.position.z)
        let vowel = try XCTUnwrap(PortraitExpression(sample: expression(jaw: 0.84), tongue: 1))
        let tooth = SceneMesh.Vertex(position: rig.mouth, normal: [0, 0, 1])
        let upper = try XCTUnwrap(rig.deform(tooth, region: .upperTeeth, pose: vowel))
        let lower = try XCTUnwrap(rig.deform(tooth, region: .lowerTeeth, pose: vowel))
        let tongue = try XCTUnwrap(rig.deform(tooth, region: .tongue, pose: vowel))
        XCTAssertEqual(upper, tooth)
        XCTAssertLessThan(lower.position.y, upper.position.y - 0.010)
        XCTAssertGreaterThan(tongue.position.y, lower.position.y)
        XCTAssertEqual(rig.deform(tooth, region: .lowerTeeth, pose: .neutral), tooth)
    }

    func testCoincidentLipsStaySealedAndMeniscusMeetsUpperLid() throws {
        for y: Float in [-1,1] {
            let lip = SceneMesh.Vertex(position: rig.mouth, normal: [0,y,0])
            XCTAssertEqual(rig.deform(lip, region: .face, pose: .neutral), lip)
        }
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        let wet = try XCTUnwrap(rig.lidSurface(material: material))
        let shut = try XCTUnwrap(PortraitExpression(sample: expression(gaze: [0.1,-0.9], blink: 1, smile: 1)))
        let closed = try wet.vertices.map { try XCTUnwrap(rig.deform($0, region: .lidMargin, pose: shut)) }
        XCTAssertNotNil(SceneMesh(vertices: closed, indices: wet.indices, materials: wet.materials,
                                   submeshes: wet.submeshes, trianglePolicy: .fineDetail))
        let count = closed.count / 4
        for eye in [0,2] {
            for i in stride(from: 0, to: count, by: 8) {
                let upper = closed[eye*count+i+6]
                let lower = closed[(eye+1)*count+i+2]
                XCTAssertLessThan(simd_distance(upper.position, lower.position), 0.00001)
            }
        }
    }

    func testLidStripsAreCappedAndMeetAtBothCornersThroughoutTheBlink() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        for factor: Float in [0.70,1,1.12] {
            let fit = try XCTUnwrap(PortraitAnatomy(
                negativeEye: rig.negativeEye, positiveEye: rig.positiveEye,
                globeRadius: rig.globeRadius, irisRadius: rig.irisRadius,
                lidHalfWidth: factor*rig.globeRadius, upperOpening: 0.008, lowerOpening: 0.008,
                mouth: rig.mouth, mouthHalfWidth: rig.mouthHalfWidth))
            let mesh = try XCTUnwrap(fit.lidSurface(material: material))
            var edges = Set<SIMD2<UInt16>>()
            for triangle in stride(from: 0, to: mesh.indices.count, by: 3) {
                for edge in 0..<3 {
                    let a = mesh.indices[triangle+edge], b = mesh.indices[triangle+(edge+1)%3]
                    if edges.remove([b,a]) == nil { XCTAssertTrue(edges.insert([a,b]).inserted) }
                }
            }
            XCTAssertTrue(edges.isEmpty, "\(edges.count) uncapped edges")
            let count = mesh.vertices.count/4
            for blink: Float in [0,0.7,1,0.24,0] {
                let sample = try expression(gaze: [0.62,-0.7],blink: blink,smile: 0.65)
                let pose = try XCTUnwrap(PortraitExpression(sample: sample, unilateralClosure: [0,0.3]))
                let vertices = try mesh.vertices.map { try XCTUnwrap(fit.deform($0,region: .lidMargin,pose: pose)) }
                XCTAssertNotNil(SceneMesh(vertices: vertices, indices: mesh.indices, materials: mesh.materials,
                                           submeshes: mesh.submeshes, trianglePolicy: .fineDetail))
                for eye in [0,2] {
                    for index in [0,count-8] {
                        let top = vertices[eye*count+index+6], bottom = vertices[(eye+1)*count+index+2]
                        XCTAssertLessThan(simd_distance(top.position,bottom.position),0.00001)
                    }
                }
            }
        }
    }

    func testSilentSmileLiftsBothCornersCheeksAndLowerLidsWithoutOpeningTheLips() throws {
        let smile = try XCTUnwrap(PortraitExpression(sample: expression(smile: 1)))
        func move(_ p: SIMD3<Float>,_ normal: SIMD3<Float>) throws -> SIMD3<Float> {
            let v = SceneMesh.Vertex(position: p,normal: normal)
            return try XCTUnwrap(rig.deform(v,region: .face,pose: smile)).position
        }
        let middle = try move(rig.mouth,[0,1,0])
        XCTAssertEqual(middle,try move(rig.mouth,[0,-1,0]))
        XCTAssertGreaterThan(middle.y-rig.mouth.y,0.002)
        for positive in [false,true] {
            let sign: Float = positive ? 1 : -1
            let corner = rig.mouth + SIMD3<Float>(sign*rig.mouthHalfWidth,-0.0015,0)
            let posed = try move(corner,[0,0,1])
            XCTAssertGreaterThan((posed.x-corner.x)*sign,0.004)
            XCTAssertGreaterThan(posed.y-middle.y,0.003)
            let cheek = (positive ? rig.positiveEye : rig.negativeEye) + SIMD3<Float>(0,-0.021,0.008)
            let lifted = try move(cheek,[0,0,1])
            XCTAssertGreaterThan(lifted.y-cheek.y,0.003)
            let lids = try XCTUnwrap(rig.lidMargins(positive: positive,across: 0,pose: smile))
            XCTAssertGreaterThan(lids.y+rig.lowerOpening,0.001)
        }
    }

    func testMouthSurfacesRemainBoundedAtBothLimits() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 3), linearColor: .one))
        XCTAssertNil(rig.mouthSurface(.face, material: material))
        for region: PortraitAnatomy.Region in [.upperTeeth, .lowerTeeth, .tongue] {
            let patch = try XCTUnwrap(rig.mouthSurface(region, material: material))
            XCTAssertLessThan(patch.vertices.count, 1024)
            for jaw: Float in [0, 1] {
                let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: jaw), tongue: 1))
                let v = try patch.vertices.map { try XCTUnwrap(rig.deform($0, region: region, pose: pose)) }
                XCTAssertNotNil(SceneMesh(vertices: v, indices: patch.indices, materials: patch.materials,
                                          submeshes: patch.submeshes, trianglePolicy: .fineDetail))
                if jaw == 0 { XCTAssertEqual(v, patch.vertices) }
            }
        }
    }

    func testInvalidCalibrationAndSamplesFailBeforeRecovery() throws {
        let base = try expression()
        XCTAssertNil(PortraitExpression(sample: base, focusMetres: .nan))
        XCTAssertNil(PortraitExpression(sample: base, pupil: .infinity))
        XCTAssertNil(PortraitExpression(sample: base, unilateralClosure: [-0.01, 1]))
        XCTAssertNil(PortraitAnatomy(negativeEye: rig.positiveEye, positiveEye: rig.negativeEye,
            globeRadius: 0.012, irisRadius: 0.005, lidHalfWidth: 0.012, upperOpening: 0.004,
            lowerOpening: 0.004, mouth: rig.mouth, mouthHalfWidth: 0.021))
        XCTAssertNil(PortraitAnatomy(negativeEye: [9.96,0,0], positiveEye: [10.02,0,0],
            globeRadius: 0.012, irisRadius: 0.005, lidHalfWidth: 0.012,
            upperOpening: 0.005, lowerOpening: 0.004, mouth: [9.99,-0.06,0], mouthHalfWidth: 0.021))
        XCTAssertNil(PortraitAnatomy(negativeEye: [-0.03,-9.99,0], positiveEye: [0.03,-9.99,0],
            globeRadius: 0.012, irisRadius: 0.005, lidHalfWidth: 0.012,
            upperOpening: 0.005, lowerOpening: 0.004, mouth: [0,-10.05,0], mouthHalfWidth: 0.021))
        XCTAssertNil(rig.lidMargins(positive: false, across: .infinity, pose: .neutral))
        XCTAssertNil(rig.fitEye(.init(position: rig.negativeEye, normal: [0, 0, 1]), iris: false))
        XCTAssertNil(rig.deform(.init(position: [.nan, 0, 0], normal: [0, 0, 1]), region: .face, pose: .neutral))
        XCTAssertNotNil(PortraitExpression(sample: base))
    }
}

extension PortraitAnatomyTests {
    func testSeparatedLipsSealWithoutSwappingSidesAndReleaseOnSpeech() throws {
        let talking = try XCTUnwrap(PortraitExpression(sample: expression(jaw: 0.7)))
        let pressed = try XCTUnwrap(PortraitExpression(sample: expression(jaw: 0.25), tongue: 1, lipPress: 1))
        let tip = SceneMesh.Vertex(position: rig.mouth - [0,0.004,0.008], normal: [0,1,0])
        XCTAssertEqual(rig.deform(tip, region: .tongue, pose: pressed), tip)
        XCTAssertEqual(pressed.jawOpening,0)
        for side: Float in [-1,1] {
            let lip = SceneMesh.Vertex(position: rig.mouth + [0,0.0017*side,0.002], normal: [0,-side,0])
            let closed = try XCTUnwrap(rig.deform(lip, region: .face, pose: .neutral))
            XCTAssertEqual(closed.position.y,rig.mouth.y,accuracy: 0.00001)
            let sealed = try XCTUnwrap(rig.deform(lip, region: .face, pose: pressed))
            XCTAssertEqual(sealed.position.y,rig.mouth.y,accuracy: 0.00001)
            let open = try XCTUnwrap(rig.deform(lip, region: .face, pose: talking))
            XCTAssertGreaterThan(side*(open.position.y-rig.mouth.y),0.001)
        }
    }

    func testLowerTearLineFitsAConcaveArcAtBothEyes() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        let fit = try XCTUnwrap(rig.fittingTearLine(heightMetres: 0.00028, radiusMetres: 0.00036))
        let surface = try XCTUnwrap(fit.lidSurface(material: material))
        for eye in [fit.negativeEye, fit.positiveEye] {
            let ring = surface.vertices.filter {
                $0.uv.x == 0.5 && $0.uv.y >= 0.5 && fit.eye(for: $0.position.x) == eye
            }
            XCTAssertEqual(ring.count, 8)
            let mm = ring.map { ($0.position - eye)*1000 }
            let chord = mm[2] - mm[6]
            XCTAssertEqual(chord.y, 0.28, accuracy: 0.002)
            let mid = (mm[2] + mm[6])*0.5
            XCTAssertLessThan(mm[0].z, mid.z)
            // Recover the centre from the sagitta, independently of the fit.
            let sag = simd_distance(mm[0], mid)
            let radius = (simd_length_squared(chord)*0.25 + sag*sag)/(2*sag)
            XCTAssertEqual(radius, 0.36, accuracy: 0.01)
            let center = mm[0] + (mid-mm[0])*(radius/sag)
            for index in [6, 7, 0, 1, 2] {
                XCTAssertEqual(simd_distance(mm[index],center), radius, accuracy: 0.002)
            }
        }
    }

    func testTearLineRejectsPartialOrInvalidFitsAndRestoresTheOriginalProfile() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        let row = Array(repeating: SIMD3<Float>(repeating: 0.0005), count: 9)
        let base = try XCTUnwrap(rig.fittingLids(negative: row, positive: row, medialFoldHeight: 0.001))
        let fit = try XCTUnwrap(base.fittingTearLine(heightMetres: 0.00028, radiusMetres: 0.00036))
        for bad: Float in [-1, 0, 0.000239, 0.000361, .infinity, .nan] {
            XCTAssertNil(fit.fittingTearLine(heightMetres: bad, radiusMetres: 0.00036))
        }
        for bad: Float in [-1, 0, 0.000299, 0.000651, .infinity, .nan] {
            XCTAssertNil(fit.fittingTearLine(heightMetres: 0.00028, radiusMetres: bad))
        }
        let reset = try XCTUnwrap(fit.fittingTearLine(heightMetres: 0, radiusMetres: 0))
        XCTAssertEqual(reset, base)
        let original = try XCTUnwrap(base.lidSurface(material: material))
        XCTAssertEqual(try XCTUnwrap(reset.lidSurface(material: material)).vertices, original.vertices)
        let mesh = try XCTUnwrap(fit.lidSurface(material: material))
        XCTAssertEqual(mesh.indices, original.indices)
        XCTAssertNotEqual(mesh.vertices, original.vertices)
        for (old, new) in zip(original.vertices, mesh.vertices) {
            XCTAssertEqual(old.uv, new.uv)
            if old.uv.y < 0.5 || abs(2*old.uv.x-1) > 0.71 { XCTAssertEqual(old, new) }
        }
    }

    func testTearLineSurroundsTheLowerLashAnchorAtBothFitLimits() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        for height: Float in [0.00024, 0.00036] {
            for radius: Float in [0.00030, 0.00065] {
                let fit = try XCTUnwrap(rig.fittingTearLine(heightMetres: height, radiusMetres: radius))
                let mesh = try XCTUnwrap(fit.lidSurface(material: material))
                for eye in [fit.negativeEye, fit.positiveEye] {
                    let ring = mesh.vertices.filter {
                        fit.eye(for: $0.position.x) == eye && $0.uv.x == 0.5 && $0.uv.y >= 0.5
                    }
                    let source = eye + [0,-0.004,0.013]
                    let edges = try [false,true].map { side in
                        try XCTUnwrap(fit.fitLash(root: source, station: 0, positiveEdge: side))
                    }
                    XCTAssertTrue(edges.allSatisfy { $0.uv.x >= 0.5 })
                    let root = (edges[0].position+edges[1].position)*0.5
                    var depths = [Float]()
                    for j in ring.indices {
                        let a = ring[j].position, b = ring[(j+1)%ring.count].position
                        if (a.y > root.y) != (b.y > root.y) {
                            depths.append(a.z + (b.z-a.z)*((root.y-a.y)/(b.y-a.y)))
                        }
                    }
                    XCTAssertEqual(depths.count, 2)
                    XCTAssertGreaterThan(try XCTUnwrap(depths.max()), root.z)
                    XCTAssertLessThan(try XCTUnwrap(depths.min()), root.z)
                }
            }
        }
    }

    func testTearLineNormalsFaceEveryAdjacentTriangleThroughTheCornerBlend() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        for height: Float in [0.00024, 0.00036] {
            for radius: Float in [0.00030, 0.00065] {
                let fit = try XCTUnwrap(rig.fittingTearLine(heightMetres: height, radiusMetres: radius))
                let mesh = try XCTUnwrap(fit.lidSurface(material: material))
                for blink: Float in [0, 0.65, 0.85] {
                    let pose = try XCTUnwrap(PortraitExpression(sample: expression(blink: blink)))
                    let v = try mesh.vertices.map { try XCTUnwrap(fit.deform($0, region: .lidMargin, pose: pose)) }
                    var alignment: Float = 1
                    for i in stride(from: 0, to: mesh.indices.count, by: 3) {
                        let a = v[Int(mesh.indices[i])], b = v[Int(mesh.indices[i+1])], c = v[Int(mesh.indices[i+2])]
                        // End caps share the rim normals and face along X.
                        if a.uv.y < 0.5 || (a.uv.x == b.uv.x && a.uv.x == c.uv.x) { continue }
                        let face = simd_normalize(simd_cross(b.position-a.position,c.position-a.position))
                        alignment = min(alignment, simd_dot(a.normal,face), simd_dot(b.normal,face), simd_dot(c.normal,face))
                    }
                    XCTAssertGreaterThan(alignment, 0)
                }
            }
        }
    }

    func testTearLineStaysClosedAndOrientedDuringInterruptedBlinks() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        let row = Array(repeating: SIMD3<Float>.zero, count: 9)
        let base = try XCTUnwrap(rig.fittingLids(negative: row, positive: row, medialFoldHeight: 0.0025))
        for height: Float in [0.00024, 0.00036] {
            for radius: Float in [0.00030, 0.00065] {
                let fit = try XCTUnwrap(base.fittingTearLine(heightMetres: height, radiusMetres: radius))
                let mesh = try XCTUnwrap(fit.lidSurface(material: material))
                let count = mesh.vertices.count/4
                for blink: Float in [0, 0.72, 0.3, 0.94, 1, 0.5, 0] {
                    let sample = try expression(gaze: [-0.62, 0.7], blink: blink, smile: 0.7)
                    let pose = try XCTUnwrap(PortraitExpression(sample: sample, unilateralClosure: [0, 0.24]))
                    let vertices = try mesh.vertices.map { try XCTUnwrap(fit.deform($0, region: .lidMargin, pose: pose)) }
                    XCTAssertNotNil(SceneMesh(vertices: vertices, indices: mesh.indices, materials: mesh.materials,
                                              submeshes: mesh.submeshes, trianglePolicy: .fineDetail))
                    for eye in [0, 2] {
                        for i in stride(from: 0, to: count, by: 8) {
                            let start = (eye+1)*count+i
                            let upper = vertices[start-count+6], lower = vertices[start+2]
                            if blink == 1 || i == 0 || i == count-8 {
                                XCTAssertLessThan(simd_distance(upper.position,lower.position), 0.00001)
                            }
                            // The front of each section must stay ahead of the
                            // back at matching heights, including the transition.
                            for j in [0,1,7] {
                                let back = start + (12-j)%8
                                XCTAssertGreaterThan(vertices[start+j].position.z, vertices[back].position.z)
                            }
                        }
                    }
                }
            }
        }
    }

    func testMedialFoldStaysInsideTheLidAndWithdrawsAtClosure() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        let plain = Array(repeating: SIMD3<Float>.zero,count: 9)
        let mesh = try XCTUnwrap(rig.lidSurface(material: material))
        for bad: Float in [-0.0001,.nan,.infinity,0.00251] {
            XCTAssertNil(rig.fittingLids(negative: plain,positive: plain,medialFoldHeight: bad))
        }
        let base = try XCTUnwrap(rig.fittingLids(negative: plain,positive: plain))
        XCTAssertEqual(try XCTUnwrap(base.lidSurface(material: material)).vertices,mesh.vertices)
        let fit = try XCTUnwrap(rig.fittingLids(negative: plain,positive: plain,medialFoldHeight: 0.0025))
        let detailed = try XCTUnwrap(fit.lidSurface(material: material))
        XCTAssertLessThanOrEqual(detailed.indices.count,4096*3)
        for blink: Float in [0,0.45,0.98,1,0.2] {
            let pose = try XCTUnwrap(PortraitExpression(sample: expression(blink: blink)))
            let count = detailed.vertices.count/4
            for eye in [0,2] {
                var lift: Float = 0
                for index in stride(from: 0,to: count,by: 8) {
                    let lower = detailed.vertices[(eye+1)*count+index+2]
                    let upper = detailed.vertices[eye*count+index+6]
                    let plainY = try XCTUnwrap(base.deform(lower,region: .lidMargin,pose: pose)).position.y
                    let raised = try XCTUnwrap(fit.deform(lower,region: .lidMargin,pose: pose)).position.y
                    let ceiling = try XCTUnwrap(fit.deform(upper,region: .lidMargin,pose: pose)).position.y
                    XCTAssertLessThanOrEqual(raised,ceiling+1e-6)
                    if lower.uv.x > 0.145 { XCTAssertEqual(raised,plainY) }
                    lift = max(lift,raised-plainY)
                }
                if blink == 1 { XCTAssertEqual(lift,0,accuracy: 1e-6) }
                else { XCTAssertGreaterThan(lift,0.00001) }
            }
        }
    }

    func testFittedRimsAndLashesShareTheSameDepthAndRejectBadProfiles() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        let plain = Array(repeating: SIMD3<Float>.zero,count: 9)
        var relief = Array(repeating: SIMD3<Float>(0.001,0.001,0.0014), count: 9)
        for i in 1...7 { relief[i].y = 0.0005 }
        let fit = try XCTUnwrap(rig.fittingLids(negative: plain,positive: relief))
        XCTAssertNil(rig.fittingLids(negative: [],positive: relief))
        XCTAssertNil(rig.fittingLids(negative: plain,positive: relief+relief))
        for (i,x): (Int,Float) in [(0,0),(4,.nan),(5,-0.0001),(4,0.0031),(4,0.0029),(8,0)] {
            var invalid = relief
            invalid[i].x = x
            XCTAssertNil(rig.fittingLids(negative: invalid,positive: plain))
        }
        let strip = try XCTUnwrap(fit.lidSurface(material: material))
        let lashes = try XCTUnwrap(fit.lashSurface(material: material))
        for blink: Float in [0,0.5,1,0.25,0] {
            let pose = try XCTUnwrap(PortraitExpression(sample: expression(blink: blink)))
            for (mesh,region) in [(strip,PortraitAnatomy.Region.lidMargin),(lashes,.eyelashes)] {
                var checked = 0
                for v in mesh.vertices where abs(abs(v.position.x)-0.031) < 0.003 {
                    let a = try XCTUnwrap(rig.deform(v,region: region,pose: pose))
                    let b = try XCTUnwrap(fit.deform(v,region: region,pose: pose))
                    let upper = region == .lidMargin ? v.uv.y < 0.5 : v.uv.x < 0.5
                    let start: Float = upper ? 0.001 : 0.0005
                    let expected = v.position.x < 0 ? 0 : start*(1-blink)+0.0014*blink
                    XCTAssertEqual(b.position.z-a.position.z,expected,accuracy: 1e-6)
                    checked += 1
                }
                XCTAssertGreaterThan(checked,100)
            }
        }
    }

    func testMeasuredStationsCoverTheWholeStripEvenOnWideOpenings() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        let wide = try XCTUnwrap(PortraitAnatomy(negativeEye: rig.negativeEye,positiveEye: rig.positiveEye,
            globeRadius: rig.globeRadius,irisRadius: rig.irisRadius,lidHalfWidth: rig.globeRadius*1.12,
            upperOpening: rig.upperOpening,lowerOpening: rig.lowerOpening,
            mouth: rig.mouth,mouthHalfWidth: rig.mouthHalfWidth))
        let flat = Array(repeating: SIMD3<Float>.zero,count: 9)
        var row = flat
        row[7].x = 0.0015
        let raised = try XCTUnwrap(wide.fittingLids(negative: flat,positive: row))
        func station(_ fit: PortraitAnatomy) throws -> SIMD3<Float> {
            let mesh = try XCTUnwrap(fit.lidSurface(material: material))
            return try XCTUnwrap(mesh.vertices.first { $0.position.x > 0 && $0.uv == [0.875,0] }).position
        }
        let base = try station(wide)
        XCTAssertEqual(try station(raised).z-base.z,0.0015,accuracy: 1e-6)
        let a = try XCTUnwrap(wide.fitLash(root: base,station: 0,positiveEdge: true))
        let b = try XCTUnwrap(raised.fitLash(root: base,station: 0,positiveEdge: true))
        XCTAssertEqual(b.position.z-a.position.z,0.0015,accuracy: 1e-6)
    }

    func testLashSelectionUsesTheClosestAdmissibleProfileInDepthAndHeight() throws {
        let small = try XCTUnwrap(PortraitAnatomy(negativeEye: rig.negativeEye,positiveEye: rig.positiveEye,
            globeRadius: rig.globeRadius,irisRadius: rig.irisRadius,lidHalfWidth: rig.lidHalfWidth,
            upperOpening: 0.001,lowerOpening: 0.001,mouth: rig.mouth,mouthHalfWidth: rig.mouthHalfWidth))
        let flat = Array(repeating: SIMD3<Float>.zero,count: 9)
        var row = flat
        row[3].x = 0.0015
        row[4].x = 0.003
        row[5].x = 0.0015
        let fit = try XCTUnwrap(small.fittingLids(negative: flat,positive: row))
        let reference = try XCTUnwrap(small.fitLash(root: rig.positiveEye+[0,-0.001,0.013],station: 0,positiveEdge: true))
        for dz: Float in [0,-0.0015] {
            let root = SIMD3<Float>(rig.positiveEye.x,rig.positiveEye.y+0.00005,reference.position.z+dz)
            let fitted = try XCTUnwrap(fit.fitLash(root: root,station: 0,positiveEdge: true))
            XCTAssertEqual(fitted,reference)
        }
        let high = try XCTUnwrap(fit.fitLash(root: rig.positiveEye+[0,-0.00005,0.016],station: 0,positiveEdge: true))
        XCTAssertLessThan(high.uv.x,0.5)
    }

    func testFittingAuthoredLashesRejectsDetachedRootsAndReusesTheLidChart() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        let mesh = try XCTUnwrap(rig.lashSurface(material: material))
        let pose = try XCTUnwrap(PortraitExpression(sample: expression(gaze: [0,0.8],blink: 0.74)))
        for start in stride(from: 0,to: mesh.vertices.count,by: 10) {
            let root = (mesh.vertices[start].position + mesh.vertices[start+1].position)*0.5
            XCTAssertNil(rig.fitLash(root: root+[0,0,0.009],station: 0,positiveEdge: true))
            XCTAssertNil(rig.fitLash(root: root+[0,0.02,0],station: 0,positiveEdge: true))
            XCTAssertNil(rig.fitLash(root: root,station: .nan,positiveEdge: true))
            for step in 0..<10 {
                let point = try XCTUnwrap(rig.fitLash(root: root,station: Float(step/2)/4,positiveEdge: step%2 != 0))
                let a = try XCTUnwrap(rig.deform(point,region: .eyelashes,pose: pose))
                let b = try XCTUnwrap(rig.deform(mesh.vertices[start+step],region: .eyelashes,pose: pose))
                XCTAssertLessThan(simd_distance(a.position,b.position),0.00001)
            }
        }
    }

    func testLashRowsFollowBothMarginsThroughInterruption() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 3), linearColor: .one))
        XCTAssertNil(rig.lashSurface(material: material, upperPairs: 57))
        XCTAssertNil(rig.lashSurface(material: material, lowerPairs: 0))
        let lashes = try XCTUnwrap(rig.lashSurface(material: material, upperPairs: 56, lowerPairs: 30))
        XCTAssertEqual(lashes.vertices.count,3440)
        for blink: Float in [0, 0.63, 1, 0.32, 0] {
            let pose = try XCTUnwrap(PortraitExpression(sample: expression(gaze: [-0.7,0.81], blink: blink, smile: 1)))
            let posed = try lashes.vertices.map { try XCTUnwrap(rig.deform($0, region: .eyelashes, pose: pose)) }
            XCTAssertNotNil(SceneMesh(vertices: posed, indices: lashes.indices, materials: lashes.materials,
                                       submeshes: lashes.submeshes, trianglePolicy: .fineDetail))
            for root in stride(from: 0, to: posed.count, by: 10) {
                let point = posed[root]
                let top = point.uv.x < 0.5
                let eye = rig.eye(for: point.position.x)
                let u = (point.uv.x - (top ? 0 : 0.5))*2*1.66 - 0.79
                let margins = try XCTUnwrap(rig.lidMargins(positive: eye.x > 0, across: u, pose: pose))
                let y = top ? margins.x + 0.00021 : margins.y - 0.00021
                XCTAssertEqual(point.position.y-eye.y,y,accuracy: 0.00001)
            }
        }
    }
}

extension PortraitAnatomyTests {
    private typealias Point = SIMD3<Float>
    private struct Triangle {
        let a, b, c: Point
        var low: Point { simd_min(a,simd_min(b,c)) }
        var high: Point { simd_max(a,simd_max(b,c)) }

        func pierces(_ p: Point, _ q: Point) -> Bool {
            let direction = q-p, e = b-a, f = c-a
            let h = simd_cross(direction,f)
            let d = simd_dot(e,h)
            if abs(d) < 1e-10 { return false }
            let s = p-a
            let u = simd_dot(s,h)/d
            let v = simd_dot(direction,simd_cross(s,e))/d
            let t = simd_dot(f,simd_cross(s,e))/d
            return u >= 0 && v >= 0 && u+v <= 1 && t > 0 && t < 1
        }

        func cuts(_ other: Triangle) -> Bool {
            pierces(other.a,other.b) || pierces(other.b,other.c) || pierces(other.c,other.a)
        }
    }

    private func intersect(_ lhs: [Triangle], _ rhs: [Triangle]) -> Bool {
        // All points are in millimetres. Only compare triangles that
        // share an X slice and overlap along both other axes.
        var slices = [Int: [(Triangle,Point,Point)]]()
        for b in rhs {
            let low = b.low, high = b.high
            for i in Int(floor(low.x))...Int(floor(high.x)) {
                slices[i,default: []].append((b,low,high))
            }
        }
        for a in lhs {
            let lo = a.low, hi = a.high
            for i in Int(floor(lo.x))...Int(floor(hi.x)) {
                guard let list = slices[i] else { continue }
                for (b,minimum,maximum) in list {
                    guard lo.z <= maximum.z, hi.z >= minimum.z, lo.y <= maximum.y, hi.y >= minimum.y,
                          lo.x <= maximum.x, hi.x >= minimum.x else { continue }
                    if a.cuts(b) || b.cuts(a) { return true }
                }
            }
        }
        return false
    }

    private func mouthRig(halfWidth: Float) throws -> PortraitAnatomy {
        try XCTUnwrap(PortraitAnatomy(negativeEye: rig.negativeEye, positiveEye: rig.positiveEye,
            globeRadius: rig.globeRadius, irisRadius: rig.irisRadius, lidHalfWidth: rig.lidHalfWidth,
            upperOpening: rig.upperOpening, lowerOpening: rig.lowerOpening,
            mouth: rig.mouth, mouthHalfWidth: halfWidth))
    }

    func testCrownShouldersApproachWithoutSharingTheBitingEdge() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        for width: Float in [0.012, 0.022, 0.038] {
            let anatomy = try mouthRig(halfWidth: width)
            for part in [PortraitAnatomy.Region.upperTeeth, .lowerTeeth] {
                let mesh = try XCTUnwrap(anatomy.mouthSurface(part, material: material))
                XCTAssertLessThan(mesh.vertices.count, 1024)
                // Measure the actual projected edges on either side of each
                // contact. Two separated tips must narrow to a shoulder,
                // then diverge again as they approach the gum.
                let enamel = mesh.vertices.filter { (0.5..<0.75).contains($0.uv.y) }
                let count = enamel.count / 8
                XCTAssertGreaterThan(count, 0)
                XCTAssertEqual(count*8, enamel.count)
                let fronts = [3,2,1,0,4,5,6,7].map { i in
                    enamel[(i*count)..<((i+1)*count)]
                }
                for (left, right) in zip(fronts,fronts.dropFirst()) {
                    let a = left.filter { $0.uv.x == 1 }
                    let b = right.filter { $0.uv.x == 0 }
                    let gaps = zip(a,b).map { ($1.position.x-$0.position.x) / width }
                    XCTAssertGreaterThanOrEqual(gaps.count, 6)
                    let minimum = try XCTUnwrap(gaps.min())
                    XCTAssertGreaterThan(minimum, 0)
                    XCTAssertLessThan(minimum, 0.001)
                    XCTAssertGreaterThan(try XCTUnwrap(gaps.first), minimum+0.004)
                    XCTAssertGreaterThan(try XCTUnwrap(gaps.last), minimum+0.004)
                }
            }
        }
    }

    func testRaisedCavityCornersStayBehindASlopedCheekWithoutSetback() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        for width: Float in [0.012,0.022,0.038] {
            let fit = try mouthRig(halfWidth: width)
            let mesh = try XCTUnwrap(fit.mouthSurface(.upperTeeth, material: material))
            // Synthetic cheek planes return 1 mm for every 2 mm of lateral
            // travel. Include the fixed allowance for smile and hinge motion.
            let wall = mesh.vertices.filter { $0.uv.y < 0.25 }
            let clearance = wall.map { vertex -> Float in
                let p = vertex.position - fit.mouth
                let depth = 0.005 * (width/0.022) + 0.5 * max(0,abs(p.x)-0.0078)
                return -depth - p.z
            }
            XCTAssertGreaterThan(try XCTUnwrap(clearance.min()),0.00025)
        }
    }

    func testCavityExtendsBehindBothCornersOfARecessedSmile() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        for width: Float in [0.012,0.022,0.038] {
            let fit = try mouthRig(halfWidth: width)
            let measured = (min(0.003,0.22*width), min(0.002,0.16*width))
            for (front,side) in [(0,0), measured, (0.22*width,0.16*width)] {
                let mesh = try XCTUnwrap(fit.mouthSurface(.upperTeeth, material: material,
                    insetMetres: front, additionalSideInsetMetres: side))
                try checkBacking(of: fit, mesh: mesh)
            }
        }
    }

    private func checkBacking(of fit: PortraitAnatomy, mesh: SceneMesh) throws {
        let width = fit.mouthHalfWidth
        let scale = width/0.022
        for sign: Float in [-1,1] {
            let corner = SceneMesh.Vertex(position: fit.mouth + [sign*0.95*width,-0.0014,-0.008*scale],
                                          normal: [0,-1,0])
            for bias: Float in [0,sign] {
                let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: 0.48, smile: 1),
                                                            asymmetry: bias))
                let posed = try XCTUnwrap(fit.deform(corner,region: .face,pose: pose)).position
                for lateral: Float in [0,-0.10*sign] {
                    let camera = fit.mouth + SIMD3<Float>(lateral,0,0.35)
                    let end = camera + 1.6*(posed-camera)
                    let hitsWall = stride(from: 0, to: mesh.indices.count, by: 3).contains { i in
                        let a = mesh.vertices[Int(mesh.indices[i])]
                        guard a.uv.y < 0.25 else { return false }
                        let wall = Triangle(a: a.position, b: mesh.vertices[Int(mesh.indices[i+1])].position,
                                            c: mesh.vertices[Int(mesh.indices[i+2])].position)
                        return wall.pierces(camera,end)
                    }
                    XCTAssertTrue(hitsWall, "\(width), \(sign), \(bias), \(lateral)")
                }
            }
        }
    }

    func testSmilingUpperRimRelaxesInOrderThroughAPartialPress() throws {
        let fit = try mouthRig(halfWidth: 0.025)
        let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: 1, smile: 1), lipPress: 0.6))
        for x: Float in [0.2,0.36,0.45] {
            var previous = -Float.infinity
            for row in 0...30 {
                let y = 0.0001*Float(row) - 0.0015*x*x
                let point = fit.mouth + SIMD3<Float>(x*fit.mouthHalfWidth, y, 0.001)
                let v = SceneMesh.Vertex(position: point,normal: [0,-1,0])
                let current = try XCTUnwrap(fit.deform(v,region: .face,pose: pose)).position.y
                XCTAssertGreaterThanOrEqual(current,previous, "\(x), \(row)")
                previous = current
            }
        }
    }

    func testTensionKeepsTheUpperRimJoinedAcrossSmallNormalDifferences() throws {
        let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: 1)))
        for height: Float in [0.0008, 0.0013, 0.002] {
            let positions = try [Float(0.59),0.62].map { q in
                let v = SceneMesh.Vertex(position: rig.mouth + [0,height,0.001],normal: [0,-q,sqrt(1-q*q)])
                return try XCTUnwrap(rig.deform(v,region: .face,pose: pose)).position
            }
            XCTAssertEqual(positions[0],positions[1])
        }
    }

    func testClosureDoesNotFlattenTheLiningBehindTheMouthCorner() throws {
        let x: Float = 0.90
        let seam = rig.mouth + SIMD3<Float>(x*rig.mouthHalfWidth, -0.0015*x*x, 0)
        for side: Float in [-1,1] {
            let p = seam + SIMD3<Float>(0, side*0.00078, -0.014)
            let inner = SceneMesh.Vertex(position: p, normal: [0,-side,0])
            let rim = SceneMesh.Vertex(position: p + [0,0,0.011], normal: inner.normal)
            let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: 0.6), lipPress: 1))
            XCTAssertEqual(try XCTUnwrap(rig.deform(inner,region: .face,pose: pose)).position, p)
            XCTAssertEqual(try XCTUnwrap(rig.deform(rim,region: .face,pose: pose)).position.y,
                           seam.y, accuracy: 1e-6)
        }
    }

    func testInnerLipTensionPreservesClosedContactAndOuterLip() throws {
        func rim(_ height: Float, _ jaw: Float, z: Float = 0.001, press: Float = 0) throws -> Float {
            let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: jaw), lipPress: press))
            let vertex = SceneMesh.Vertex(position: rig.mouth + [0,height,z], normal: [0,-1,0])
            return try XCTUnwrap(rig.deform(vertex,region:.face,pose:pose)).position.y - rig.mouth.y
        }
        let low: Float = 0.00064, high: Float = 0.00115
        for y in [low, high] {
            XCTAssertEqual(try rim(y, 0), 0, accuracy: 1e-6)
            XCTAssertEqual(try rim(y, 1, z: 0.006), y, accuracy: 1e-6)
        }
        // Interrupting an open vowel with pressure must not pull one
        // row of the wet edge through the next.
        for press: Float in [0.1, 0.3, 0.6, 0.82] {
            XCTAssertLessThanOrEqual(try rim(0.0001,1,press: press), try rim(low,1,press: press))
        }
        for opening: Float in [0.45, 0.72, 1] {
            let residual = try rim(high,opening) - rim(low,opening)
            XCTAssertGreaterThan(residual, 0)
            XCTAssertLessThan(residual, 0.00021)
        }
    }

    func testRecessCannotPlaceTheRearWallOutsideTheBindVolume() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        let shift = SIMD3<Float>(0,0,-9.953)
        let anatomy = try XCTUnwrap(PortraitAnatomy(negativeEye: rig.negativeEye + shift,
            positiveEye: rig.positiveEye + shift, globeRadius: rig.globeRadius, irisRadius: rig.irisRadius,
            lidHalfWidth: rig.lidHalfWidth, upperOpening: rig.upperOpening, lowerOpening: rig.lowerOpening,
            mouth: rig.mouth + shift, mouthHalfWidth: rig.mouthHalfWidth))
        let invalid = anatomy.mouthSurface(.upperTeeth, material: material,
                                           insetMetres: 0.003, additionalSideInsetMetres: 0)
        XCTAssertTrue(invalid == nil)
        let original = try XCTUnwrap(anatomy.mouthSurface(.upperTeeth, material: material))
        XCTAssertTrue(original.vertices.allSatisfy {
            anatomy.deform($0, region: .upperTeeth, pose: .neutral) != nil
        })
    }

    func testOralFitKeepsTheSeamFixedAndRejectsUnsupportedRecess() throws {
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
        for region in [PortraitAnatomy.Region.upperTeeth, .lowerTeeth, .tongue] {
            func make(_ front: Float, _ side: Float) -> SceneMesh? {
                rig.mouthSurface(region, material: material, insetMetres: front, additionalSideInsetMetres: side)
            }
            XCTAssertNil(make(-0.001,0))
            XCTAssertNil(make(0,-0.001))
            XCTAssertNil(make(.nan,0))
            XCTAssertNil(make(0,.infinity))
            XCTAssertNil(make(0.005,0))
            XCTAssertNil(make(0,0.004))
            let standard = try XCTUnwrap(rig.mouthSurface(region, material: material))
            XCTAssertEqual(try XCTUnwrap(make(0,0)).vertices, standard.vertices)
            let fitted = try XCTUnwrap(make(0.003,0.002))
            XCTAssertEqual(fitted.indices, standard.indices)
            XCTAssertEqual(fitted.vertices.count, standard.vertices.count)
            for (a,b) in zip(fitted.vertices,standard.vertices) {
                let x = (a.position.x-rig.mouth.x)/rig.mouthHalfWidth
                XCTAssertEqual(a.position.x,b.position.x)
                XCTAssertEqual(a.position.y,b.position.y)
                XCTAssertEqual(b.position.z-a.position.z,0.003+0.002*x*x,accuracy: 1e-6)
                XCTAssertEqual(a.uv,b.uv)
                XCTAssertEqual(simd_length(a.normal),1,accuracy: 1e-5)
            }
        }
    }

    func testDentalArchesClearTheMidlineAndTongueThroughSpeech() throws {
        let mat = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        for width: Float in [0.012, 0.022, 0.038] {
            let fit = try mouthRig(halfWidth: width)
            for (inset,side): (Float,Float) in [(0,0), (0.22*width,0.16*width)] {
                try checkDentalClearance(fit, material: mat, inset: inset, side: side)
            }
        }
    }

    private func checkDentalClearance(_ fit: PortraitAnatomy, material: SceneMesh.Material,
                                      inset: Float, side: Float) throws {
        func mesh(_ region: PortraitAnatomy.Region) throws -> SceneMesh {
            try XCTUnwrap(fit.mouthSurface(region, material: material, insetMetres: inset,
                                          additionalSideInsetMetres: side))
        }
        let upper = try mesh(.upperTeeth), lower = try mesh(.lowerTeeth), tongue = try mesh(.tongue)
        let width = fit.mouthHalfWidth
        // Each half of the dental arch owns four crowns. The inner
        // incisors must remain on their own side, including at the gums.
        for mesh in [upper,lower] {
            let crowns = mesh.vertices.filter { (0.5..<0.75).contains($0.uv.y) }
            XCTAssertFalse(crowns.isEmpty)
            let half = crowns.count/2
            XCTAssertLessThan(try XCTUnwrap(crowns.prefix(half).map { $0.position.x }.max()),fit.mouth.x)
            XCTAssertGreaterThan(try XCTUnwrap(crowns.suffix(half).map { $0.position.x }.min()),fit.mouth.x)
        }
        func triangles(_ part: SceneMesh, _ region: PortraitAnatomy.Region, _ pose: PortraitExpression) throws
            -> (surface: [Triangle], crowns: [Triangle]) {
            let points = try part.vertices.map { vertex in
                try XCTUnwrap(fit.deform(vertex, region: region, pose: pose)).position*1000
            }
            var surface = [Triangle](), crowns = [Triangle]()
            for i in stride(from: 0, to: part.indices.count, by: 3) {
                let k = Int(part.indices[i])
                let t = Triangle(a: points[k], b: points[Int(part.indices[i+1])], c: points[Int(part.indices[i+2])])
                surface.append(t)
                if (0.5..<0.75).contains(part.vertices[k].uv.y) { crowns.append(t) }
            }
            return (surface,crowns)
        }
        let fixed = try triangles(upper, .upperTeeth, .neutral)
        for (opening,reach): (Float,Float) in [(0,0),(0.25,1),(0.5,0.5),(0.88,0.38),(1,0),(1,1)] {
            let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: opening),tongue: reach))
            let jaw = try triangles(lower, .lowerTeeth, pose)
            let surface = try triangles(tongue, .tongue, pose).surface
            XCTAssertFalse(intersect(fixed.crowns,jaw.crowns), "arches at \(width), \(opening)")
            XCTAssertFalse(intersect(surface,fixed.surface), "upper at \(width), \(opening)")
            XCTAssertFalse(intersect(surface,jaw.surface), "lower at \(width), \(opening)")
        }
    }

    // Check the triangles between stations, including the volume swept by
    // each taper. Coincident lid roots alone don't exclude interlocked tips.
    func testUpperAndLowerLashesDoNotInterlockAtClosure() throws {
        let mat = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        let shut = try XCTUnwrap(PortraitExpression(sample: expression(blink: 1)))
        for (a,b) in [(42,23),(56,30)] {
            let mesh = try XCTUnwrap(rig.lashSurface(material: mat, upperPairs: a, lowerPairs: b))
            let points = try mesh.vertices.map { v in
                try XCTUnwrap(rig.deform(v,region: .eyelashes,pose: shut)).position*1000
            }
            var lower = [Triangle](), upper = [Triangle]()
            for i in stride(from: 0, to: mesh.indices.count, by: 3) {
                let k = Int(mesh.indices[i])
                let face = Triangle(a: points[k], b: points[Int(mesh.indices[i+1])], c: points[Int(mesh.indices[i+2])])
                if mesh.vertices[k].uv.x < 0.5 { upper.append(face) } else { lower.append(face) }
            }
            XCTAssertFalse(intersect(upper,lower))
        }
    }
}
