import Foundation

/// Every admitted voice belongs to one of four fixed game-owned mix buses.
/// Importance is orthogonal to bus membership so user mutes always win.
public enum AudioMixBus: Equatable, Sendable {
    case dialogue, effects, ambience, music
}

/// User-owned linear-volume controls. Zero is an explicit mute.
public struct AudioBusLevels: Equatable, Sendable {
    public let dialogue: Float
    public let effects: Float
    public let ambience: Float
    public let music: Float

    public init?(dialogue: Float, effects: Float, ambience: Float, music: Float) {
        guard [dialogue, effects, ambience, music].allSatisfy({ (0...1).contains($0) })
        else { return nil }
        self.dialogue = dialogue
        self.effects = effects
        self.ambience = ambience
        self.music = music
    }

    public static let unity = AudioBusLevels(dialogue: 1, effects: 1, ambience: 1, music: 1)!

    public subscript(bus: AudioMixBus) -> Float {
        switch bus {
        case .dialogue: dialogue
        case .effects: effects
        case .ambience: ambience
        case .music: music
        }
    }
}

/// Game-authored mix targets. Drivers of background attenuation remain active
/// for a cue's playback lifetime, not individual loud samples. This is a
/// conservative clarity policy, not a loudness or true-peak processor.
public struct AudioMixProfile: Equatable, Sendable {
    public let dialogueBackgroundGain: Double
    public let importantBackgroundGain: Double
    public let attackSeconds: Double
    public let releaseSeconds: Double
    public let sampleHeadroom: Double

    // AudioCueMixer always runs at 48 kHz. Precompute the coefficients once,
    // avoiding transcendental operations for every sample.
    let attackBlend: Double
    let releaseBlend: Double

    public init?(dialogueBackgroundGain: Double, importantBackgroundGain: Double,
                 attackSeconds: Double, releaseSeconds: Double, sampleHeadroom: Double) {
        guard (0...1).contains(dialogueBackgroundGain), (0...1).contains(importantBackgroundGain),
              (0.001...10).contains(attackSeconds), (0.001...10).contains(releaseSeconds),
              (0.01...1).contains(sampleHeadroom) else { return nil }
        self.dialogueBackgroundGain = dialogueBackgroundGain
        self.importantBackgroundGain = importantBackgroundGain
        self.attackSeconds = attackSeconds
        self.releaseSeconds = releaseSeconds
        self.sampleHeadroom = sampleHeadroom
        attackBlend = -expm1(-1 / (48_000 * attackSeconds))
        releaseBlend = -expm1(-1 / (48_000 * releaseSeconds))
    }
}

struct AudioMixPolicy: Sendable {
    var profile: AudioMixProfile
    var levels: AudioBusLevels
    private(set) var backgroundGain: Double = 1

    init(profile: AudioMixProfile, levels: AudioBusLevels) {
        self.profile = profile
        self.levels = levels
    }

    mutating func advance(dialogueActive: Bool, importantActive: Bool) {
        let target = min(dialogueActive ? profile.dialogueBackgroundGain : 1,
                         importantActive ? profile.importantBackgroundGain : 1)
        let blend = target < backgroundGain ? profile.attackBlend : profile.releaseBlend
        backgroundGain = min(1, max(0, backgroundGain + (target - backgroundGain) * blend))
    }

    func voiceGain(bus: AudioMixBus, important: Bool) -> Double {
        Double(levels[bus]) * ((bus == .dialogue || important) ? 1 : backgroundGain)
    }

    /// Reserve sample-domain headroom for dialogue/important voices before
    /// allocating it to competing sounds. The caller supplies independent
    /// upper bounds from each voice's gain, not summed sample magnitudes.
    /// Avoid channel-dependent attenuation (which would change stereo pan).
    func peakScales(protectedPeak: Double, backgroundPeak: Double) -> (Double, Double) {
        let protectedScale = protectedPeak > profile.sampleHeadroom ? profile.sampleHeadroom / protectedPeak : 1
        let remaining = max(0, profile.sampleHeadroom - protectedPeak * protectedScale)
        let backgroundScale = backgroundPeak > remaining ? remaining / backgroundPeak : 1
        return (protectedScale, backgroundScale)
    }
}
