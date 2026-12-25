import AegisCore
import CoreHaptics
import Foundation
import GameController

/// Opt-in feedback on NativeSceneInput's admitted controller slots. Explicitly
/// prepare a capable target outside the render loop. Only transient tactile
/// events are submitted; unsupported/unready targets remain silent.
@MainActor
public final class NativeControllerFeedback {
    public struct Target: Hashable, Sendable {
        public let slot: UInt8
        public let generation: UInt64
    }

    public enum Outcome: Equatable, Sendable {
        case unavailable, muted, unfocused, notPrepared, throttled, submitted, failed
    }

    typealias Invalidation = @MainActor @Sendable () -> Void
    typealias DriverFactory = (@escaping Invalidation) -> (any ControllerPulseDriver)?

    private struct Connection {
        let target: Target
        let makeDriver: DriverFactory
        var driver: (any ControllerPulseDriver)?
        var preparation: UInt64?
        var lastSubmission: UInt64?
        var lastPreparationAttempt: UInt64?
    }

    public static let minimumIntervalNanoseconds: UInt64 = 100_000_000
    public static let minimumPreparationIntervalNanoseconds: UInt64 = 250_000_000
    public private(set) var gain: Float = 0
    private var focused = false
    private var serial: UInt64 = 0
    private var connections: [UInt8: Connection] = [:]
    private let clock: () -> UInt64

    public convenience init() {
        self.init(clock: { DispatchTime.now().uptimeNanoseconds })
    }

    init(clock: @escaping () -> UInt64) {
        self.clock = clock
    }

    /// A connection-scoped capability token. A reused slot is a new target.
    public func target(for slot: UInt8) -> Target? { connections[slot]?.target }

    /// Opt-in starts muted. Changes stop prepared engines and active pulses;
    /// preparation remains explicit. Invalid values leave the setting intact.
    @discardableResult
    public func setGain(_ value: Float) -> Bool {
        guard value.isFinite, (0...1).contains(value) else { return false }
        guard value != gain else { return true }
        gain = value
        invalidatePrepared()
        return true
    }

    /// May synchronously start a hardware engine. Call at an owner-controlled
    /// transition, never as part of per-frame work. Does not queue a pulse.
    @discardableResult
    public func prepare(_ target: Target) -> Bool {
        guard focused, gain > 0, var connection = connections[target.slot],
              connection.target == target else { return false }
        if connection.driver != nil { return true }
        let now = clock()
        if let previous = connection.lastPreparationAttempt,
           now < previous || now - previous < Self.minimumPreparationIntervalNanoseconds {
            return false
        }
        guard serial < .max else { return false }
        // Bound explicit preparation attempts even after a native failure.
        connection.lastPreparationAttempt = now
        connections[target.slot] = connection
        serial += 1
        let preparation = serial
        guard let driver = connection.makeDriver({ [weak self] in
            self?.invalidate(target, preparation: preparation)
        }) else { return false }
        do {
            try driver.start()
        } catch {
            driver.stop()
            return false
        }
        connection.driver = driver
        connection.preparation = preparation
        connections[target.slot] = connection
        return true
    }

    /// No pending queue and no implicit engine start. At most one attempt per
    /// target per 100 ms. A submitted result means API acceptance, not proof
    /// of physical actuator onset. Games retain visual/other feedback paths.
    @discardableResult
    public func pulse(_ pulse: ControllerFeedbackPulse, to target: Target) -> Outcome {
        guard var connection = connections[target.slot], connection.target == target else { return .unavailable }
        guard gain > 0, pulse.intensity > 0 else { return .muted }
        guard focused else { return .unfocused }
        guard let driver = connection.driver else { return .notPrepared }
        let now = clock()
        if let previous = connection.lastSubmission,
           now < previous || now - previous < Self.minimumIntervalNanoseconds {
            return .throttled
        }
        connection.lastSubmission = now
        connections[target.slot] = connection
        do {
            try driver.play(pulse, intensity: pulse.intensity * gain)
            return .submitted
        } catch {
            invalidate(target, preparation: connection.preparation)
            return .failed
        }
    }

    /// Called by NativeSceneInput only when an actual admitted controller
    /// supports the default actuator locality. The factory rechecks support
    /// at preparation, never relying on the Mac's own haptic device.
    func connect(_ controller: GCController, slot: UInt8, generation: UInt64) {
        disconnect(slot)
        guard controller.haptics?.supportedLocalities.contains(.default) == true else { return }
        register(slot: slot, generation: generation) { invalidation in
            CoreHapticsPulseDriver(controller: controller, invalidation: invalidation)
        }
    }

    // Internal injection boundary for software-only regression tests.
    func register(slot: UInt8, generation: UInt64, makeDriver: @escaping DriverFactory) {
        guard slot < UInt8(NativeSceneInput.maximumControllers), generation != 0 else { return }
        disconnect(slot)
        connections[slot] = Connection(target: Target(slot: slot, generation: generation),
                                       makeDriver: makeDriver)
    }

    func setFocused(_ value: Bool) {
        focused = value
        if !value { invalidatePrepared() }
    }

    func disconnect(_ slot: UInt8) {
        let connection = connections.removeValue(forKey: slot)
        connection?.driver?.stop()
    }

    func invalidatePrepared() {
        for slot in connections.keys.sorted() {
            if let connection = connections[slot] {
                invalidate(connection.target, preparation: connection.preparation)
            }
        }
    }

    func stop() {
        focused = false
        for slot in connections.keys.sorted() { disconnect(slot) }
    }

    private func invalidate(_ target: Target, preparation: UInt64?) {
        guard var connection = connections[target.slot], connection.target == target,
              let preparation, connection.preparation == preparation else { return }
        let driver = connection.driver
        // Remove ownership before calling stop so late native reset/stopped
        // notifications cannot invalidate a new connection or preparation.
        connection.driver = nil
        connection.preparation = nil
        connections[target.slot] = connection
        driver?.stop()
    }
}

@MainActor
protocol ControllerPulseDriver: AnyObject {
    func start() throws
    func play(_ pulse: ControllerFeedbackPulse, intensity: Float) throws
    func stop()
}

@MainActor
private final class CoreHapticsPulseDriver: ControllerPulseDriver {
    private let engine: CHHapticEngine
    private var player: (any CHHapticPatternPlayer)?

    init?(controller: GCController, invalidation: @escaping NativeControllerFeedback.Invalidation) {
        guard let device = controller.haptics, device.supportedLocalities.contains(.default),
              let engine = device.createEngine(withLocality: .default) else { return nil }
        self.engine = engine
        engine.playsHapticsOnly = true
        engine.resetHandler = {
            _ = Task { @MainActor in invalidation() }
        }
        engine.stoppedHandler = { _ in
            _ = Task { @MainActor in invalidation() }
        }
    }

    func start() throws { try engine.start() }

    func play(_ pulse: ControllerFeedbackPulse, intensity: Float) throws {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
        let event = CHHapticEvent(eventType: .hapticTransient, parameters: [
            .init(parameterID: .hapticIntensity, value: intensity),
            .init(parameterID: .hapticSharpness, value: pulse.sharpness)
        ], relativeTime: 0)
        let pattern = try CHHapticPattern(events: [event], parameters: [])
        let next = try engine.makePlayer(with: pattern)
        try next.start(atTime: CHHapticTimeImmediate)
        player = next
    }

    func stop() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
        engine.stop(completionHandler: nil)
    }
}
