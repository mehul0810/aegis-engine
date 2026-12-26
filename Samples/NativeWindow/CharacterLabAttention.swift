import AegisCore
import Foundation
import simd

/// Resolve the lab's cues once at 24 Hz so a backward seek never reuses future attention.
enum CharacterLabAttention {
    typealias Attention = ConversationAttention
    struct Frame {
        let pose: Attention.Sample
        let acting: PortraitActing.Frame
        let lag: Float
    }

    static let level = bake(eyeHeightsCM: .zero)

    static func bake(eyeHeightsCM: SIMD3<Float>, cueTick: Int? = nil) -> [[Frame]] {
        (0..<3).map { bake(actor: $0, heights: eyeHeightsCM, cueTick: cueTick) }
    }

    static func heading(_ actor: Int) -> Float { -Float(actor - 1) * 0.68 }

    private static func bake(actor: Int, heights: SIMD3<Float>, cueTick: Int?) -> [Frame] {
        guard let eyes = Attention.JointResponse(limits: [0.30, 0.24], seconds: 0.06),
              let head = Attention.JointResponse(limits: [0.62, 0.28], seconds: 0.16),
              let torso = Attention.JointResponse(limits: [0.17, 0.09], seconds: 0.32),
              let profile = Attention.Profile(ticksPerSecond: 24, maximumCandidates: 3,
                  switchHoldTicks: UInt64(2 + actor), interruptionLifetimeTicks: 9,
                  switchMargin: 0.15, eyes: eyes, head: head, torso: torso,
                  headShare: 0.73, torsoShare: 0.17, fullDistance: 5, reducedDistance: 8, reducedStride: 3),
              var attention = Attention(listenerID: UInt64(actor + 1), profile: profile),
              var acting = PortraitActing(actorID: UInt64(actor+1), ticksPerSecond: 24,
                                          blinks: .authored, gazeResponse: .eased),
              let line = DialoguePlayback.Line(caption: "Silent turn", frames: 64_000),
              let turn = DialoguePlayback(revision: 1, lines: [line], sampleRate: 48_000)
        else { return [] }
        var result = [Frame]()
        let origin = CharacterLabAsset.conversationPlacement(actor)
        var previous: Float = 0
        // Warm through two wraps before retaining a single cycle.
        for tick in 0..<288 {
            let now = tick % 96
            let speaker = now / 32
            let phase = now % 32
            var candidates = [Attention.Candidate]()
            for peer in 0..<3 where peer != actor {
                // The speaker addresses the next listener. A competing cue
                // overlaps the end of a turn without stealing a brief look.
                let primary = speaker == actor ? (speaker + 1) % 3 : speaker
                guard peer == primary || phase >= 30 else { continue }
                let delta = CharacterLabAsset.conversationPlacement(peer) - origin
                let heading = heading(actor)
                let pitch = atan2(heights[peer] - heights[actor], simd_length(delta) * 100)
                let yaw = max(-1.04, min(1.04, atan2(delta.x, delta.z) - heading))
                guard let cue = Attention.Candidate.speaker(id: UInt64(peer + 1),
                    angles: [yaw, pitch], priority: peer == primary ? 0.6 : 0.8, playback: turn)
                else { return [] }
                candidates.append(cue)
            }
            // A user cue belongs to the scrub timeline. Keep its original
            // timestamp through the wrap, including when paused and stepped.
            let age = cueTick.map { (now - $0 + 96) % 96 } ?? 96
            if age < 9 && tick >= age {
                let event = NPCDecision.Memory(id: 5, cell: .zero, sense: .hearing,
                    observedAt: UInt64(tick - age), strength: 1)
                guard let cue = Attention.Candidate.interruption(observation: event,
                    angles: [-0.46, 0.24], priority: 1) else { return [] }
                candidates.append(cue)
            } else if speaker != actor && phase >= 12 {
                let observation = NPCDecision.Memory(id: 4, cell: .zero, sense: .hearing,
                    observedAt: UInt64(tick - phase + 12), strength: 1)
                guard let sound = Attention.Candidate.interruption(observation: observation,
                    angles: [actor == 0 ? -0.33 : 0.33, -0.18], priority: 1) else { return [] }
                candidates.append(sound)
            }
            guard let pose = attention.advance(tick: UInt64(tick), listening: true,
                    candidates: candidates, distanceMetres: 3), let target = pose.targetID else { return [] }
            var distance: Float = 240
            if (1...3).contains(target) {
                let peer = Int(target) - 1
                var delta = (CharacterLabAsset.conversationPlacement(peer) - origin) * 100
                delta.y = heights[peer] - heights[actor]
                distance = simd_length(delta)
            }
            guard let authored = CharacterLabAsset.authoredTurn(actor: actor, tick: now),
                  let response = acting.advance(tick: UInt64(tick), authored: authored,
                    attention: pose, focusMetres: distance/100, speaking: actor == speaker, illumination: 0.6)
            else { return [] }
            let lag = max(-0.9, min(0.9, (previous - pose.head.x) * 3))
            previous = pose.head.x
            if tick >= 192 { result.append(Frame(pose: pose, acting: response, lag: lag)) }
        }
        return result
    }
}
