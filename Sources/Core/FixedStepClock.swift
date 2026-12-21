/// Accumulates elapsed seconds into a game-selected fixed simulation step.
///
/// Each update performs no more than the configured number of steps. Time omitted by the
/// elapsed-time clamp or step-work limit is returned to the caller for diagnostics or policy.
/// This clock does not choose a game's simulation rate or overload policy.
public struct FixedStepClock: Equatable, Sendable {
    public struct Configuration: Equatable, Sendable {
        public let stepIntervalSeconds: Double
        public let maximumElapsedPerAdvance: Double
        public let maximumStepsPerAdvance: Int

        /// A sample-friendly setting, not an engine-wide simulation requirement.
        public static let default60Hz = Configuration(
            uncheckedStepIntervalSeconds: 1.0 / 60.0,
            maximumElapsedPerAdvance: 0.10,
            maximumStepsPerAdvance: 6
        )

        public init?(stepIntervalSeconds: Double,
                     maximumElapsedPerAdvance: Double,
                     maximumStepsPerAdvance: Int) {
            guard stepIntervalSeconds.isFinite, stepIntervalSeconds > 0,
                  maximumElapsedPerAdvance.isFinite, maximumElapsedPerAdvance > 0,
                  maximumStepsPerAdvance > 0
            else { return nil }
            self.init(uncheckedStepIntervalSeconds: stepIntervalSeconds,
                      maximumElapsedPerAdvance: maximumElapsedPerAdvance,
                      maximumStepsPerAdvance: maximumStepsPerAdvance)
        }

        private init(uncheckedStepIntervalSeconds stepIntervalSeconds: Double,
                     maximumElapsedPerAdvance: Double,
                     maximumStepsPerAdvance: Int) {
            self.stepIntervalSeconds = stepIntervalSeconds
            self.maximumElapsedPerAdvance = maximumElapsedPerAdvance
            self.maximumStepsPerAdvance = maximumStepsPerAdvance
        }
    }

    public enum AdvanceStatus: Equatable, Sendable {
        case advanced
        case invalidElapsed
        case accumulatorOverflow
    }

    public struct Advance: Equatable, Sendable {
        public let status: AdvanceStatus
        public let fixedSteps: Int
        public let interpolationAlpha: Double
        public let frameClampDroppedSeconds: Double
        public let stepLimitDroppedSeconds: Double
        public let accumulatorOverflowDroppedSeconds: Double
    }

    public let configuration: Configuration
    private(set) var accumulatedSeconds: Double = 0

    public init(configuration: Configuration = .default60Hz) {
        self.configuration = configuration
    }

    init?(configuration: Configuration, remainder: Double) {
        guard remainder.isFinite, remainder.sign == .plus, remainder < configuration.stepIntervalSeconds
        else { return nil }
        self.configuration = configuration
        accumulatedSeconds = remainder
    }

    public var interpolationAlpha: Double {
        accumulatedSeconds / configuration.stepIntervalSeconds
    }

    /// Adds elapsed time and returns the bounded number of fixed updates due.
    /// Invalid or unrepresentable elapsed values leave the accumulator unchanged.
    public mutating func advance(elapsedSeconds: Double) -> Advance {
        guard elapsedSeconds.isFinite, elapsedSeconds >= 0 else {
            return result(status: .invalidElapsed, steps: 0,
                          frameDropped: 0, stepDropped: 0)
        }

        let accepted = min(elapsedSeconds, configuration.maximumElapsedPerAdvance)
        let frameDropped = elapsedSeconds - accepted
        let combined = accumulatedSeconds + accepted
        guard combined.isFinite else {
            return result(status: .accumulatorOverflow, steps: 0,
                          frameDropped: frameDropped, stepDropped: 0,
                          overflowDropped: accepted)
        }

        var remainder = combined
        var steps = 0
        while steps < configuration.maximumStepsPerAdvance,
              remainder >= configuration.stepIntervalSeconds {
            remainder -= configuration.stepIntervalSeconds
            steps += 1
        }

        var stepDropped = 0.0
        if remainder >= configuration.stepIntervalSeconds {
            let fractionalRemainder = remainder.truncatingRemainder(
                dividingBy: configuration.stepIntervalSeconds
            )
            stepDropped = remainder - fractionalRemainder
            remainder = fractionalRemainder
        }

        accumulatedSeconds = remainder
        return result(status: .advanced, steps: steps,
                      frameDropped: frameDropped, stepDropped: stepDropped,
                      overflowDropped: 0)
    }

    public mutating func reset() {
        accumulatedSeconds = 0
    }

    private func result(status: AdvanceStatus, steps: Int,
                        frameDropped: Double, stepDropped: Double,
                        overflowDropped: Double = 0) -> Advance {
        Advance(status: status, fixedSteps: steps,
                interpolationAlpha: interpolationAlpha,
                frameClampDroppedSeconds: frameDropped,
                stepLimitDroppedSeconds: stepDropped,
                accumulatorOverflowDroppedSeconds: overflowDropped)
    }
}
