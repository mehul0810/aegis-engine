import AegisCore
import simd
import XCTest

final class ArticulationTests: XCTestCase {
    private typealias Shape = FacialPerformance.LipShape
    private typealias Cue = FacialPerformance.Viseme
    private let fit = PortraitAnatomy(
        negativeEye: [-0.031,0,0], positiveEye: [0.031,0,0], globeRadius: 0.012,
        irisRadius: 0.0055, lidHalfWidth: 0.012, upperOpening: 0.004, lowerOpening: 0.004,
        mouth: [0,-0.058,0.026], mouthHalfWidth: 0.021)!

    private func sample(_ cue: Cue) throws -> FacialPerformance.Sample {
        let take = try XCTUnwrap(FacialPerformance(expressions: [.init(tick: 0, smile: 0.23)],
                                                    visemes: [cue], maximumKeys: 2))
        return try XCTUnwrap(take.sample(at: 0))
    }

    func testTimedContactsAreIndependentOfJawAndSmile() throws {
        func pose(_ c: Cue) throws -> PortraitExpression {
            try XCTUnwrap(PortraitExpression(sample: sample(c)))
        }
        let resting = try pose(.init(tick: 0, articulation: .rest))
        let sealed = try pose(.init(tick: 0, articulation: .bilabial))
        XCTAssertEqual(resting.lipPress,0)
        XCTAssertEqual(sealed.lipPress,1)
        XCTAssertEqual(resting.jawOpening,sealed.jawOpening)
        let tuck = try pose(.init(tick: 0, articulation: .labiodental))
        let plain = try pose(.init(tick: 0, jaw: tuck.sample.jaw, round: tuck.sample.round))
        let spread = try pose(.init(tick: 0, jaw: tuck.sample.jaw, round: tuck.sample.round,
                                    lips: Shape(spread: 1, tongue: 1)))
        func place(_ p: SIMD3<Float>, _ pose: PortraitExpression,
                   _ region: PortraitAnatomy.Region = .face) throws -> SIMD3<Float> {
            let v = SceneMesh.Vertex(position: p+fit.mouth, normal: [0,1,0])
            return try XCTUnwrap(fit.deform(v,region: region,pose: pose)).position
        }
        let lip: SIMD3<Float> = [0,-0.001,0.003]
        XCTAssertGreaterThan(try place(lip,plain).z-place(lip,tuck).z,0.0008)
        let upper: SIMD3<Float> = [0,0.006,0.003]
        XCTAssertEqual(try place(upper,plain),try place(upper,tuck))
        for sign: Float in [-1,1] {
            let corner = SIMD3<Float>(fit.mouthHalfWidth*sign,-0.0015,0)
            XCTAssertGreaterThan(try sign*(place(corner,spread).x-place(corner,plain).x),0.001)
        }
        XCTAssertEqual(spread.sample.smile,plain.sample.smile)
        XCTAssertEqual(spread.jawOpening,tuck.jawOpening)
        let tip: SIMD3<Float> = [0,-0.004,-0.013]
        XCTAssertGreaterThan(try place(tip,spread,.tongue).y-place(tip,tuck,.tongue).y,0.001)
        XCTAssertNil(plain.sample.lips)
    }

    func testAnticipationIsMonotoneAndKeepsKeyTimesUnderSeek() throws {
        let track = try XCTUnwrap(FacialPerformance(expressions: [
            .init(tick: 0, smile: 1, brow: -1), .init(tick: 6, blink: 1, brow: 1)
        ], visemes: [
            .init(tick: 0, articulation: .bilabial), .init(tick: 1, articulation: .roundedVowel),
            .init(tick: 5, articulation: .spreadVowel), .init(tick: 6, articulation: .rest)
        ], maximumKeys: 6))
        for rate in [8000,44100,48000,96000,192000] {
            func at(_ frame: Int, _ lead: Int, _ weight: Float = 1) throws -> FacialPerformance.Sample {
                try XCTUnwrap(track.sample(audioFrame: UInt64(frame),sampleRate: rate,
                                           ticksPerSecond: 20,anticipationFrames: lead,articulation: weight))
            }
            let lead = rate*80/1000
            let step = rate/20
            for k in [1,0,6,5,1,6,0] {
                XCTAssertEqual(try at(k*step,lead),track.sample(at: Double(k)))
            }
            var last: Float = -1
            for frame in stride(from: 0, to: step, by: 1+step/200) {
                let x = try at(frame,lead), y = try at(frame,0)
                XCTAssertGreaterThanOrEqual(x.round,last)
                XCTAssertLessThanOrEqual(x.round,0.98)
                XCTAssertEqual(x.jaw,y.jaw)
                XCTAssertEqual(x.blink,y.blink)
                XCTAssertEqual(x.smile,y.smile)
                XCTAssertEqual(x.brow,y.brow)
                XCTAssertEqual(x.lips?.press,y.lips?.press)
                last = x.round
            }
            XCTAssertGreaterThan(try at(step/2,lead).round, try at(step/2,0).round)
            let faded = try at(3*step,lead,0)
            XCTAssertEqual(faded.lips, Shape())
            XCTAssertEqual(faded.jaw,0)
            XCTAssertEqual(faded.smile,try at(3*step,lead).smile)
            for invalid in [-1,lead+1,Int.max] {
                XCTAssertNil(track.sample(audioFrame: 0,sampleRate: rate,ticksPerSecond: 20,anticipationFrames: invalid))
            }
        }
    }

