import AegisCore
import XCTest

final class ActionInputTests: XCTestCase {
    private enum Action: Hashable { case primary, horizontal }
    private typealias Input = ActionInput<Action>

    func testMultipleTapsRepeatsAndCatchUpTicks() throws {
        var input = Input(bindings: try .init([.init(.key(8), to: .primary)]))
        let first = try input.advance([
            .key(8, down: true), .key(8, down: true), .key(8, down: false),
            .key(8, down: true), .key(8, down: false), .key(8, down: true)
        ])
        XCTAssertEqual(first.edges, [.pressed(.primary), .released(.primary), .pressed(.primary),
                                     .released(.primary), .pressed(.primary)])
        let held = try input.advance([])
        XCTAssertEqual(held.values, [.primary: 1])
        XCTAssertEqual(held.edges, [])
        XCTAssertEqual(try input.advance([.key(8, down: false)]).edges, [.released(.primary)])
        XCTAssertEqual(first.values, [.primary: 1])
    }

    func testFocusLossClearsAllDevicesAndReplayMatchesEveryTick() throws {
        let bindings = try Input.Bindings([.init(.key(1), to: .primary),
                                           .init(.controllerAxis(device: 0, code: 1), to: .horizontal)])
        let ticks: [[ActionInputEvent]] = [
            [.connected(0), .key(1, down: true), .axis(device: 0, code: 1, value: -0.75)],
            [.focus(false), .focus(false), .key(1, down: true), .axis(device: 0, code: 1, value: 1)],
            [.key(1, down: false), .focus(true)], [],
            [.key(1, down: true), .key(1, down: false)]
        ]
        func replay() throws -> [Input.Snapshot] {
            var input = Input(bindings: bindings)
            return try ticks.map { try input.advance($0) }
        }
        let run = try replay()
        XCTAssertEqual(run, try replay())
        XCTAssertEqual(run.map(\.values), [[.primary: 1, .horizontal: -0.75], [:], [:], [:], [:]])
        XCTAssertEqual(run.map(\.edges), [[.pressed(.primary), .pressed(.horizontal)],
                                          [.released(.primary), .released(.horizontal)], [], [],
                                          [.pressed(.primary), .released(.primary)]])
    }

    func testDisconnectPreservesOtherSourcesAndRejectsLateSamples() throws {
        var input = Input(bindings: try .init([
            .init(.controllerButton(device: 1, code: 0), to: .primary),
            .init(.controllerAxis(device: 1, code: 0), to: .horizontal),
            .init(.controllerAxis(device: 2, code: 0), to: .horizontal),
            .init(.key(0), to: .primary)
        ]))
        let initial = try input.advance([
            .button(device: 1, code: 0, down: true), .connected(1), .connected(2),
            .key(0, down: true), .button(device: 1, code: 0, down: true),
            .axis(device: 1, code: 0, value: 1), .axis(device: 2, code: 0, value: -0.5)
        ])
        XCTAssertEqual(initial.edges, [.pressed(.primary), .pressed(.horizontal)])
        let disconnected = try input.advance([.disconnected(1), .disconnected(1),
                                             .axis(device: 1, code: 0, value: 1)])
        XCTAssertEqual(disconnected.edges, [])
        XCTAssertEqual(disconnected.values, [.horizontal: -0.5, .primary: 1])
        let cleared = try input.advance([.key(0, down: false), .disconnected(2), .connected(1)])
        XCTAssertEqual(cleared.values, [:])
        XCTAssertEqual(cleared.edges, [.released(.primary), .released(.horizontal)])
        XCTAssertEqual(try input.advance([.button(device: 1, code: 0, down: true)]).edges, [.pressed(.primary)])
    }

    func testPressBeforeFocusLossIsDeliveredOnceInThatTick() throws {
        var input = Input(bindings: try .init([.init(.key(1), to: .primary)]), focused: false)
        let interrupted = try input.advance([.key(1, down: true), .focus(true),
                                            .key(1, down: true), .focus(false), .key(1, down: true)])
        XCTAssertEqual(interrupted.edges, [.pressed(.primary), .released(.primary)])
        XCTAssertEqual(interrupted.values, [:])
        let resumed = try input.advance([.focus(true), .key(1, down: false)])
        XCTAssertEqual(resumed.edges, [])
        XCTAssertEqual(resumed.values, [:])
    }

