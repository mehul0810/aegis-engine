import AegisCore
import XCTest

final class ConversationAttentionTests: XCTestCase {
    private typealias Attention = ConversationAttention
    private typealias Candidate = ConversationAttention.Candidate

    private func profile(maximumCandidates: Int = 4, hold: UInt64 = 2,
                         lifetime: UInt64 = 5) throws -> Attention.Profile {
        let eyes = try XCTUnwrap(Attention.JointResponse(limits: [0.5, 0.3], seconds: 0.05))
        let head = try XCTUnwrap(Attention.JointResponse(limits: [0.8, 0.4], seconds: 0.15))
        let torso = try XCTUnwrap(Attention.JointResponse(limits: [0.5, 0.2], seconds: 0.3))
        return try XCTUnwrap(Attention.Profile(ticksPerSecond: 60, maximumCandidates: maximumCandidates,
            switchHoldTicks: hold, interruptionLifetimeTicks: lifetime, switchMargin: 0.15,
            eyes: eyes, head: head, torso: torso, headShare: 0.7, torsoShare: 0.3,
            fullDistance: 10, reducedDistance: 15, reducedStride: 4))
    }

    private func turn() throws -> DialoguePlayback {
        let line = try XCTUnwrap(DialoguePlayback.Line(caption: "A fictional greeting.", frames: 48_000))
        return try XCTUnwrap(DialoguePlayback(revision: 1, lines: [line], sampleRate: 48_000))
    }

    private func speaker(_ id: UInt64, _ priority: Float, angles: SIMD2<Float>) throws -> Candidate {
        try XCTUnwrap(Candidate.speaker(id: id, angles: angles, priority: priority, playback: turn()))
    }

    private func distraction(_ tick: UInt64, id: UInt64 = 4) throws -> Candidate {
        let observed = NPCDecision.Memory(id: id, cell: .zero, sense: .hearing,
                                          observedAt: tick, strength: 0.9)
        return try XCTUnwrap(Candidate.interruption(observation: observed, angles: [0.2, 0.25], priority: 1))
    }

    func testSpeakerChangeBriefCompetitionAndReturnFromDistraction() throws {
        var listener = try XCTUnwrap(Attention(listenerID: 1, profile: profile()))
        let left = try speaker(2, 0.5, angles: [-0.7, 0.1])
        let right = try speaker(3, 0.5, angles: [0.7, -0.1])
        let louderRight = try speaker(3, 0.8, angles: [0.7, -0.1])
        let glance = try distraction(8)
        let authored: [(UInt64, [Candidate], UInt64)] = [
            (0, [left, right], 2), // stable-ID tie on overlap
            (1, [left, louderRight], 2),
            (2, [left, right], 2), // brief competition does not switch
            (3, [left, louderRight], 2),
            (4, [left, louderRight], 2),
            (5, [left, louderRight], 3),
            (6, [left, louderRight], 3),
            (7, [left, louderRight], 3),
            (8, [left, louderRight, glance], 3),
            (9, [left, louderRight, glance], 3),
            (10, [left, louderRight, glance], 4),
            (11, [left, louderRight, glance], 4),
            (12, [left, louderRight, glance], 4),
            (13, [left, louderRight, glance], 3) // age expires even if supplied
        ]
        for (tick, candidates, expected) in authored {
            let pose = try XCTUnwrap(listener.advance(tick: tick, listening: true, candidates: candidates,
                                                       distanceMetres: 3))
            XCTAssertEqual(pose.targetID, expected, "tick \(tick)")
            XCTAssertLessThanOrEqual(pose.targetEvaluations, candidates.count)
        }
        let released = try XCTUnwrap(listener.advance(tick: 14, listening: false, candidates: [left],
                                                       distanceMetres: 3))
        XCTAssertNil(released.targetID)
        XCTAssertEqual(released.targetEvaluations, 0)
        var pose = released
        for tick in 15...400 {
            pose = try XCTUnwrap(listener.advance(tick: UInt64(tick), listening: false,
                                                  candidates: [], distanceMetres: 30))
        }
        XCTAssertEqual(pose.eyes, .zero)
        XCTAssertEqual(pose.head, .zero)
        XCTAssertEqual(pose.torso, .zero)
    }

