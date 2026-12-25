import AegisCore
import AegisPlatform
import AVFoundation
import Foundation
import simd

/// Production spatial audio controller for Courtyard House powered by
/// `SpatialAudioEngine` and `AudioMixRuntime`. Synthesizes rights-free procedural
/// foley buffers (surface-aware footsteps, pool splash, sliding/entry door latch,
/// parked-coupe door/cabin, weather-coupled rain ambience, garden breeze, and
/// partner greeting cue with dynamic bus ducking).
@MainActor
final class HomeAudio {
    private enum VoiceID: UInt64 {
        case footstep = 1
        case door = 2
        case splash = 3
        case greeting = 4
        case car = 5
        case rainAmbience = 10
        case breezeAmbience = 11
    }

    private let engine: SpatialAudioEngine
    private let mix: AudioMixRuntime
    private let format: AVAudioFormat

    private let stepOak: AVAudioPCMBuffer
    private let stepStone: AVAudioPCMBuffer
    private let stepGrass: AVAudioPCMBuffer
    private let swimStroke: AVAudioPCMBuffer
    private let doorSlide: AVAudioPCMBuffer
    private let carDoor: AVAudioPCMBuffer
    private let greetingChime: AVAudioPCMBuffer
    private let rainLoop: AVAudioPCMBuffer
    private let breezeLoop: AVAudioPCMBuffer

    private var started = false
    private var previousFront = false
    private var previousRear = false
    private var previousSeated = false
    private var previousSwimming = false
    private var previousWave = 0
    private var lastStepDistance: Float = 0
    private var lastSwimTime: Double = 0
    private var ambienceStarted = false

    private(set) var footstepCount = 0
    private(set) var splashCount = 0
    private(set) var doorCount = 0
    private(set) var greetingCount = 0
    private(set) var carDoorCount = 0
    private(set) var lastRainGain: Float = 0
    private(set) var lastRainOcclusion: Float = 0

    init() {
        engine = SpatialAudioEngine(limits: .production)
        mix = AudioMixRuntime(engine: engine, musicDuckFactor: 0.4)
        format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        stepOak = Self.makeStepBuffer(format: format, baseFreq: 135, decay: 18, grit: 0.25, duration: 0.11, seed: 11)
        stepStone = Self.makeStepBuffer(format: format, baseFreq: 210, decay: 26, grit: 0.55, duration: 0.09, seed: 23)
        stepGrass = Self.makeStepBuffer(format: format, baseFreq: 95, decay: 14, grit: 0.78, duration: 0.12, seed: 37)
        swimStroke = Self.makeSplashBuffer(format: format, duration: 0.34, seed: 53)
        doorSlide = Self.makeSlideBuffer(format: format, duration: 0.28, seed: 71)
        carDoor = Self.makeStepBuffer(format: format, baseFreq: 78, decay: 12, grit: 0.38, duration: 0.18, seed: 89)
        greetingChime = Self.makeChimeBuffer(format: format, duration: 0.45)
        rainLoop = Self.makeNoiseLoop(format: format, duration: 2.0, lowpass: 0.22, seed: 101)
        breezeLoop = Self.makeNoiseLoop(format: format, duration: 2.5, lowpass: 0.035, seed: 131)
    }

    func startIfAvailable() {
        guard !started else { return }
        do {
            try engine.start()
            started = true
            startAmbienceBeds()
        } catch {
            // Headless or audio-restricted environments degrade cleanly without blocking gameplay.
            started = false
        }
    }

    func stop() {
        engine.stop()
        started = false
        ambienceStarted = false
    }

    func reset(walk: HomeWalk) {
        previousFront = walk.state.front
        previousRear = walk.state.rear
        previousSeated = walk.seatLook != nil
        previousSwimming = walk.state.swimming
        previousWave = walk.wave
        lastStepDistance = walk.distance
        lastSwimTime = 0
        mix.setDialogueActive(false)
    }

    private func startAmbienceBeds() {
        guard started, !ambienceStarted else { return }
        _ = mix.requestVoice(id: VoiceID.rainAmbience.rawValue, bus: .ambience, priority: .ambience,
                             position: SIMD3(0, 3.0, -9.5), baseGain: 0, occlusion: 0, format: format)
        _ = engine.scheduleBuffer(rainLoop, for: VoiceID.rainAmbience.rawValue, options: .loops)
        _ = engine.play(id: VoiceID.rainAmbience.rawValue)

        _ = mix.requestVoice(id: VoiceID.breezeAmbience.rawValue, bus: .ambience, priority: .ambience,
                             position: SIMD3(0, 3.5, 9.0), baseGain: 0.14, occlusion: 0, format: format)
        _ = engine.scheduleBuffer(breezeLoop, for: VoiceID.breezeAmbience.rawValue, options: .loops)
        _ = engine.play(id: VoiceID.breezeAmbience.rawValue)
        ambienceStarted = true
    }