    func testInvalidControlsAndInterruptionDoNotLatchThePreviousMouth() throws {
        for shape in [Shape(press: .nan), Shape(tuck: .infinity), Shape(spread: -0.01), Shape(tongue: 1.1)] {
            let cue = Cue(tick: 1, jaw: 0.35, round: 0, lips: shape)
            XCTAssertNil(FacialPerformance(expressions: [], visemes: [cue], maximumKeys: 1))
        }
        let spoken = try sample(.init(tick: 0,articulation: .labiodental))
        var actor = try XCTUnwrap(PortraitActing(actorID: 1,ticksPerSecond: 60))
        for tick in 0...4 {
            let speaking = tick%2 == 0
            let frame = try XCTUnwrap(actor.advance(tick: UInt64(tick),authored: spoken,
                                                     focusMetres: 1,speaking: speaking,illumination: 1))
            XCTAssertEqual(frame.expression.sample.smile,spoken.smile)
            XCTAssertEqual(frame.expression.sample.lips,speaking ? spoken.lips : nil)
            XCTAssertEqual(frame.expression.tongue,speaking ? 0.14 : 0)
            XCTAssertEqual(frame.expression.jawOpening,speaking ? 0.12 : 0)
        }
        let none = try sample(.init(tick: 0, jaw: 0.3, round: 0.25))
        let raw = try XCTUnwrap(actor.advance(tick: 5,authored: none,focusMetres: 1,
                                               speaking: true,illumination: 1))
        XCTAssertEqual(raw.expression.tongue,0.3*(1.15-0.66*0.25),accuracy: 1e-6)
    }
}

extension ArticulationTests {
    func testMixedCuesUseTheCallerFallbackOnBothSidesOfRawKeys() throws {
        let take = try XCTUnwrap(FacialPerformance(expressions: [], visemes: [
            .init(tick: 0, jaw: 0.04), .init(tick: 6, articulation: .openVowel),
            .init(tick: 12, jaw: 0.8, round: 0.5), .init(tick: 18, jaw: 0.8, round: 0.5),
            .init(tick: 24, articulation: .spreadVowel), .init(tick: 30, jaw: 0.04)
        ], maximumKeys: 6))
        func at(_ frame: Int, direct: Bool) throws -> PortraitExpression {
            let value = try XCTUnwrap(take.sample(audioFrame: UInt64(frame), sampleRate: 48000,
                                                   ticksPerSecond: 60, anticipationFrames: 3200))
            if direct { return try XCTUnwrap(PortraitExpression(sample: value,tongue: 0.17)) }
            var actor = try XCTUnwrap(PortraitActing(actorID: 1,ticksPerSecond: 60))
            return try XCTUnwrap(actor.advance(tick: 0,authored: value,focusMetres: 1,
                                                speaking: true,illumination: 0.4)).expression
        }
        for key in [0,12,18,30] {
            for direct in [false,true] {
                let middle = try at(key*800,direct: direct)
                if direct { XCTAssertEqual(middle.tongue,0.17,accuracy: 0.00001) }
                for j in [-1,1] where key*800+j >= 0 {
                    let next = try at(key*800+j,direct: direct)
                    XCTAssertEqual(next.tongue,middle.tongue,accuracy: 0.00001)
                    XCTAssertEqual(next.jawOpening,middle.jawOpening,accuracy: 0.00001)
                }
            }
        }
    }

