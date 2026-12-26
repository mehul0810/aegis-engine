import AVFoundation
import Foundation
import simd

/// Bounded macOS spatial audio backend powered by `AVAudioEngine` and `AVAudioEnvironmentNode`.
/// Supports listener pose updates, distance-attenuated 3D voices, PCM buffer scheduling/playback,
/// gain/pitch control, and explicit voice caps without introducing external dependencies.
public final class SpatialAudioEngine: @unchecked Sendable {
    public struct ListenerPose: Equatable, Sendable {
        public let position: SIMD3<Float>
        public let forward: SIMD3<Float>
        public let up: SIMD3<Float>

        public init(position: SIMD3<Float> = .zero,
                    forward: SIMD3<Float> = SIMD3(0, 0, -1),
                    up: SIMD3<Float> = SIMD3(0, 1, 0)) {
            self.position = position
            self.forward = forward
            self.up = up
        }
    }

    public struct Limits: Equatable, Sendable {
        public let maximumVoices: Int
        public static let standard = Limits(maximumVoices: 32)!
        public static let production = Limits(maximumVoices: 128)!

        public init?(maximumVoices: Int) {
            guard (1...256).contains(maximumVoices) else { return nil }
            self.maximumVoices = maximumVoices
        }
    }

    public let limits: Limits
    private let engine = AVAudioEngine()
    private let environment = AVAudioEnvironmentNode()
    private let lock = NSLock()
    private var players: [UInt64: AVAudioPlayerNode] = [:]
    private var contactOwners: [UInt64: UUID] = [:]
    private var isStarted = false

    public var activeVoiceCount: Int {
        lock.withLock { players.count }
    }

    public var running: Bool {
        lock.withLock { isStarted }
    }

    public init(limits: Limits = .standard) {
        self.limits = limits
        engine.attach(environment)
        engine.connect(environment, to: engine.mainMixerNode, format: nil)
        environment.distanceAttenuationParameters.distanceAttenuationModel = .inverse
        environment.distanceAttenuationParameters.referenceDistance = 1.0
        environment.distanceAttenuationParameters.maximumDistance = 120.0
        environment.distanceAttenuationParameters.rolloffFactor = 1.0
    }

    public func start() throws {
        try lock.withLock {
            guard !isStarted else { return }
            try engine.start()
            isStarted = true
        }
    }

    public func stop() {
        lock.withLock {
            for (_, player) in players {
                player.stop()
                engine.detach(player)
            }
            players.removeAll()
            contactOwners.removeAll()
            if isStarted {
                engine.stop()
                isStarted = false
            }
        }
    }

    public func updateListener(_ pose: ListenerPose) {
        guard pose.position.x.isFinite, pose.position.y.isFinite, pose.position.z.isFinite,
              pose.forward.x.isFinite, pose.forward.y.isFinite, pose.forward.z.isFinite,
              pose.up.x.isFinite, pose.up.y.isFinite, pose.up.z.isFinite else { return }
        lock.withLock {
            environment.listenerPosition = AVAudio3DPoint(x: pose.position.x, y: pose.position.y, z: pose.position.z)
            environment.listenerVectorOrientation = AVAudio3DVectorOrientation(
                forward: AVAudio3DVector(x: pose.forward.x, y: pose.forward.y, z: pose.forward.z),
                up: AVAudio3DVector(x: pose.up.x, y: pose.up.y, z: pose.up.z)
            )
        }
    }

    /// Allocates and connects a bounded 3D voice node positioned in world space.
    /// Returns false if the voice cap has been reached or the ID is already active.
    public func registerVoice(id: UInt64, position: SIMD3<Float>, format: AVAudioFormat? = nil) -> Bool {
        guard position.x.isFinite, position.y.isFinite, position.z.isFinite else { return false }
        return lock.withLock {
            guard players.count < limits.maximumVoices, players[id] == nil else { return false }
            _ = attachVoiceLocked(id: id, position: position, format: format)
            return true
        }
    }

