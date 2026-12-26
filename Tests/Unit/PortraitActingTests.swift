import AegisCore
import simd
import XCTest

final class PortraitActingTests: XCTestCase {
    private let take = FacialPerformance(expressions: [
        .init(tick: 0, gaze: [-1,-1], smile: 0.42, brow: 0.34),
        .init(tick: 1, gaze: [1,1], smile: 0.42, brow: 0.34)
    ], visemes: [
        .init(tick: 0,articulation: .bilabial), .init(tick: 3,articulation: .openVowel),
        .init(tick: 8,articulation: .roundedVowel)
    ], maximumKeys: 5)!

    func testLostAttentionSettlesAndReacquiresWithoutASnap() throws {
        typealias Attention = ConversationAttention
        let eyes = try XCTUnwrap(Attention.JointResponse(limits: [0.3,0.24], seconds: 0.06))
        let head = try XCTUnwrap(Attention.JointResponse(limits: [0.62,0.28], seconds: 0.16))
        let torso = try XCTUnwrap(Attention.JointResponse(limits: [0.17,0.09], seconds: 0.32))
        let profile = try XCTUnwrap(Attention.Profile(ticksPerSecond: 60, maximumCandidates: 2,
            switchHoldTicks: 2, interruptionLifetimeTicks: 9, switchMargin: 0.15, eyes: eyes,
            head: head, torso: torso, headShare: 0.73, torsoShare: 0.17,
            fullDistance: 5, reducedDistance: 8, reducedStride: 3))
        var driver = try XCTUnwrap(Attention(listenerID: 1, profile: profile))
        var actor = try XCTUnwrap(PortraitActing(actorID: 1,ticksPerSecond: 60))
        let line = try XCTUnwrap(DialoguePlayback.Line(caption: "Cue",frames: 96_000))
        let turn = try XCTUnwrap(DialoguePlayback(revision: 1,lines: [line],sampleRate: 48_000))
        let cue = try XCTUnwrap(Attention.Candidate.speaker(id: 2,angles: [1.04,0.03],priority: 1,playback: turn))
        let neutral = try XCTUnwrap(take.sample(at: 0))
        var previous: PortraitActing.Frame?
        for tick: UInt64 in 0...234 {
            let target = try XCTUnwrap(driver.advance(tick: tick,listening: true,candidates: [cue],distanceMetres: 1))
            let pose = try XCTUnwrap(actor.advance(tick: tick,authored: neutral,
                attention: (60..<180).contains(tick) ? nil : target,focusMetres: 1.5,speaking: false,illumination: 0.5))
            if let previous {
                XCTAssertLessThan(simd_distance(pose.head,previous.head),0.075)
                XCTAssertLessThan(simd_distance(pose.torso,previous.torso),0.03)
            }
            if tick == 59 || tick == 234 {
                XCTAssertGreaterThan(pose.head.x,0.52)
                XCTAssertGreaterThan(pose.torso.x,0.13)
            }
            if tick == 179 {
                XCTAssertLessThan(simd_length(pose.head),0.001)
                XCTAssertLessThan(simd_length(pose.torso),0.001)
            }
            previous = pose
        }
    }

