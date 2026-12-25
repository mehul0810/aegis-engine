/// Stable slots for one simulation window. The host owns identity, state
/// and critical work. Only analytically catch-up-safe work may be staggered.
public struct PopulationCadence: Sendable {
    public struct Band: Sendable {
        public let count: Int
        public let interval: Int
        public init(count: Int, interval: Int) {
            self.count = count
            self.interval = interval
        }
    }

    public enum Failure: Error { case invalidPlan, insufficientBudget, invalidTick }
    private let bands: [Band]
    public let count: Int
    public let maximumDue: Int

    /// The first tick of every interval is its busiest phase. Refuse the
    /// whole plan if a caller cannot cover that phase without dropping work.
    public init(bands: [Band], budget: Int) throws {
        guard (1...16).contains(bands.count) else { throw Failure.invalidPlan }
        var total = 0, peak = 0
        for band in bands {
            guard (1...131072).contains(band.count), (1...3600).contains(band.interval),
                  band.count <= 131072 - total else { throw Failure.invalidPlan }
            total += band.count
            peak += 1 + (band.count - 1) / band.interval
        }
        guard peak <= budget else { throw Failure.insufficientBudget }
        self.bands = bands
        count = total
        maximumDue = peak
    }

    /// One-based absolute ticks. No scan of sleeping slots or per-call allocation.
    /// Visiting is stateless. Publish changes and advance the clock only on success.
    public func visit(at tick: UInt64, _ body: (Int) throws -> Void) throws {
        guard tick > 0 else { throw Failure.invalidTick }
        var first = 0
        for band in bands {
            let end = first + band.count
            var slot = first + Int((tick - 1) % UInt64(band.interval))
            while slot < end {
                try body(slot)
                slot += band.interval
            }
            first = end
        }
    }
}