    func update(walk: HomeWalk, cameraPos: SIMD3<Float>, cameraForward: SIMD3<Float>,
                weather: WeatherConsequenceState, elapsedSeconds: Double) {
        let s = walk.state
        let fwd = simd_length_squared(cameraForward) > 1e-6 ? simd_normalize(cameraForward) : SIMD3<Float>(0, 0, -1)
        engine.updateListener(.init(position: cameraPos, forward: fwd, up: SIMD3(0, 1, 0)))

        // Acoustic enclosure check: indoors with doors shut muffles exterior rain and breeze.
        let indoors = abs(s.player.x) < 7.8 && abs(s.player.z) < 5.0 && s.player.y < 6.7
        let openFactor: Float = (s.front || s.rear) ? 0.45 : 0.0
        let exteriorOcclusion: Float = indoors ? max(0.0, 0.72 - openFactor) : 0.0
        let rainGain = weather.rainAudioGain * (s.weather == 1 ? 0.68 : 0.18)
        lastRainGain = rainGain
        lastRainOcclusion = exteriorOcclusion

        if started {
            _ = mix.requestVoice(id: VoiceID.rainAmbience.rawValue, bus: .ambience, priority: .ambience,
                                 position: SIMD3(s.player.x, s.player.y + 3.0, s.player.z - 4.0),
                                 baseGain: rainGain, occlusion: exteriorOcclusion, format: format)
            let breezeGain: Float = min(0.26, 0.05 + weather.windSpeedMPS * 0.02)
            _ = mix.requestVoice(id: VoiceID.breezeAmbience.rawValue, bus: .ambience, priority: .ambience,
                                 position: SIMD3(0, 3.5, 9.0),
                                 baseGain: breezeGain, occlusion: exteriorOcclusion, format: format)
        }

        // Doors.
        if s.front != previousFront {
            previousFront = s.front
            doorCount += 1
            playOneShot(.door, bus: .foley, priority: .foley, position: SIMD3(0, 1.3, 5.0),
                        buffer: doorSlide, gain: 0.42, occlusion: 0)
        }
        if s.rear != previousRear {
            previousRear = s.rear
            doorCount += 1
            playOneShot(.door, bus: .foley, priority: .foley, position: SIMD3(0, 1.3, -5.0),
                        buffer: doorSlide, gain: 0.45, occlusion: 0)
        }

        // Parked coupe boarding/exiting.
        let seated = walk.seatLook != nil
        if seated != previousSeated {
            previousSeated = seated
            carDoorCount += 1
            playOneShot(.car, bus: .vehicle, priority: .vehicle,
                        position: SIMD3(HomeScene.parking.x - 1.1, 0.9, HomeScene.parking.z),
                        buffer: carDoor, gain: 0.65, occlusion: seated ? 0.35 : 0)
        }

        // Pool entry splash / swimming strokes.
        if s.swimming != previousSwimming {
            previousSwimming = s.swimming
            if s.swimming {
                splashCount += 1
                lastSwimTime = elapsedSeconds
                playOneShot(.splash, bus: .foley, priority: .player, position: s.player,
                            buffer: swimStroke, gain: 0.7, occlusion: 0)
            }
        } else if s.swimming && walk.moving && elapsedSeconds - lastSwimTime >= 0.65 {
            lastSwimTime = elapsedSeconds
            splashCount += 1
            playOneShot(.splash, bus: .foley, priority: .foley, position: s.player,
                        buffer: swimStroke, gain: 0.38, occlusion: 0)
        }

        // Footsteps synchronized to actual world travel distance.
        if !s.swimming && !seated && walk.distance - lastStepDistance >= 0.72 {
            lastStepDistance = walk.distance
            footstepCount += 1
            let buffer: AVAudioPCMBuffer
            if indoors {
                buffer = stepOak
            } else if abs(s.player.z) > 6.5 && abs(s.player.x) > 1.8 && s.player.z > 5.0 {
                buffer = stepGrass
            } else {
                buffer = stepStone
            }
            playOneShot(.footstep, bus: .player, priority: .player,
                        position: s.player + SIMD3(0, 0.08, 0),
                        buffer: buffer, gain: 0.42, occlusion: 0)
        } else if walk.distance < lastStepDistance {
            lastStepDistance = walk.distance
        }

        // Partner greeting cue with dynamic bus ducking.
        if walk.wave > previousWave && previousWave == 0 {
            greetingCount += 1
            mix.setDialogueActive(true)
            playOneShot(.greeting, bus: .dialogue, priority: .dialogue,
                        position: walk.partner + SIMD3(0, 1.55, 0),
                        buffer: greetingChime, gain: 0.55, occlusion: 0)
        } else if walk.wave == 0 && previousWave > 0 {
            mix.setDialogueActive(false)
        }
        previousWave = walk.wave
    }

