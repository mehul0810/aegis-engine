import CryptoKit
import Foundation

/// One bounded schedule for recording and replaying the same fixed-step decisions.
/// Frame numbers are one-based advances, including advances with zero accepted ticks.
public struct ReplayTimeline: Sendable {
    public struct Frame: Codable, Equatable, Sendable {
        public let elapsedMicroseconds: UInt32
        public let lastTick: UInt32
        public let clampDroppedSeconds: Double
        public let stepDroppedSeconds: Double
    }

    public let input: ReplayInputBundle
    public let maximumElapsedMicroseconds: UInt32
    public let maximumSteps: Int
    public let frames: [Frame]
    public static let maximumFrames = 4096

    public init(input: ReplayInputBundle, maximumElapsedMicroseconds: UInt32, maximumSteps: Int,
                elapsedMicroseconds: [UInt32]) throws {
        guard (1...1_000_000).contains(maximumElapsedMicroseconds), (1...64).contains(maximumSteps),
              (1...Self.maximumFrames).contains(elapsedMicroseconds.count),
              let configuration = FixedStepClock.Configuration(
                stepIntervalSeconds: 1 / Double(input.tickRate),
                maximumElapsedPerAdvance: Double(maximumElapsedMicroseconds) / 1_000_000,
                maximumStepsPerAdvance: maximumSteps) else { throw ReplayInputBundle.Failure.bounds }
        var clock = FixedStepClock(configuration: configuration)
        var tick: UInt32 = 0
        var frames: [Frame] = []
        for elapsed in elapsedMicroseconds {
            guard elapsed <= 10_000_000 else { throw ReplayInputBundle.Failure.bounds }
            let result = clock.advance(elapsedSeconds: Double(elapsed) / 1_000_000)
            tick += UInt32(result.fixedSteps)
            guard result.status == .advanced, tick <= input.tickCount else { throw ReplayInputBundle.Failure.malformed }
            frames.append(Frame(elapsedMicroseconds: elapsed, lastTick: tick,
                                clampDroppedSeconds: result.frameClampDroppedSeconds,
                                stepDroppedSeconds: result.stepLimitDroppedSeconds))
        }
        guard tick == input.tickCount else { throw ReplayInputBundle.Failure.malformed }
        self.input = input
        self.maximumElapsedMicroseconds = maximumElapsedMicroseconds
        self.maximumSteps = maximumSteps
        self.frames = frames
    }

    /// Each pass starts disconnected with a new cursor. The caller owns the initial simulation state.
    public func play<Action: Hashable & Sendable>(
        bindings: ActionInput<Action>.Bindings,
        step: (_ tick: UInt32, _ frame: Int, _ snapshot: ActionInput<Action>.Snapshot) throws -> Void
    ) throws {
        var actions = ActionInput(bindings: bindings)
        var cursor = ReplayInputBundle.Cursor(input)
        for (index, frame) in frames.enumerated() {
            while cursor.nextTick <= frame.lastTick {
                let tick = cursor.nextTick
                guard let snapshot = try cursor.advance(&actions) else { throw ReplayInputBundle.Failure.malformed }
                try step(tick, index + 1, snapshot)
            }
        }
    }
}

/// Opt-in defect record. The inner input retains its original V1 or V2 encoding.
public struct ReplaySession: Sendable {
    public struct Report: Encodable, Sendable {
        public let schemaVersion = 1
        public let status: String
        public let frame: Int?
        public let first: ReplayCheckpointDivergence?
        public let expectedCount: Int
        public let actualCount: Int
    }

    public let timeline: ReplayTimeline
    public let checkpoints: [ReplayStateCheckpoint]
    public static let maximumEncodedBytes = 2 * 1024 * 1024

    public init(timeline: ReplayTimeline, checkpoints: [ReplayStateCheckpoint]) throws {
        try ReplayCheckpointComparator.validate(checkpoints)
        guard checkpoints.last?.tick == timeline.input.tickCount else { throw ReplayInputBundle.Failure.malformed }
        self.timeline = timeline
        self.checkpoints = checkpoints
    }