    func testStaggeredFarRefreshAndImmediateLifetimeInvalidation() throws {
        let current = try speaker(2, 0.6, angles: [-0.5, 0])
        let other = try speaker(3, 0.6, angles: [0.6, 0])
        var a = try XCTUnwrap(Attention(listenerID: 1, profile: profile()))
        var b = try XCTUnwrap(Attention(listenerID: 5, profile: profile()))
        var c = try XCTUnwrap(Attention(listenerID: 6, profile: profile()))
        for tick in 0...2 {
            let poses = try [a.advance(tick: UInt64(tick), listening: true, candidates: [current, other], distanceMetres: 30),
                             b.advance(tick: UInt64(tick), listening: true, candidates: [current, other], distanceMetres: 30),
                             c.advance(tick: UInt64(tick), listening: true, candidates: [current, other], distanceMetres: 30)]
                .map { try XCTUnwrap($0) }
            let expected = tick == 0 ? [2, 2, 2] : (tick == 1 ? [2, 2, 0] : [0, 0, 2])
            XCTAssertEqual(poses.map(\.targetEvaluations), expected)
            XCTAssertEqual(poses[0].eyes, poses[2].eyes) // held target has matching smooth pose
            XCTAssertEqual(poses[0].targetID, 2)
        }
        // Tick 3 is not listener 1's scheduled refresh. Removal must override it.
        let replacement = try XCTUnwrap(a.advance(tick: 3, listening: true, candidates: [other],
                                                  distanceMetres: 30))
        XCTAssertEqual(replacement.targetID, 3)
        XCTAssertEqual(replacement.targetEvaluations, 1)
        let removed = try XCTUnwrap(a.advance(tick: 4, listening: true, candidates: [], distanceMetres: 30))
        XCTAssertNil(removed.targetID)
    }

    func testReducedCadenceDoesNotAccumulateDwellAcrossBriefCompetitors() throws {
        var listener = try XCTUnwrap(Attention(listenerID: 1, profile: profile()))
        let left = try speaker(2, 0.5, angles: [-0.5, 0])
        let competing = try speaker(3, 0.9, angles: [0.5, 0])
        let weak = try speaker(3, 0.5, angles: [0.5, 0])
        // Listener 1's refresh phase is ticks 1, 5, 9. The contender
        // dropped below the switch threshold at tick 2, between refreshes.
        for tick in 0...9 {
            let right = tick == 2 ? weak : competing
            let candidates = tick == 0 ? [left] : [left, right]
            let pose = try XCTUnwrap(listener.advance(tick: UInt64(tick), listening: true,
                candidates: candidates, distanceMetres: 30))
            XCTAssertEqual(pose.targetID, tick == 9 ? 3 : 2)
        }
    }