    func testFadingAMixedSealCannotIncreaseActorAperture() throws {
        let take = try XCTUnwrap(FacialPerformance(expressions: [], visemes: [
            .init(tick: 0, jaw: 0.04), .init(tick: 2, articulation: .bilabial)
        ], maximumKeys: 2))
        var previous = Float.infinity
        var actor = try XCTUnwrap(PortraitActing(actorID: 1,ticksPerSecond: 60))
        for tick in 0...20 {
            let frame = try XCTUnwrap(take.sample(audioFrame: 800, sampleRate: 48000, ticksPerSecond: 60,
                                                  articulation: 1 - Float(tick)/20))
            let result = try XCTUnwrap(actor.advance(tick: UInt64(tick), authored: frame,
                                                      focusMetres: 1, speaking: true, illumination: 0.5))
            XCTAssertLessThanOrEqual(result.expression.jawOpening, previous)
            previous = result.expression.jawOpening
        }
        XCTAssertEqual(previous,0)
    }

    func testDetailFadeCannotReopenASeal() throws {
        let take = try XCTUnwrap(FacialPerformance(expressions: [], visemes: [
            .init(tick: 0, jaw: 0.8, round: 0.2, lips: Shape(press: 1)),
            .init(tick: 2, articulation: .bilabial), .init(tick: 7, articulation: .openVowel)
        ], maximumKeys: 3))
        for tick in 0...7 {
            var full: Float = 0
            for amount: Float in [1,0.8,0.6,0.5,0.2,0] {
                let value = try XCTUnwrap(take.sample(audioFrame: UInt64(tick*800), sampleRate: 48000,
                                                       ticksPerSecond: 60, articulation: amount))
                let expression = try XCTUnwrap(PortraitExpression(sample: value))
                if amount == 1 { full = expression.jawOpening }
                XCTAssertEqual(expression.jawOpening, full*amount, accuracy: 0.00001)
                if tick <= 2 { XCTAssertEqual(expression.jawOpening,0) }
            }
        }
    }
}

extension ArticulationTests {
    func testLabiodentalTuckClearsTheUpperLipAcrossBothCorners() throws {
        let pose = try XCTUnwrap(PortraitExpression(sample: sample(.init(tick: 0, articulation: .labiodental))))
        for j in -20...20 {
            let x = Float(j)/20
            func height(_ side: Float, _ z: Float) throws -> Float {
                let p = fit.mouth + SIMD3(x*fit.mouthHalfWidth,-0.0015*x*x,z)
                let v = SceneMesh.Vertex(position: p,normal: [0,side,0])
                return try XCTUnwrap(fit.deform(v,region: .face,pose: pose)).position.y
            }
            // The two ribbons overlap in depth, so even their closest
            // endpoints must retain vertical order.
            let bottom = try max(height(1,0),height(1,-0.003))
            let top = try min(height(-1,0),height(-1,-0.003))
            XCTAssertGreaterThanOrEqual(top,bottom,"across \(x)")
        }
    }
}

extension ArticulationTests {
    func testCheeksKeepTheirWindingOnNarrowSmilingFaces() throws {
        let take = try XCTUnwrap(FacialPerformance(expressions: [.init(tick: 0, smile: 1)],
            visemes: [.init(tick: 0, articulation: .spreadVowel)], maximumKeys: 2))
        for width: Float in [0.012,0.014,0.018,0.022,0.038] {
            let head = try XCTUnwrap(PortraitAnatomy(
                negativeEye: fit.negativeEye, positiveEye: fit.positiveEye,
                globeRadius: fit.globeRadius, irisRadius: fit.irisRadius,
                lidHalfWidth: fit.lidHalfWidth, upperOpening: fit.upperOpening,
                lowerOpening: fit.lowerOpening, mouth: fit.mouth, mouthHalfWidth: width))
            for side: Float in [-1,1] {
                for bias: Float in [0,side] {
                    let pose = try XCTUnwrap(PortraitExpression(sample: XCTUnwrap(take.sample(at: 0)),
                                                                 asymmetry: bias))
                    func point(_ x: Float, _ y: Float) throws -> SIMD3<Float> {
                        let p = head.mouth + SIMD3<Float>(side*x,y,0) * 0.001
                        let v = SceneMesh.Vertex(position: p, normal: [0,0,1])
                        return try XCTUnwrap(head.deform(v,region: .face,pose: pose)).position
                    }
                    // Two full-strength pulls meet just outside the lip.
                    // Check both a broad triangle and a smaller one above it.
                    for (x,y,w,h): (Float,Float,Float,Float) in [
                        (width*1300,-1.5,3,4), (width*1400,4,1,1)
                    ] {
                        let a = try point(x,y), b = try point(x+w,y), c = try point(x,y+h)
                        XCTAssertGreaterThan(side*simd_cross(b-a,c-a).z,0)
                    }
                }
            }
        }
    }
}