    private func playOneShot(_ id: VoiceID, bus: AudioMixRuntime.Bus, priority: AudioMixRuntime.Priority,
                             position: SIMD3<Float>, buffer: AVAudioPCMBuffer, gain: Float, occlusion: Float) {
        guard started else { return }
        _ = mix.requestVoice(id: id.rawValue, bus: bus, priority: priority, position: position,
                             baseGain: gain, occlusion: occlusion, format: format)
        if let effective = mix.effectiveGain(for: id.rawValue) {
            _ = engine.playOneShot(id: id.rawValue, position: position, buffer: buffer, gain: effective)
        }
    }

    private static func nextRandom(_ state: inout UInt32) -> Float {
        state = state &* 1664525 &+ 1013904223
        return Float(state >> 8) / Float(0x00FF_FFFF) * 2 - 1
    }

    private static func makeStepBuffer(format: AVAudioFormat, baseFreq: Float, decay: Float,
                                       grit: Float, duration: Double, seed: UInt32) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ch = buffer.floatChannelData![0]
        var s = seed
        let sr = Float(format.sampleRate)
        for i in 0..<Int(frames) {
            let t = Float(i) / sr
            let env = exp(-t * decay)
            let thud = sin(2 * .pi * (baseFreq - 30 * t) * t) * (1 - grit * 0.45)
            let noise = nextRandom(&s) * grit * 0.45
            ch[i] = (thud + noise) * env * 0.55
        }
        return buffer
    }

    private static func makeSplashBuffer(format: AVAudioFormat, duration: Double, seed: UInt32) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ch = buffer.floatChannelData![0]
        var s = seed
        var filt: Float = 0
        let sr = Float(format.sampleRate)
        for i in 0..<Int(frames) {
            let t = Float(i) / sr
            let attack = min(1, t / 0.025)
            let env = attack * exp(-t * 6.5)
            filt = filt * 0.72 + nextRandom(&s) * 0.28
            let bubble = sin(2 * .pi * (320 + 180 * sin(t * 28)) * t) * 0.14
            ch[i] = (filt * 0.9 + bubble) * env * 0.55
        }
        return buffer
    }

    private static func makeSlideBuffer(format: AVAudioFormat, duration: Double, seed: UInt32) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ch = buffer.floatChannelData![0]
        var s = seed
        var filt: Float = 0
        let sr = Float(format.sampleRate)
        for i in 0..<Int(frames) {
            let t = Float(i) / sr
            let env = sin(Float.pi * min(1, t / Float(duration)))
            filt = filt * 0.85 + nextRandom(&s) * 0.15
            let latch = t > Float(duration) * 0.82 ? sin(2 * .pi * 240 * t) * exp(-(t - Float(duration) * 0.82) * 55) * 0.5 : 0
            ch[i] = (filt * 0.4 + latch) * env * 0.42
        }
        return buffer
    }

    private static func makeChimeBuffer(format: AVAudioFormat, duration: Double) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ch = buffer.floatChannelData![0]
        let sr = Float(format.sampleRate)
        for i in 0..<Int(frames) {
            let t = Float(i) / sr
            let env = min(1, t / 0.02) * exp(-t * 5.2)
            let note = t < 0.14 ? Float(523.25) : Float(659.25)
            ch[i] = (sin(2 * .pi * note * t) * 0.7 + sin(4 * .pi * note * t) * 0.2) * env * 0.32
        }
        return buffer
    }

    private static func makeNoiseLoop(format: AVAudioFormat, duration: Double,
                                      lowpass: Float, seed: UInt32) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ch = buffer.floatChannelData![0]
        var s = seed
        var filt: Float = 0
        for i in 0..<Int(frames) {
            filt = filt * (1 - lowpass) + nextRandom(&s) * lowpass
            // Soft cosine crossfade at edges prevents loop clicks.
            let n = Float(frames)
            let fi = Float(i)
            let edge = min(1, min(fi / 512, (n - 1 - fi) / 512))
            ch[i] = filt * edge * 0.42
        }
        return buffer
    }
}