    func testInvalidInputLeavesStateAndDwellUnchanged() throws {
        var listener = try XCTUnwrap(Attention(listenerID: 1, profile: profile(maximumCandidates: 2)))
        let left = try speaker(2, 0.6, angles: [-0.5, 0])
        let right = try speaker(3, 1, angles: [0.5, 0])
        let future = try distraction(3)
        let own = try speaker(1, 1, angles: [0, 0])
        XCTAssertNotNil(listener.advance(tick: 0, listening: true, candidates: [left], distanceMetres: 1))
        XCTAssertNil(listener.advance(tick: 1, listening: true, candidates: [left, left], distanceMetres: 1))
        XCTAssertNil(listener.advance(tick: 1, listening: true, candidates: [right, left], distanceMetres: 1))
        XCTAssertNil(listener.advance(tick: 1, listening: true, candidates: [left, right, future], distanceMetres: 1))
        XCTAssertNil(listener.advance(tick: 1, listening: true, candidates: [own], distanceMetres: 1))
        XCTAssertNil(listener.advance(tick: 1, listening: true, candidates: [left, future], distanceMetres: 1))
        XCTAssertNil(listener.advance(tick: 1, listening: true, candidates: [left], distanceMetres: .nan))
        XCTAssertNil(listener.advance(tick: 2, listening: true, candidates: [right], distanceMetres: 1))
        var control = listener
        for tick in 1...3 {
            let input = [left, right]
            let actual = try XCTUnwrap(listener.advance(tick: UInt64(tick), listening: true,
                                                        candidates: input, distanceMetres: 1))
            XCTAssertEqual(actual, control.advance(tick: UInt64(tick), listening: true,
                                                   candidates: input, distanceMetres: 1))
            XCTAssertEqual(actual.targetID, tick == 3 ? 3 : 2)
        }

        var playback = try turn()
        XCTAssertNil(Candidate.speaker(id: 2, angles: [.nan, 0], priority: 1, playback: playback))
        XCTAssertNil(Candidate.speaker(id: 2, angles: [0, 0], priority: .infinity, playback: playback))
        playback.setInterrupted(true)
        XCTAssertNil(Candidate.speaker(id: 2, angles: [0, 0], priority: 1, playback: playback))
        playback.setInterrupted(false)
        XCTAssertTrue(playback.seek(to: 48_000))
        XCTAssertNil(Candidate.speaker(id: 2, angles: [0, 0], priority: 1, playback: playback))
    }

    func testPoseLimitsLeadingEyesCutAndSilentExpressionLayer() throws {
        let p = try profile()
        var listener = try XCTUnwrap(Attention(listenerID: 1, profile: p))
        let right = try speaker(2, 1, angles: [0.5, 0])
        let first = try XCTUnwrap(listener.advance(tick: 0, listening: true, candidates: [right],
                                                    distanceMetres: 1))
        XCTAssertGreaterThan(first.eyes.x, first.head.x)
        XCTAssertGreaterThan(first.head.x, first.torso.x)
        let face = try XCTUnwrap(FacialPerformance(
            expressions: [.init(tick: 0, blink: 0.6, smile: 0.7, brow: -0.2)],
            visemes: [.init(tick: 0, jaw: 0.5, round: 0.3)], maximumKeys: 2))
        let baseline = try XCTUnwrap(face.sample(at: 0))
        let silent = first.silentFace(over: baseline)
        XCTAssertEqual(silent.gaze, first.normalizedGaze)
        XCTAssertEqual(silent.blink, baseline.blink)
        XCTAssertEqual(silent.smile, baseline.smile)
        XCTAssertEqual(silent.brow, baseline.brow)
        XCTAssertEqual(silent.jaw, 0)
        XCTAssertEqual(silent.round, 0)

        let extremeRight = try speaker(2, 1, angles: [.pi, .pi / 2])
        let extremeLeft = try speaker(2, 1, angles: [-.pi, -.pi / 2])
        var previous = first
        for tick in 1...120 {
            let pose = try XCTUnwrap(listener.advance(tick: UInt64(tick), listening: true,
                candidates: [tick < 60 ? extremeRight : extremeLeft],
                distanceMetres: tick < 60 ? 2 : 30, cut: tick == 60))
            for (current, old, joint) in [(pose.eyes, previous.eyes, p.eyes),
                                           (pose.head, previous.head, p.head),
                                           (pose.torso, previous.torso, p.torso)] {
                for axis in 0..<2 {
                    XCTAssertLessThanOrEqual(abs(current[axis]), joint.limits[axis])
                    XCTAssertLessThan(abs(current[axis] - old[axis]), 2 * joint.limits[axis])
                }
            }
            XCTAssertLessThanOrEqual(abs(pose.normalizedGaze.x), 1)
            XCTAssertLessThanOrEqual(abs(pose.normalizedGaze.y), 1)
            previous = pose
        }
    }
}
