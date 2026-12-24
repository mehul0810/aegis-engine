import AegisCore
import Foundation

/// Compiled only by the disposable public-product preflight. The normal package
/// keeps its older engine pin. The parent supplies private, regular-file stdin.
enum DriveReplay {
    private enum Action: Sendable { case drive, enter }
    private enum Failure: Error { case invalid }
    private static let count = 417

    static func run(layout: StreetLayout) throws -> Int32 {
        guard CommandLine.arguments.count == 2 else { throw Failure.invalid }
        let mode = CommandLine.arguments[1]
        guard ["record", "check", "miss-throttle"].contains(mode) else { throw Failure.invalid }
        let input = try ReplayInputBundle(engineID: ProbeIdentity.engine, assetID: ProbeIdentity.fixture,
            tickRate: 60, tickCount: UInt32(count), seed: 0, inputEvents: [
                .key(tick: 1, key: 7, down: true), .key(tick: 46, key: 7, down: false),
                .key(tick: 46, key: 8, down: true), .key(tick: 58, key: 8, down: false),
                .controllerConnection(tick: 58, device: 1, connected: true),
                .controllerAxis(tick: 58, device: 1, code: 0, value: 1)
            ])
        let reference = try ReplayTimeline(input: input, maximumElapsedMicroseconds: 90_000,
            maximumSteps: 2, elapsedMicroseconds: Array(repeating: 16_667, count: count))
        let expected: ReplaySession?
        if mode == "record" {
            expected = nil
        } else {
            let file = FileHandle.standardInput
            let size = try file.seekToEnd()
            guard size > 0, size <= ReplaySession.maximumEncodedBytes else { throw Failure.invalid }
            try file.seek(toOffset: 0)
            guard let bytes = try file.read(upToCount: Int(size) + 1), bytes.count == size else { throw Failure.invalid }
            let session = try ReplaySession(data: bytes, expectedEngineID: ProbeIdentity.engine,
                                            expectedAssetID: ProbeIdentity.fixture)
            let saved = session.timeline
            guard saved.input.encoded() == input.encoded(), saved.frames == reference.frames,
                  saved.maximumElapsedMicroseconds == reference.maximumElapsedMicroseconds,
                  saved.maximumSteps == reference.maximumSteps else { throw Failure.invalid }
            expected = session
        }

        let bindings = try ActionInput<Action>.Bindings([
            .init(.key(7), to: .drive), .init(.key(8), to: .enter),
            .init(.controllerAxis(device: 1, code: 0), to: .drive)
        ])
        var simulation = StreetSimulation(layout: layout)
        var points = [ReplayStateCheckpoint]()
        var arrival: UInt32?
        try (expected?.timeline ?? reference).play(bindings: bindings) { tick, _, snapshot in
            let throttle = mode == "miss-throttle" && tick == 58 ? 0 : snapshot.values[.drive] ?? 0
            let controls = Controls(throttle: throttle, interact: snapshot.values[.enter] != nil)
            var accepted = 0
            simulation.advance(elapsed: StreetSimulation.fixedStep, controls: controls) { _ in accepted += 1 }
            guard accepted == 1 else { throw Failure.invalid }
            let state = simulation.snapshot
            if state.goalReached && arrival == nil { arrival = tick }
            points.append(.init(tick: tick, subsystem: "driving", value: state.driving ? 1 : 0))
            points.append(.init(tick: tick, subsystem: "objective", value: state.goalReached ? 1 : 0))
            points.append(.init(tick: tick, subsystem: "player", value: Int64(state.player.position.y.bitPattern)))
            points.append(.init(tick: tick, subsystem: "vehicle", value: Int64(state.car.position.y.bitPattern)))
        }
        if let expected {
            guard expected.checkpoints.elementsEqual(points, by: { $0.tick == $1.tick && $0.subsystem == $1.subsystem })
            else { throw Failure.invalid }
            let result = try expected.compare(actual: points)
            print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
            return result.first == nil ? 0 : 2
        }
        guard arrival == 208, simulation.snapshot.driving, simulation.snapshot.goalReached,
              abs(simulation.snapshot.player.position.y - 4.525) < 0.001,
              abs(simulation.snapshot.car.position.y + 23.65) < 0.001 else { throw Failure.invalid }
        let session = try ReplaySession(timeline: reference, checkpoints: points)
        try FileHandle.standardOutput.write(contentsOf: session.encoded())
        return 0
    }
}
