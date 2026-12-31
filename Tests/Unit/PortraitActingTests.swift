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

    func testFixedLightPupilMatchesSettledActing() throws {
        for bad: Float in [-0.01,1.01,.infinity,.nan] {
            XCTAssertNil(PortraitActing.restingPupil(illumination: bad))
        }
        let key = try XCTUnwrap(take.sample(at: 0))
        var previous: Float = 1
        for level: Float in [0, 0.25, 0.5, 1] {
            let target = try XCTUnwrap(PortraitActing.restingPupil(illumination: level))
            XCTAssertLessThan(target, previous)
            XCTAssertGreaterThan(target, 0)
            previous = target
            var actor = try XCTUnwrap(PortraitActing(actorID: 1, ticksPerSecond: 60))
            var last: Float = 0
            for tick in 0..<240 {
                let frame = try XCTUnwrap(actor.advance(tick: UInt64(tick), authored: key,
                    focusMetres: 2, speaking: false, illumination: level))
                last = frame.expression.pupil
            }
            XCTAssertEqual(last, target, accuracy: 0.00001)
        }
    }

    // Close once to zero the per-actor dart, then sample before the next one.
    private func gazeStep(rate: Int, response: PortraitActing.GazeResponse, reverse: Bool = false) throws -> [Float] {
        let clip = try XCTUnwrap(FacialPerformance(expressions: [
            .init(tick: 0, blink: 1), .init(tick: 1, gaze: [1,0]), .init(tick: 2, gaze: [-1,0])
        ], visemes: [.init(tick: 0)], maximumKeys: 4))
        var actor = try XCTUnwrap(PortraitActing(actorID: 1, ticksPerSecond: rate,
                                                blinks: .authored, gazeResponse: response))
        var positions = [Float]()
        for tick in 0...(rate/6) {
            let key: Double = tick == 0 ? 0 : (reverse && tick > 2 ? 2 : 1)
            let pose = try XCTUnwrap(actor.advance(tick: UInt64(tick), authored: clip.sample(at: key)!,
                focusMetres: 3, speaking: false, illumination: 0.5))
            XCTAssertEqual(pose.expression.sample.gaze.y, 0)
            positions.append(pose.expression.sample.gaze.x * 0.44)
        }
        return positions
    }

    func testEasedEyesAccelerateAndSettleAcrossFixedCadences() throws {
        let expected = try gazeStep(rate: 120, response: .eased)
        let original = try gazeStep(rate: 60, response: .speedLimited)
        XCTAssertEqual(original[1] * 60, 7.1, accuracy: 0.0001)
        for rate in [24,30,60,120] {
            let samples = try gazeStep(rate: rate, response: .eased)
            var peak: Float = 0
            for i in 1..<samples.count {
                XCTAssertEqual(samples[i], expected[i * (120 / rate)], accuracy: 0.0001)
                let speed = (samples[i] - samples[i-1]) * Float(rate)
                XCTAssertGreaterThanOrEqual(speed, -0.00001)
                XCTAssertLessThanOrEqual(samples[i], 0.44001)
                XCTAssertLessThanOrEqual(speed, 7.101)
                peak = max(peak,speed)
            }
            if rate == 60 {
                XCTAssertGreaterThan(samples[1], 0)
                XCTAssertLessThanOrEqual(samples[1] * 60, 3.55)
                XCTAssertGreaterThanOrEqual(peak, 5.5)
                XCTAssertEqual(samples[9], 0.44, accuracy: 0.005)
            }
        }
    }

    func testEasedReversalPreservesMomentumWithoutASingleTickSnap() throws {
        let original = try gazeStep(rate: 60, response: .speedLimited, reverse: true)
        let samples = try gazeStep(rate: 60, response: .eased, reverse: true)
        func change(_ values: [Float]) -> Float {
            var previous: Float = 0
            var peak: Float = 0
            for i in 1..<values.count {
                let speed = (values[i] - values[i-1]) * 60
                XCTAssertLessThanOrEqual(abs(speed), 7.101)
                peak = max(peak, abs(speed-previous))
                previous = speed
            }
            return peak
        }
        XCTAssertEqual(change(original), 14.2, accuracy: 0.001)
        XCTAssertLessThan(change(samples), 7.1)
        XCTAssertGreaterThan(samples[3], samples[2])
        XCTAssertLessThan(samples[4], samples[3])
        XCTAssertLessThan(samples[10], -0.4)
    }

    func testGazeResponseKeepsOtherChannelsAndReplaysAfterRejectedInput() throws {
        var actor = try XCTUnwrap(PortraitActing(actorID: 14, ticksPerSecond: 60, gazeResponse: .eased))
        var baseline = [PortraitActing.Frame]()
        for attempt in 0...1 {
            if attempt == 1 { actor.reset() }
            var control = try XCTUnwrap(PortraitActing(actorID: 14, ticksPerSecond: 60))
            for tick in 0..<150 {
                let sample = try XCTUnwrap(take.sample(at: Double(tick%9)))
                let speaking = !(37..<60).contains(tick)
                let now = UInt64(tick)
                if attempt == 1 {
                    XCTAssertNil(actor.advance(tick: now, authored: sample, focusMetres: .nan,
                                               speaking: false, illumination: 0))
                    if tick > 0 {
                        XCTAssertNil(actor.advance(tick: now+1, authored: sample, focusMetres: 1,
                                                   speaking: true, illumination: 0.4))
                    }
                }
                func update(_ driver: inout PortraitActing) throws -> PortraitActing.Frame {
                    try XCTUnwrap(driver.advance(tick: now, authored: sample, focusMetres: tick < 70 ? 0.24 : 12,
                        speaking: speaking, illumination: 0.6, surprise: tick == 78 ? 1 : 0, rain: 0.3))
                }
                let a = try update(&actor)
                let b = try update(&control)
                if attempt == 0 { baseline.append(a) } else { XCTAssertEqual(a, baseline[tick]) }
                if tick == 0 { XCTAssertNotEqual(a.expression.sample.gaze,b.expression.sample.gaze) }
                let f = a.expression, g = b.expression
                XCTAssertEqual(f.sample.lips,g.sample.lips)
                XCTAssertEqual([a.breath,a.weightShift,f.focusMetres,f.pupil,f.asymmetry,f.squint,f.tongue,
                                f.lipPress,f.sample.blink,f.sample.smile,f.sample.brow,f.sample.jaw,f.sample.round],
                               [b.breath,b.weightShift,g.focusMetres,g.pupil,g.asymmetry,g.squint,g.tongue,
                                g.lipPress,g.sample.blink,g.sample.smile,g.sample.brow,g.sample.jaw,g.sample.round])
                XCTAssertEqual(a.head,b.head)
                XCTAssertEqual(a.torso,b.torso)
            }
        }
    }

    private func listeningTake(rate: Int) throws -> (ConversationAttention, DialoguePlayback, FacialPerformance) {
        typealias Attention = ConversationAttention
        let profile = try XCTUnwrap(Attention.Profile(ticksPerSecond: rate, maximumCandidates: 3,
            switchHoldTicks: 3, interruptionLifetimeTicks: 26, switchMargin: 0.12,
            eyes: .init(limits: [0.39,0.28], seconds: 0.048)!,
            head: .init(limits: [0.62,0.29], seconds: 0.185)!,
            torso: .init(limits: [0.2,0.09], seconds: 0.32)!,
            headShare: 0.73, torsoShare: 0.18, fullDistance: 3.6, reducedDistance: 5.6, reducedStride: 3))
        let listener = try XCTUnwrap(Attention(listenerID: 1, profile: profile))
        let line = try XCTUnwrap(DialoguePlayback.Line(caption: "Cue", frames: 96_000))
        let voice = try XCTUnwrap(DialoguePlayback(revision: 1, lines: [line], sampleRate: 48_000))
        let clip = try XCTUnwrap(FacialPerformance(expressions: [
            .init(tick: 0, blink: 1), .init(tick: 1)
        ], visemes: [.init(tick: 0)], maximumKeys: 3))
        return (listener, voice, clip)
    }

    func testSpeakerReplacementKeepsTheSameMotionAsAnEquivalentMovingTarget() throws {
        for rate in [24,60] {
            let (listener, voice, clip) = try listeningTake(rate: rate)
            let driver = try XCTUnwrap(PortraitActing(actorID: 1, ticksPerSecond: rate, blinks: .authored,
                                                    gazeResponse: .eased))
            func trace(afterTurn id: UInt64) throws -> [PortraitActing.Frame] {
                var attention = listener, actor = driver
                var frames = [PortraitActing.Frame]()
                // Reverse while the eyes are moving, before any random dart.
                for tick: UInt64 in 0...4 {
                    let speaker: UInt64 = tick < 3 ? 2 : id
                    let cue = try XCTUnwrap(ConversationAttention.Candidate.speaker(id: speaker,
                        angles: [tick < 3 ? 0.64 : -0.64,0], priority: 1, playback: voice))
                    let aim = try XCTUnwrap(attention.advance(tick: tick, listening: true,
                        candidates: tick == 0 ? [] : [cue], distanceMetres: 1.5))
                    if tick > 0 { XCTAssertEqual(aim.targetID, speaker) }
                    let frame = try XCTUnwrap(actor.advance(tick: tick, authored: clip.sample(at: Double(tick))!,
                        attention: aim, focusMetres: 1.5, speaking: false, illumination: 0.5))
                    frames.append(frame)
                }
                return frames
            }
            let moving = try trace(afterTurn: 2)
            let replacement = try trace(afterTurn: 3)
            XCTAssertGreaterThan(moving[2].expression.sample.gaze.x, moving[1].expression.sample.gaze.x)
            XCTAssertLessThan(moving[4].expression.sample.gaze.x, moving[2].expression.sample.gaze.x)
            XCTAssertEqual(replacement, moving)
        }
    }

    func testEasedEyesLeadTheHeadWhenAcquiringASpeaker() throws {
        let (attention, voice, clip) = try listeningTake(rate: 60)
        var listener = attention
        let cue = try XCTUnwrap(ConversationAttention.Candidate.speaker(id: 2, angles: [0.48,0],
                                                                       priority: 1, playback: voice))
        var driver = try XCTUnwrap(PortraitActing(actorID: 1, ticksPerSecond: 60, blinks: .authored,
                                                gazeResponse: .eased))
        var original = try XCTUnwrap(PortraitActing(actorID: 1, ticksPerSecond: 60, blinks: .authored))
        var peak: Float = 0, baseline: Float = 0
        for tick: UInt64 in 0...60 {
            let aim = try XCTUnwrap(listener.advance(tick: tick, listening: true,
                candidates: tick == 0 ? [] : [cue], distanceMetres: 1.5))
            let sample = try XCTUnwrap(clip.sample(at: Double(tick)))
            func follow(_ actor: inout PortraitActing) throws -> PortraitActing.Frame {
                try XCTUnwrap(actor.advance(tick: tick, authored: sample, attention: aim, focusMetres: 1.5,
                                            speaking: false, illumination: 0.5))
            }
            let a = try follow(&driver)
            let b = try follow(&original)
            XCTAssertEqual(a.head, b.head)
            XCTAssertEqual(a.torso, b.torso)
            let eyes = a.expression.sample.gaze.x * 0.44
            if tick == 3 { XCTAssertGreaterThan(eyes, a.head.x) }
            peak = max(peak, eyes + a.head.x + a.torso.x)
            baseline = max(baseline, b.expression.sample.gaze.x * 0.44 + b.head.x + b.torso.x)
        }
        XCTAssertLessThanOrEqual(peak, baseline + 0.02)
    }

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
        try checkRetarget(PortraitActing(actorID: 1, ticksPerSecond: 60, blinks: .authored))
        try checkRetarget(PortraitActing(actorID: 1, ticksPerSecond: 60, blinks: .authored, gazeResponse: .eased))
    }

    private func checkRetarget(_ driver: PortraitActing?) throws {
        let fit = try XCTUnwrap(PortraitAnatomy(negativeEye: [-0.032,0,0], positiveEye: [0.032,0,0],
            globeRadius: 0.012,irisRadius: 0.0055,lidHalfWidth: 0.012,upperOpening: 0.004,lowerOpening: 0.004,
            mouth: [0,-0.058,0.026],mouthHalfWidth: 0.021))
        var actor = try XCTUnwrap(driver)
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