    func testSpeechAtACursorDoesNotResetActingOnInterruptionOrReplay() throws {
        var actor = try XCTUnwrap(PortraitActing(actorID: 91, ticksPerSecond: 60))
        var pass = [PortraitActing.Frame]()
        for replay in 0...1 {
            actor.reset()
            for tick in 0..<180 {
                let speaking = !(36..<68).contains(tick)
                let frame = UInt64((min(36,tick) + max(0,tick-68))*800)
                let sample = try XCTUnwrap(take.sample(audioFrame: frame,sampleRate: 48_000,ticksPerSecond: 24))
                let pose = try XCTUnwrap(actor.advance(tick: UInt64(tick), authored: sample, focusMetres: 1.3,
                    speaking: speaking,illumination: 0.25,effort: 0.2,surprise: tick == 36 ? 1 : 0))
                if replay == 0 { pass.append(pose) } else { XCTAssertEqual(pose,pass[tick]) }
                XCTAssertEqual(pose.expression.sample.jaw,speaking ? sample.jaw : 0)
                XCTAssertEqual(pose.expression.sample.round,speaking ? sample.round : 0)
                XCTAssertEqual(pose.expression.sample.smile,sample.smile)
                XCTAssertLessThanOrEqual(abs(pose.breath),1)
            }
        }
        XCTAssertTrue(pass[36...48].contains { $0.expression.sample.blink == 1 })
        XCTAssertTrue(pass[55...68].allSatisfy { $0.expression.sample.blink == 0 })
        XCTAssertGreaterThan(pass[68].expression.sample.round,0.95)
        XCTAssertNotEqual(pass[36].breath,pass[68].breath)
    }

    func testFastRetargetHonorsBothEyesWithNearFarSwitches() throws {
        let fit = try XCTUnwrap(PortraitAnatomy(negativeEye: [-0.032,0,0], positiveEye: [0.032,0,0],
            globeRadius: 0.012,irisRadius: 0.0055,lidHalfWidth: 0.012,upperOpening: 0.004,lowerOpening: 0.004,
            mouth: [0,-0.058,0.026],mouthHalfWidth: 0.021))
        var actor = try XCTUnwrap(PortraitActing(actorID: 1,ticksPerSecond: 60,blinks: .authored))
        var last = PortraitExpression.neutral
        for tick in 0..<240 {
            let near = tick % 30 < 15
            let next = try XCTUnwrap(actor.advance(tick: UInt64(tick),authored: take.sample(at: near ? 0 : 1)!,
                focusMetres: near ? 0.24 : 100,speaking: true,illumination: near ? 1 : 0)).expression
            for side in [false,true] {
                let a = fit.eyeRotation(positive: side,pose: last).act([0,0,1])
                let b = fit.eyeRotation(positive: side,pose: next).act([0,0,1])
                XCTAssertLessThanOrEqual(acos(min(1,simd_dot(a,b)))*180/Float.pi,12)
            }
            XCTAssertEqual(next.sample.blink,0)
            last = next
        }
    }

    func testCadenceRejectsInvalidTicksWithoutConsumingMotion() throws {
        XCTAssertNil(PortraitActing(actorID: 0,ticksPerSecond: 60))
        XCTAssertNil(PortraitActing(actorID: 3,ticksPerSecond: 121))
        var actor = try XCTUnwrap(PortraitActing(actorID: .max,ticksPerSecond: 24))
        let pose = try XCTUnwrap(take.sample(at: 3))
        let first = try XCTUnwrap(actor.advance(tick: 45,authored: pose,focusMetres: 1,speaking: false,illumination: 0))
        var copy = actor
        for tick: UInt64 in [45,47,.max] {
            XCTAssertNil(actor.advance(tick: tick,authored: pose,focusMetres: 1,speaking: true,illumination: 0.4))
        }
        XCTAssertNil(actor.advance(tick: 46,authored: pose,focusMetres: .nan,speaking: false,illumination: 0))
        XCTAssertNil(actor.advance(tick: 46,authored: pose,focusMetres: 1,speaking: false,illumination: .infinity))
        let next = try XCTUnwrap(actor.advance(tick: 46,authored: pose,focusMetres: 1,speaking: false,illumination: 1))
        XCTAssertEqual(next,copy.advance(tick: 46,authored: pose,focusMetres: 1,speaking: false,illumination: 1))
        XCTAssertLessThan(next.expression.pupil,first.expression.pupil)
        var other = try XCTUnwrap(PortraitActing(actorID: 7,ticksPerSecond: 24))
        XCTAssertNotEqual(first,other.advance(tick: 45,authored: pose,focusMetres: 1,speaking: false,illumination: 0))
    }
}