    // The engine lock serializes voice ownership with stop/unregister.
    private func attachVoiceLocked(id: UInt64, position: SIMD3<Float>, format: AVAudioFormat?) -> AVAudioPlayerNode {
        let player = AVAudioPlayerNode()
        player.position = AVAudio3DPoint(x: position.x, y: position.y, z: position.z)
        player.renderingAlgorithm = .HRTFHQ
        engine.attach(player)
        engine.connect(player, to: environment, format: format)
        players[id] = player
        return player
    }

    /// Atomically acquire/update a bridge-owned voice. A stale bridge cannot
    /// hijack a voice with the same game ID owned by another caller.
    func handleContactVoice(owner: UUID, id: UInt64, position: SIMD3<Float>,
                            gain: Float, buffer: AVAudioPCMBuffer?) -> Bool {
        lock.withLock {
            // Do not queue a one-shot for later playback while output is stopped.
            guard buffer == nil || isStarted else { return false }
            let player: AVAudioPlayerNode
            if let existing = players[id] {
                guard contactOwners[id] == owner else { return false }
                if let buffer, !existing.outputFormat(forBus: 0).isEqual(buffer.format) { return false }
                player = existing
            } else {
                guard players.count < limits.maximumVoices else { return false }
                player = attachVoiceLocked(id: id, position: position, format: buffer?.format)
                contactOwners[id] = owner
            }
            player.position = AVAudio3DPoint(x: position.x, y: position.y, z: position.z)
            player.volume = gain
            if let buffer {
                player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
                player.play()
            }
            return true
        }
    }

    func releaseContactVoice(owner: UUID, id: UInt64) {
        lock.withLock {
            guard contactOwners[id] == owner else { return }
            removeVoiceLocked(id: id)
        }
    }

    public func updateVoice(id: UInt64, position: SIMD3<Float>) {
        guard position.x.isFinite, position.y.isFinite, position.z.isFinite else { return }
        lock.withLock {
            players[id]?.position = AVAudio3DPoint(x: position.x, y: position.y, z: position.z)
        }
    }

    /// Clamps linear voice gain into `[0, 1]`.
    public func setVolume(_ gain: Float, for id: UInt64) {
        guard gain.isFinite else { return }
        let clamped = min(max(gain, 0), 1)
        lock.withLock {
            players[id]?.volume = clamped
        }
    }

    /// Schedules a PCM buffer on a registered 3D voice without blocking the render thread.
    @discardableResult
    public func scheduleBuffer(_ buffer: AVAudioPCMBuffer,
                               for id: UInt64,
                               at when: AVAudioTime? = nil,
                               options: AVAudioPlayerNodeBufferOptions = []) -> Bool {
        lock.withLock {
            guard let player = players[id] else { return false }
            player.scheduleBuffer(buffer, at: when, options: options, completionHandler: nil)
            return true
        }
    }

    /// Starts playback on a registered voice (requires `start()` to have been called for output).
    @discardableResult
    public func play(id: UInt64) -> Bool {
        lock.withLock {
            guard let player = players[id], isStarted else { return false }
            player.play()
            return true
        }
    }

    public func pause(id: UInt64) {
        lock.withLock {
            players[id]?.pause()
        }
    }

    /// Registers or updates a voice, schedules a one-shot PCM buffer at `gain`, and starts playback if running.
    @discardableResult
    public func playOneShot(id: UInt64,
                            position: SIMD3<Float>,
                            buffer: AVAudioPCMBuffer,
                            gain: Float) -> Bool {
        guard gain.isFinite else { return false }
        if !registerVoice(id: id, position: position, format: buffer.format) {
            updateVoice(id: id, position: position)
        }
        setVolume(gain, for: id)
        guard scheduleBuffer(buffer, for: id, options: .interrupts) else { return false }
        return play(id: id)
    }

    public func unregisterVoice(id: UInt64) {
        lock.withLock {
            removeVoiceLocked(id: id)
        }
    }
    private func removeVoiceLocked(id: UInt64) {
        contactOwners.removeValue(forKey: id)
        guard let player = players.removeValue(forKey: id) else { return }
        player.stop()
        engine.detach(player)
    }
}
