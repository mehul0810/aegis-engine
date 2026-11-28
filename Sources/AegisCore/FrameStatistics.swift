public struct FrameStatistics: Sendable {
    public let count: Int
    public let medianMilliseconds: Double
    public let p95Milliseconds: Double
    public let p99Milliseconds: Double
    public let maxMilliseconds: Double
    public let overBudget: Int

    public init?(milliseconds: [Double], budget: Double = 1000.0 / 30.0) {
        guard !milliseconds.isEmpty, budget.isFinite, budget > 0,
              milliseconds.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        let sorted = milliseconds.sorted()
        func closestRank(_ percentile: Double) -> Double {
            sorted[max(0, Int((Double(sorted.count) * percentile).rounded(.up)) - 1)]
        }
        count = sorted.count
        medianMilliseconds = closestRank(0.5)
        p95Milliseconds = closestRank(0.95)
        p99Milliseconds = closestRank(0.99)
        maxMilliseconds = sorted[sorted.count - 1]
        overBudget = sorted.filter { $0 > budget }.count
    }
}
