// The renderer selects at most two street walls plus one lintel (or one solid shell).
// Merge adjacent indices once, then split visible runs without per-frame allocation.
struct StreetFrontageSelection {
    static let partLimit = 3
    let runs: [Range<Int>]

    init?(indices: [Int], instanceCount: Int) {
        guard (1...Self.partLimit).contains(indices.count), instanceCount > 0,
              indices.allSatisfy({ (0..<instanceCount).contains($0) }) else { return nil }
        var merged: [Range<Int>] = []
        for index in indices {
            if let last = merged.last {
                guard index >= last.upperBound else { return nil }
                if index == last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<(index + 1)
                    continue
                }
            }
            merged.append(index..<(index + 1))
        }
        runs = merged
    }

    func forEach(in visible: Range<Int>, _ emit: (Range<Int>, Bool) -> Void) {
        var cursor = visible.lowerBound
        for selected in runs {
            let start = max(visible.lowerBound, selected.lowerBound)
            let end = min(visible.upperBound, selected.upperBound)
            guard start < end else { continue }
            if cursor < start { emit(cursor..<start, false) }
            emit(start..<end, true)
            cursor = end
        }
        if cursor < visible.upperBound { emit(cursor..<visible.upperBound, false) }
    }
}
