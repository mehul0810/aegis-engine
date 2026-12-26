import AVFoundation
import Foundation
import simd

/// Bounded bridge mapping physics contact impulses into `SpatialAudioEngine` 3D voice events.
/// Enforces minimum impulse thresholds, per-entity cooldowns, and active voice limits so
/// dense pile-ups cannot saturate audio voices or cause popping.
public final class ContactAudioBridge: @unchecked Sendable {
    public struct ContactEvent: Equatable, Sendable {
        public let sourceID: UInt64
        public let position: SIMD3<Float>
        public let impulse: Float
        public let timestampSeconds: Double

        public init(sourceID: UInt64, position: SIMD3<Float>, impulse: Float, timestampSeconds: Double) {
            self.sourceID = sourceID
            self.position = position
            self.impulse = impulse
            self.timestampSeconds = timestampSeconds
        }
    }

    public struct Policy: Equatable, Sendable {
        public let minimumImpulse: Float
        public let fullScaleImpulse: Float
        public let cooldownSeconds: Double

        public static let standard = Policy(minimumImpulse: 0.25, fullScaleImpulse: 25.0, cooldownSeconds: 0.08)!

        public init?(minimumImpulse: Float, fullScaleImpulse: Float, cooldownSeconds: Double) {
            guard minimumImpulse.isFinite, fullScaleImpulse.isFinite, cooldownSeconds.isFinite,
                  minimumImpulse >= 0, fullScaleImpulse > minimumImpulse, cooldownSeconds >= 0 else {
                return nil
            }
            self.minimumImpulse = minimumImpulse
            self.fullScaleImpulse = fullScaleImpulse
            self.cooldownSeconds = cooldownSeconds
        }

        public func normalizedGain(for impulse: Float) -> Float? {
            guard impulse.isFinite, impulse >= minimumImpulse else { return nil }
            let t = (impulse - minimumImpulse) / (fullScaleImpulse - minimumImpulse)
            return min(max(t, 0), 1)
        }
    }

    public let policy: Policy
    private let audio: SpatialAudioEngine
    private let lock = NSLock()
    private let owner = UUID()
    private var lastTriggerByID: [UInt64: Double] = [:]

    public init(audio: SpatialAudioEngine, policy: Policy = .standard) {
        self.audio = audio
        self.policy = policy
    }

    /// Evaluates a contact event and returns the normalized gain `[0, 1]` if admitted to a
    /// spatial voice, or `nil` if suppressed by impulse threshold, cooldown, or voice cap.
    /// When `buffer` is supplied, schedules and triggers spatial playback at that gain.
    @discardableResult
    public func handle(_ event: ContactEvent, buffer: AVAudioPCMBuffer? = nil) -> Float? {
        guard event.timestampSeconds.isFinite,
              event.position.x.isFinite, event.position.y.isFinite, event.position.z.isFinite,
              let gain = policy.normalizedGain(for: event.impulse) else { return nil }
        return lock.withLock {
            if let last = lastTriggerByID[event.sourceID],
               event.timestampSeconds - last < policy.cooldownSeconds {
                return nil
            }
            guard lastTriggerByID[event.sourceID] != nil ||
                  lastTriggerByID.count < audio.limits.maximumVoices else { return nil }
            guard audio.handleContactVoice(owner: owner, id: event.sourceID,
                                           position: event.position, gain: gain, buffer: buffer) else {
                return nil
            }
            lastTriggerByID[event.sourceID] = event.timestampSeconds
            return gain
        }
    }

    public func release(sourceID: UInt64) {
        lock.withLock {
            guard lastTriggerByID.removeValue(forKey: sourceID) != nil else { return }
            audio.releaseContactVoice(owner: owner, id: sourceID)
        }
    }

    /// Release this bridge’s voices and cooldown records. Other voices survive.
    public func reset() {
        lock.withLock {
            for id in lastTriggerByID.keys { audio.releaseContactVoice(owner: owner, id: id) }
            lastTriggerByID.removeAll()
        }
    }
}
