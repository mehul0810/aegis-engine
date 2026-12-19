/// Game-authored recurring actions. IDs are opaque to the engine. Sampling
/// uses absolute simulation ticks so resuming never requires missed-tick replay.
public struct PopulationRoutine: Sendable {
    public struct Entry: Sendable {
        public let start: UInt64
        public let action: UInt64

        public init(start: UInt64, action: UInt64) {
            self.start = start
            self.action = action
        }
    }

    public struct Interruption: Sendable {
        public let action: UInt64
        public let priority: UInt8
        public let start: UInt64
        public let end: UInt64

        public init(action: UInt64, priority: UInt8, start: UInt64, end: UInt64) {
            self.action = action
            self.priority = priority
            self.start = start
            self.end = end
        }
    }

    public enum Failure: Error, Equatable { case invalidSchedule, invalidInterruption }
    private let period: UInt64
    private let entries: [Entry]

    public init(period: UInt64, entries: [Entry]) throws {
        guard period > 0, (1...64).contains(entries.count), entries.first?.start == 0,
              entries.allSatisfy({ $0.start < period }),
              zip(entries, entries.dropFirst()).allSatisfy({ $0.0.start < $0.1.start })
        else { throw Failure.invalidSchedule }
        self.period = period
        self.entries = entries
    }

    /// Active intervals include start and exclude end. Every interruption
    /// outranks the routine. Higher priority wins, then the lower action ID.
    public func action(at tick: UInt64, interruptions: [Interruption] = []) throws -> UInt64 {
        guard interruptions.count <= 16 else { throw Failure.invalidInterruption }
        var winner: Interruption?
        for event in interruptions {
            guard event.start < event.end else { throw Failure.invalidInterruption }
            guard event.start <= tick, tick < event.end else { continue }
            if let best = winner, best.priority > event.priority ||
                (best.priority == event.priority && best.action <= event.action) { continue }
            winner = event
        }
        if let winner { return winner.action }
        let phase = tick % period
        // The validated first entry always starts at zero.
        return entries.last(where: { $0.start <= phase })!.action
    }
}