    func testRebindingHeldControlReleasesBeforeUsingNewMapping() throws {
        var input = Input(bindings: try .init([.init(.key(9), to: .primary)]))
        _ = try input.advance([.key(9, down: true)])
        let replacement = try Input.Bindings([.init(.key(2), to: .primary)])
        let changed = try input.advance([.key(9, down: false), .key(9, down: true), .key(2, down: true)],
                                        replacingBindings: replacement)
        XCTAssertEqual(changed.edges, [.released(.primary), .pressed(.primary)])
        XCTAssertEqual(changed.values, [.primary: 1])
        XCTAssertEqual(try input.advance([]).edges, [])
    }

    func testAxisDeadZoneClampInversionAndStableTieBreak() throws {
        var input = Input(bindings: try .init([
            .init(.controllerAxis(device: 0, code: 4), to: .horizontal, inverted: true),
            .init(.key(0), to: .horizontal)
        ], deadZone: 0.25))
        _ = try input.advance([.connected(0)])
        func sample(_ value: Float) throws -> Input.Snapshot {
            try input.advance([.axis(device: 0, code: 4, value: value)])
        }
        XCTAssertEqual(try sample(-0.25).values, [:])
        let active = try sample(-0.5)
        XCTAssertEqual(active.values, [.horizontal: 0.5])
        XCTAssertEqual(active.edges, [.pressed(.horizontal)])
        XCTAssertEqual(try sample(0.25).edges, [.released(.horizontal)])
        _ = try input.advance([.key(0, down: true)])
        let tie = try sample(2)
        XCTAssertEqual(tie.values, [.horizontal: -1])
        XCTAssertEqual(tie.edges, [])
        let reversed = try sample(-2)
        XCTAssertEqual(reversed.values, [.horizontal: 1])
        XCTAssertEqual(reversed.edges, [])
    }

    func testInvalidBatchesLeaveHeldStateBindingsAndConnectionIntact() throws {
        let bindings = try Input.Bindings([.init(.controllerButton(device: 0, code: 1), to: .primary)])
        var input = Input(bindings: bindings)
        _ = try input.advance([.connected(0), .button(device: 0, code: 1, down: true)])
        let empty = try Input.Bindings([])
        for invalid in [Float.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try input.advance([.disconnected(0), .focus(false),
                                                    .axis(device: 0, code: 2, value: invalid)],
                                                   replacingBindings: empty)) {
                XCTAssertEqual($0 as? ActionInputError, .nonfiniteAxis)
            }
        }
        let atLimit = Array(repeating: ActionInputEvent.connected(0), count: Input.maximumEventsPerTick)
        XCTAssertThrowsError(try input.advance(atLimit + [.disconnected(0)], replacingBindings: empty)) {
            XCTAssertEqual($0 as? ActionInputError, .tooManyEvents)
        }
        let unchanged = try input.advance(atLimit)
        XCTAssertEqual(unchanged.values, [.primary: 1])
        XCTAssertEqual(unchanged.edges, [])
        XCTAssertEqual(try input.advance([.button(device: 0, code: 1, down: false)]).edges, [.released(.primary)])
    }

    func testBindingValidationAndLimit() throws {
        let bindings = (0..<Input.maximumBindings).map { Input.Binding(.key(UInt16($0)), to: .primary) }
        XCTAssertNoThrow(try Input.Bindings(bindings))
        XCTAssertThrowsError(try Input.Bindings(bindings + [bindings[0]])) {
            XCTAssertEqual($0 as? ActionInputError, .tooManyBindings)
        }
        XCTAssertThrowsError(try Input.Bindings([bindings[0], bindings[0]])) {
            XCTAssertEqual($0 as? ActionInputError, .duplicateControl)
        }
        for invalid in [Float.nan, .infinity, -0.01, 1] {
            XCTAssertThrowsError(try Input.Bindings([], deadZone: invalid)) {
                XCTAssertEqual($0 as? ActionInputError, .invalidDeadZone)
            }
        }
    }
}
