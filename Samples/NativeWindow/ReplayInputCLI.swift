import AegisCore
import Foundation

enum ReplayInputCLI {
    private enum Action: Hashable, Sendable {
        case movement
        case horizontal
    }

    private enum Failure: Error {
        case replayMismatch
    }

    static func run() throws -> String {
        let events: [ReplayInputBundle.InputEvent] = [
            .controllerConnection(tick: 1, device: 2, connected: true),
            .key(tick: 1, key: 7, down: true),
            .controllerButton(tick: 1, device: 2, code: 4, down: true),
            .key(tick: 1, key: 7, down: false),
            .controllerButton(tick: 1, device: 2, code: 4, down: false),
            .controllerAxis(tick: 1, device: 2, code: 0, value: -0.75),
            .controllerConnection(tick: 2, device: 2, connected: false)
        ]
        let bundle = try ReplayInputBundle(engineID: [UInt8](repeating: 1, count: 20),
            assetID: [UInt8](repeating: 2, count: 32), tickRate: 60, tickCount: 2,
            seed: 8, inputEvents: events)
        let bytes = bundle.encoded()
        guard String(decoding: bytes.prefix(8), as: UTF8.self) == "AEGRPL02" else {
            throw Failure.replayMismatch
        }
        let decoded = try ReplayInputBundle(data: bytes, expectedEngineID: bundle.engineID,
                                            expectedAssetID: bundle.assetID)
        let bindings = try ActionInput<Action>.Bindings([
            .init(.key(7), to: .movement),
            .init(.controllerButton(device: 2, code: 4), to: .movement),
            .init(.controllerAxis(device: 2, code: 0), to: .horizontal)
        ])

        func replay() throws -> [ActionInput<Action>.Snapshot] {
            var input = ActionInput(bindings: bindings)
            var cursor = ReplayInputBundle.Cursor(decoded)
            var snapshots: [ActionInput<Action>.Snapshot] = []
            while let snapshot = try cursor.advance(&input) { snapshots.append(snapshot) }
            return snapshots
        }

        let first = try replay()
        let second = try replay()
        guard first == second, first.count == 2,
              first[0].values == [.horizontal: -0.75],
              first[0].edges == [.pressed(.movement), .released(.movement), .pressed(.horizontal)],
              first[1].values.isEmpty, first[1].edges == [.released(.horizontal)] else {
            throw Failure.replayMismatch
        }
        return "Synthetic replay input check passed: version=2 ticks=2 mixedKeyboardController=true"
    }
}
