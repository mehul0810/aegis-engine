import AVFoundation
import Foundation
import simd

/// Priority-based voice stealing, Doppler pitch shift, acoustic occlusion gain attenuation,
/// and dynamic dialogue/music/SFX bus ducking on top of `SpatialAudioEngine`.
public final class AudioMixRuntime: @unchecked Sendable {
    public enum Bus: String, CaseIterable, Sendable {
        case dialogue
        case player
        case vehicle
        case foley
        case ambience
        case music
    }

    public enum Priority: Int, Comparable, Sendable {
        case ambience = 0
        case foley = 1
        case vehicle = 2
        case player = 3
        case dialogue = 4

        public static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct ActiveVoice {
        let id: UInt64
        let bus: Bus
        let priority: Priority
        var baseGain: Float
        var occlusion: Float // 0 open .. 1 fully occluded
    }

    private let engine: SpatialAudioEngine
    private let lock = NSLock()
    private let owner = UUID()
    private var voices: [UInt64: ActiveVoice] = [:]
    private var busGains: [Bus: Float] = Dictionary(uniqueKeysWithValues: Bus.allCases.map { ($0, 1.0) })
    private var dialogueState = false
    public var dialogueActive: Bool { lock.withLock { dialogueState } }
    public let musicDuckFactor: Float

    public var voiceCount: Int {
        lock.withLock { voices.values.filter { engine.ownsMixVoice(owner: owner, id: $0.id) }.count }
    }

    public init(engine: SpatialAudioEngine, musicDuckFactor: Float = 0.35) {
        self.engine = engine
        self.musicDuckFactor = musicDuckFactor.isFinite ? min(max(musicDuckFactor, 0), 1) : 0.35
    }

    /// Computes physically bounded Doppler playback pitch factor `[0.5, 2.0]` (speed of sound = 343 m/s).
    public static func dopplerPitch(listenerPos: SIMD3<Float>, listenerVel: SIMD3<Float>,
                                    sourcePos: SIMD3<Float>, sourceVel: SIMD3<Float>,
                                    speedOfSound: Float = 343.0) -> Float {
        let delta = sourcePos - listenerPos
        let dist = simd_length(delta)
        guard dist > 1e-4, speedOfSound > 1 else { return 1.0 }
        let dir = delta / dist
        let vL = simd_dot(listenerVel, dir)
        let vS = simd_dot(sourceVel, dir)
        let denom = max(speedOfSound + vS, 1.0)
        let raw = (speedOfSound + vL) / denom
        return raw.isFinite ? min(max(raw, 0.5), 2.0) : 1.0
    }

    public func setBusGain(_ gain: Float, for bus: Bus) {
        guard gain.isFinite else { return }
        let clamped = min(max(gain, 0), 1)
        lock.withLock {
            busGains[bus] = clamped
            recomputeAllGainsLocked()
        }
    }

    public func setDialogueActive(_ active: Bool) {
        lock.withLock {
            dialogueState = active
            recomputeAllGainsLocked()
        }
    }

    /// Requests a bounded 3D voice. If the cap is reached, steals the lowest-priority
    /// active voice strictly below `priority`.
    public func requestVoice(id: UInt64,
                             bus: Bus,
                             priority: Priority,
                             position: SIMD3<Float>,
                             baseGain: Float = 1.0,
                             occlusion: Float = 0.0,
                             format: AVAudioFormat? = nil) -> Bool {
        guard baseGain.isFinite, occlusion.isFinite, position.x.isFinite,
              position.y.isFinite, position.z.isFinite else { return false }
        if let format {
            guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount == 1 else { return false }
        }
        return lock.withLock {
            // Remove stale records after external engine stop/unregister. Never
            // let a reused ID alter a voice owned by another runtime.
            voices = voices.filter { engine.ownsMixVoice(owner: owner, id: $0.key) }
            if let existing = voices[id],
               existing.bus != bus || existing.priority != priority { return false }
            let voice = ActiveVoice(id: id, bus: bus, priority: priority,
                                    baseGain: min(max(baseGain, 0), 1),
                                    occlusion: min(max(occlusion, 0), 1))
            let victim = voices.values.filter { $0.priority < priority }.min {
                $0.priority == $1.priority ? $0.id < $1.id : $0.priority < $1.priority
            }
            let admission = engine.admitMixVoice(owner: owner, id: id, position: position,
                gain: effectiveGainLocked(voice), format: format, victim: victim?.id)
            guard admission.accepted else { return false }
            if let retired = admission.retired { voices.removeValue(forKey: retired) }
            voices[id] = voice
            return true
        }
    }

    public func effectiveGain(for id: UInt64) -> Float? {
        lock.withLock {
            guard engine.ownsMixVoice(owner: owner, id: id) else { return nil }
            return voices[id].map { effectiveGainLocked($0) }
        }
    }

    public func releaseVoice(id: UInt64) {
        lock.withLock {
            guard voices.removeValue(forKey: id) != nil else { return }
            engine.releaseContactVoice(owner: owner, id: id)
        }
    }

    /// Release this mixer's voices while preserving user bus levels. No
    /// external contact or other mixer voice can be retired by this operation.
    public func reset() {
        lock.withLock {
            for id in voices.keys { engine.releaseContactVoice(owner: owner, id: id) }
            voices.removeAll(keepingCapacity: true)
            dialogueState = false
        }
    }

    private func effectiveGainLocked(_ voice: ActiveVoice) -> Float {
        let busGain = busGains[voice.bus] ?? 1.0
        let duck = (dialogueState && voice.bus == .music) ? musicDuckFactor : 1.0
        let occ = 1.0 - voice.occlusion * 0.75
        return min(max(voice.baseGain * busGain * duck * occ, 0), 1)
    }

    private func recomputeAllGainsLocked() {
        for voice in voices.values {
            engine.setMixVoiceGain(owner: owner, id: voice.id, gain: effectiveGainLocked(voice))
        }
    }
}
