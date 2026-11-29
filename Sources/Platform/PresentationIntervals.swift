import Foundation

// The drawable callback can arrive off the main thread and in a different order from submission.
// Store by submission order, and do not bridge gaps when calculating intervals.
final class PresentationIntervals: @unchecked Sendable {
    static let limit = 10_000
    private let lock = NSLock()
    private var timestamps: [Double?] = []
    private var excluded = 0
    private var finished = false

    func submit() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        guard timestamps.count < Self.limit else {
            excluded = excluded == Int.max ? Int.max : excluded + 1
            return nil
        }
        timestamps.append(nil)
        return timestamps.count - 1
    }

    func presented(_ timestamp: Double, at index: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, timestamps.indices.contains(index), timestamps[index] == nil else { return }
        timestamps[index] = timestamp
    }

    struct Capture {
        let intervals: [Double]
        let submitted: Int
        let missing: Int
        let invalid: Int
        let invalidPairs: Int
        let excluded: Int
    }

    func finish() -> Capture? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        finished = true
        let missing = timestamps.filter { $0 == nil }.count
        let invalid = timestamps.compactMap { $0 }.filter { !$0.isFinite || $0 <= 0 }.count
        var intervals: [Double] = []
        var invalidPairs = 0
        if timestamps.count > 1 {
            for index in 1..<timestamps.count {
                guard let previous = timestamps[index - 1], let current = timestamps[index],
                      previous.isFinite, current.isFinite, previous > 0, current > 0 else { continue }
                let milliseconds = (current - previous) * 1000
                // A bounded textual representation also keeps the output under the analyzer's 1 MiB limit.
                guard milliseconds.isFinite, milliseconds >= 0.000_000_000_000_000_01,
                      milliseconds <= 3_600_000 else {
                    invalidPairs += 1
                    continue
                }
                intervals.append(milliseconds)
            }
        }
        return Capture(intervals: intervals, submitted: timestamps.count, missing: missing,
                       invalid: invalid, invalidPairs: invalidPairs, excluded: excluded)
    }
}
