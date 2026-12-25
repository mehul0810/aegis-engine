import AVFoundation
import Foundation
import simd

/// Bounded macOS spatial audio backend powered by `AVAudioEngine` and `AVAudioEnvironmentNode`.
/// Supports listener pose updates, distance-attenuated 3D voices, and explicit voice caps
/// without introducing external dependencies or modifying core simulation determinism.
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
    private var isStarted = false

    public var activeVoiceCount: Int {
        lock.withLock { players.count }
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
    public func registerVoice(id: UInt64, position: SIMD3<Float>) -> Bool {
        guard position.x.isFinite, position.y.isFinite, position.z.isFinite else { return false }
        return lock.withLock {
            guard players.count < limits.maximumVoices, players[id] == nil else { return false }
            let player = AVAudioPlayerNode()
            player.position = AVAudio3DPoint(x: position.x, y: position.y, z: position.z)
            player.renderingAlgorithm = .HRTFHQ
            engine.attach(player)
            engine.connect(player, to: environment, format: nil)
            players[id] = player
            return true
        }
    }

    public func updateVoice(id: UInt64, position: SIMD3<Float>) {
        guard position.x.isFinite, position.y.isFinite, position.z.isFinite else { return }
        lock.withLock {
            players[id]?.position = AVAudio3DPoint(x: position.x, y: position.y, z: position.z)
        }
    }

    public func unregisterVoice(id: UInt64) {
        lock.withLock {
            guard let player = players.removeValue(forKey: id) else { return }
            player.stop()
            engine.detach(player)
        }
    }
}
