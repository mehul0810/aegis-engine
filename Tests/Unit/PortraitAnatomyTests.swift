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
                    if !any(lo .> maximum) && !any(hi .< minimum) && (a.cuts(b) || b.cuts(a)) {
                        return true
                    }
                }
            }
        }
        return false
    }

    func testDentalArchesClearTheMidlineAndTongueThroughSpeech() throws {
        let mat = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1),linearColor: .one))
        for width: Float in [0.012, 0.022, 0.038] {
            let fit = try XCTUnwrap(PortraitAnatomy(negativeEye: rig.negativeEye, positiveEye: rig.positiveEye,
                globeRadius: rig.globeRadius, irisRadius: rig.irisRadius, lidHalfWidth: rig.lidHalfWidth,
                upperOpening: rig.upperOpening, lowerOpening: rig.lowerOpening,
                mouth: rig.mouth, mouthHalfWidth: width))
            let upper = try XCTUnwrap(fit.mouthSurface(.upperTeeth,material: mat))
            let lower = try XCTUnwrap(fit.mouthSurface(.lowerTeeth,material: mat))
            let tongue = try XCTUnwrap(fit.mouthSurface(.tongue,material: mat))
            // Each half of the dental arch owns four crowns. The inner
            // incisors must remain on their own side, including at the gums.
            for mesh in [upper,lower] {
                let crowns = mesh.vertices.filter { (0.5..<0.75).contains($0.uv.y) }
                XCTAssertFalse(crowns.isEmpty)
                let half = crowns.count/2
                XCTAssertLessThan(try XCTUnwrap(crowns.prefix(half).map { $0.position.x }.max()),fit.mouth.x)
                XCTAssertGreaterThan(try XCTUnwrap(crowns.suffix(half).map { $0.position.x }.min()),fit.mouth.x)
            }
            for (opening,reach): (Float,Float) in [(0,0),(0.25,1),(0.5,0.5),(1,1)] {
                let pose = try XCTUnwrap(PortraitExpression(sample: expression(jaw: opening),tongue: reach))
                func triangles(_ part: SceneMesh, _ region: PortraitAnatomy.Region) throws -> [Triangle] {
                    let points = try part.vertices.map { vertex in
                        try XCTUnwrap(fit.deform(vertex,region: region,pose: pose)).position*1000
                    }
                    var faces = [Triangle]()
                    for i in stride(from: 0,to: part.indices.count,by: 3) {
                        let k = Int(part.indices[i])
                        if part.vertices[k].uv.y < 0.25 { continue } // cavity backing
                        faces.append(Triangle(a: points[k],b: points[Int(part.indices[i+1])],
                                              c: points[Int(part.indices[i+2])]))
                    }
                    return faces
                }
                let surface = try triangles(tongue,.tongue)
                XCTAssertFalse(try intersect(surface,triangles(upper,.upperTeeth)), "upper at \(width), \(opening)")
                XCTAssertFalse(try intersect(surface,triangles(lower,.lowerTeeth)), "lower at \(width), \(opening)")
            }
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
