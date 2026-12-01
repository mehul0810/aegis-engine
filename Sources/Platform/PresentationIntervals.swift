import Foundation

// The drawable callback can arrive off the main thread and in a different order from submission.
// Store by submission order, and do not bridge gaps when calculating intervals.
final class PresentationIntervals: @unchecked Sendable {
    static let limit = 10_000
    private let lock = NSLock()
    enum RenderPath: Sendable {
        case currentOnly
        case temporal(paired: Bool)
    }

    private struct Sample {
        let timestamp: Double
        let width: Int
        let height: Int
        let renderPath: RenderPath
    }
    private struct Slot {
        let startsSegment: Bool
        var presentation: Sample?
    }
    private var samples: [Slot] = []
    private var received = 0
    private var excluded = 0
    private var finished = false

    var pendingCallbacks: Int {
        lock.lock()
        defer { lock.unlock() }
        return finished ? 0 : samples.count - received
    }

    func submit(startsSegment: Bool = false) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        guard samples.count < Self.limit else {
            excluded = excluded == Int.max ? Int.max : excluded + 1
            return nil
        }
        samples.append(Slot(startsSegment: startsSegment, presentation: nil))
        return samples.count - 1
    }

    func presented(_ timestamp: Double, at index: Int, width: Int, height: Int, renderPath: RenderPath = .currentOnly) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, samples.indices.contains(index), samples[index].presentation == nil else { return }
        samples[index].presentation = Sample(timestamp: timestamp, width: width, height: height, renderPath: renderPath)
        received += 1
    }

    struct Size: Equatable {
        let width: Int
        let height: Int
    }

    enum Dimensions: Equatable {
        case unavailable
        case fixed(Size)
        case incomplete(Size)
        case mixed(Size, Size, incomplete: Bool)
    }

    struct Capture {
        let intervals: [Double]
        let submitted: Int
        let missing: Int
        let invalid: Int
        let invalidPairs: Int
        let segmentBreaks: Int
        let excluded: Int
        let invalidDimensions: Int
        let temporalPresented: Int
        let temporalPairedPresented: Int
        let currentOnlyPresented: Int
        let dimensions: Dimensions

        var dimensionsDescription: String {
            func label(_ size: Size) -> String { "\(size.width) × \(size.height)" }
            switch dimensions {
            case .unavailable: return "unavailable"
            case let .fixed(size): return "fixed at \(label(size))"
            case let .incomplete(size): return "incomplete; observed \(label(size))"
            case let .mixed(first, other, incomplete):
                return "mixed; observed \(label(first)) and \(label(other))" + (incomplete ? "; incomplete" : "")
            }
        }
    }

    func finish() -> Capture? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        finished = true
        let completed = samples.compactMap(\.presentation)
        let missing = samples.count - completed.count
        let invalid = completed.filter { !$0.timestamp.isFinite || $0.timestamp <= 0 }.count
        var invalidDimensions = 0
        var temporalPresented = 0, temporalPairedPresented = 0, currentOnlyPresented = 0
        var first: Size?
        var other: Size?
        for sample in completed where sample.timestamp.isFinite && sample.timestamp > 0 {
            switch sample.renderPath {
            case .currentOnly: currentOnlyPresented += 1
            case let .temporal(paired):
                temporalPresented += 1
                if paired { temporalPairedPresented += 1 }
            }
            guard sample.width > 0, sample.height > 0 else {
                invalidDimensions += 1
                continue
            }
            let size = Size(width: sample.width, height: sample.height)
            if first == nil { first = size }
            else if size != first && other == nil { other = size }
        }
        var intervals: [Double] = []
        var invalidPairs = 0
        var segmentBreaks = 0
        if samples.count > 1 {
            for index in 1..<samples.count {
                if samples[index].startsSegment {
                    segmentBreaks += 1
                    continue
                }
                guard let previous = samples[index - 1].presentation?.timestamp,
                      let current = samples[index].presentation?.timestamp,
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
        let incomplete = missing > 0 || invalid > 0 || invalidPairs > 0 || excluded > 0 || segmentBreaks > 0
            || invalidDimensions > 0 || intervals.isEmpty
        let dimensions: Dimensions
        if let first, let other { dimensions = .mixed(first, other, incomplete: incomplete) }
        else if let first { dimensions = incomplete ? .incomplete(first) : .fixed(first) }
        else { dimensions = .unavailable }
        return Capture(intervals: intervals, submitted: samples.count, missing: missing,
                       invalid: invalid, invalidPairs: invalidPairs, segmentBreaks: segmentBreaks, excluded: excluded,
                       invalidDimensions: invalidDimensions, temporalPresented: temporalPresented,
                       temporalPairedPresented: temporalPairedPresented, currentOnlyPresented: currentOnlyPresented,
                       dimensions: dimensions)
    }
}
