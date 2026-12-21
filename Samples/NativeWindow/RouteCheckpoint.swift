import AegisAssets
import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import QuartzCore

/// Two fixed inspection points on the outbound leg. The objective is to reach x = 3.
struct RouteCheckpoint: Codable, Equatable {
    let tick: Int
    let player: SIMD3<Double>
    let sector: UInt64
    let reached: Bool

    static func decode(_ data: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.tick == 8 || value.tick == 16, value.sector == 1,
              value.player == [1e12 + 1 + Double(value.tick) / 8, -0.375, -1e12 - 5.75],
              value.reached == (value.tick == 16) else { throw CheckpointStore.Failure.invalid }
        return value
    }

    func report(_ pixels: Data) throws {
        let digest = SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        print("Checkpoint", getpid(), digest, String(decoding: try encoder.encode(self), as: UTF8.self))
    }

    enum Mode {
        case record(CheckpointStore)
        case restore(RouteCheckpoint)
        case measure(Comparison, CheckpointStore?)

        static func open(record: Bool) throws -> Self {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("aegis-route-disposable")
            if record {
                // Exclusive creation. Never overwrite a pre-existing slot.
                guard mkdir(directory.path, 0o700) == 0 else { throw CheckpointStore.Failure.unavailable }
                return .record(try CheckpointStore(directory: directory))
            }
            guard let data = try CheckpointStore(directory: directory).load() else { throw CheckpointStore.Failure.unavailable }
            return .restore(try RouteCheckpoint.decode(data))
        }
    }
}

extension RouteCheckpoint {
    /// Join the last confirmed drawable before submission with its immediate
    /// successor. Offscreen runs have no callback ordinals or display times.
    @MainActor final class Comparison {
        private struct Interval: Encodable {
            let tick: Int
            let saving: Bool
            let submitMS, wallMS: Double
            let first, second: Int?
            let presentedMS: Double?
        }
        private var intervals: [Interval] = []
        private var control: [(RouteCheckpoint, Data)] = []
        private var start: (tick: Int, wall: Double, submission: Double, ordinal: Int?, stamp: Double?)?
        private var ticket: EngineJobHandle<Void>?

        func begin(_ state: RouteCheckpoint, writer: CheckpointWriter?, display: RoutePresentation?) throws {
            guard start == nil else { throw RenderError.resources }
            if let ticket {
                guard let result = ticket.outcome else { throw CheckpointWriter.Failure.busy }
                try result.get()
            }
            let wall = CACurrentMediaTime()
            if let writer { ticket = try writer.submit(JSONEncoder().encode(state)) }
            let submission = writer == nil ? 0 : (CACurrentMediaTime() - wall) * 1000
            start = (state.tick, wall, submission, display?.count, display?.previous)
        }

        func nextFrame(tick: Int, display: RoutePresentation?) throws {
            guard let start else { return }
            let elapsed = (CACurrentMediaTime() - start.wall) * 1000
            guard tick == start.tick + 1 else { throw RenderError.resources }
            var gap: Double?
            if let display {
                guard let first = start.ordinal, first > 0, display.count == first + 1,
                      let stamp = start.stamp, stamp > 0, display.previous > stamp else {
                    throw RenderError.badCommand("Missing adjacent presentation timestamps")
                }
                gap = (display.previous - stamp) * 1000
            }
            intervals.append(Interval(tick: start.tick, saving: ticket != nil, submitMS: start.submission,
                wallMS: elapsed, first: start.ordinal, second: display?.count, presentedMS: gap))
            self.start = nil
        }

        func finish(_ saves: [(RouteCheckpoint, Data)], saving: Bool) async throws {
            guard saves.map({ $0.0.tick }) == [8, 16], start == nil else { throw RenderError.resources }
            if !saving {
                control = saves
                return
            }
            guard let ticket, control.count == saves.count else { throw RenderError.resources }
            try await ticket.value()
            for (reference, sample) in zip(control, saves) {
                guard reference.0 == sample.0, reference.1 == sample.1 else {
                    throw RenderError.badCommand("Autosave changed state or pixels")
                }
                try sample.0.report(sample.1)
            }
        }

        func report(visible: Bool) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            print("Autosave intervals", String(decoding: try encoder.encode(intervals), as: UTF8.self))
            guard intervals.map(\.tick) == [8, 16, 8, 16],
                  intervals.map(\.saving) == [false, false, true, true] else { throw RenderError.resources }
            for (baseline, save) in zip(intervals.prefix(2), intervals.suffix(2)) {
                guard save.submitMS <= 5 else { throw RenderError.badCommand("Autosave submission exceeded 5 ms") }
                if visible {
                    guard let a = baseline.presentedMS, let b = save.presentedMS,
                          baseline.first == save.first, max(a, b) <= 100, b - a <= 33.34 else {
                        throw RenderError.badCommand("Autosave presentation interval failed")
                    }
                }
            }
        }
    }
}