    public func compare(actual: [ReplayStateCheckpoint]) throws -> Report {
        let comparison = try ReplayCheckpointComparator.compare(expected: checkpoints, actual: actual)
        guard (actual.last?.tick ?? 0) <= timeline.input.tickCount else { throw ReplayInputBundle.Failure.bounds }
        switch comparison {
        case .matched:
            return Report(status: "matched", frame: nil, first: nil,
                          expectedCount: checkpoints.count, actualCount: actual.count)
        case .diverged(let first):
            guard let index = timeline.frames.firstIndex(where: { $0.lastTick >= first.tick }) else {
                throw ReplayInputBundle.Failure.malformed
            }
            return Report(status: "diverged", frame: index + 1, first: first,
                          expectedCount: checkpoints.count, actualCount: actual.count)
        }
    }

    private struct Payload: Codable {
        let input: Data
        let maximumElapsedMicroseconds: UInt32
        let maximumSteps: Int
        let frames: [ReplayTimeline.Frame]
        let checkpoints: [ReplayStateCheckpoint]

        init(session: ReplaySession) {
            input = session.timeline.input.encoded()
            maximumElapsedMicroseconds = session.timeline.maximumElapsedMicroseconds
            maximumSteps = session.timeline.maximumSteps
            frames = session.timeline.frames
            checkpoints = session.checkpoints
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            // Check both counts before materializing either typed array.
            let frameList = try fields.nestedUnkeyedContainer(forKey: .frames)
            let checkpointList = try fields.nestedUnkeyedContainer(forKey: .checkpoints)
            guard let frameCount = frameList.count, frameCount <= ReplayTimeline.maximumFrames,
                  let checkpointCount = checkpointList.count,
                  checkpointCount <= ReplayCheckpointComparator.maximumCheckpoints else {
                throw ReplayInputBundle.Failure.bounds
            }
            input = try fields.decode(Data.self, forKey: .input)
            maximumElapsedMicroseconds = try fields.decode(UInt32.self, forKey: .maximumElapsedMicroseconds)
            maximumSteps = try fields.decode(Int.self, forKey: .maximumSteps)
            frames = try fields.decode([ReplayTimeline.Frame].self, forKey: .frames)
            checkpoints = try fields.decode([ReplayStateCheckpoint].self, forKey: .checkpoints)
        }
    }

    private static let magic = Data("AEGSES01".utf8)

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Self.magic
        data.append(try encoder.encode(Payload(session: self)))
        guard data.count <= Self.maximumEncodedBytes - 32 else { throw ReplayInputBundle.Failure.bounds }
        data.append(contentsOf: SHA256.hash(data: data))
        return data
    }

    public init(data: Data, expectedEngineID: [UInt8], expectedAssetID: [UInt8]) throws {
        guard data.count <= Self.maximumEncodedBytes, data.count > Self.magic.count + 32,
              data.starts(with: Self.magic),
              SHA256.hash(data: data.dropLast(32)).elementsEqual(data.suffix(32)) else {
            throw ReplayInputBundle.Failure.malformed
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data.dropFirst(Self.magic.count).dropLast(32))
        let input = try ReplayInputBundle(data: payload.input, expectedEngineID: expectedEngineID,
                                          expectedAssetID: expectedAssetID)
        let timeline = try ReplayTimeline(input: input, maximumElapsedMicroseconds: payload.maximumElapsedMicroseconds,
                                          maximumSteps: payload.maximumSteps,
                                          elapsedMicroseconds: payload.frames.map(\.elapsedMicroseconds))
        guard timeline.frames == payload.frames else { throw ReplayInputBundle.Failure.incompatible }
        try self.init(timeline: timeline, checkpoints: payload.checkpoints)
        // Reject extra fields, ambiguous keys and noncanonical/trailing payloads.
        guard try encoded() == data else { throw ReplayInputBundle.Failure.malformed }
    }
}
