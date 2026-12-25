import AegisCore
@testable import AegisPlatform
import AppKit
import XCTest

@MainActor
final class NativeSceneInputTests: XCTestCase {
    func testRepeatedAxisSamplesPreserveTapAndRelease() {
        let source = NativeSceneInput()
        source.enqueue(.key(4, down: true))
        for _ in 0...NativeSceneInput.maximumPendingEvents {
            source.enqueue(.axis(device: 0, code: 1, value: 1))
        }
        source.enqueue(.axis(device: 0, code: 1, value: 0))
        source.enqueue(.key(4, down: false))
        XCTAssertEqual(source.overflowCount, 0)
        let events = source.drain()
        XCTAssertEqual(events.count, 4)
        guard case .key(4, false)? = events.last else { return XCTFail("lost key release") }
    }

    private enum Action: Hashable { case select, move }

    func testOrderedTapFocusAndDisconnectReplay() throws {
        func run() throws -> [ActionInput<Action>.Snapshot] {
            let source = NativeSceneInput()
            var actions = ActionInput<Action>(bindings: try .init([
                .init(.key(4), to: .select),
                .init(.controllerButton(device: 0, code: NativeControllerButton.south.rawValue), to: .select),
                .init(.controllerAxis(device: 0, code: NativeControllerAxis.leftX.rawValue), to: .move)
            ]), focused: false)
            source.enqueue(.focus(true))
            source.enqueue(.connected(0))
            source.enqueue(.key(4, down: true))
            source.enqueue(.key(4, down: false))
            source.enqueue(.button(device: 0, code: NativeControllerButton.south.rawValue, down: true))
            source.enqueue(.axis(device: 0, code: NativeControllerAxis.leftX.rawValue, value: 0.75))
            let first = try source.advance(&actions)
            source.enqueue(.disconnected(0))
            let disconnected = try source.advance(&actions)
            source.enqueue(.key(4, down: true))
            source.enqueue(.focus(false))
            source.enqueue(.key(4, down: true))
            let interrupted = try source.advance(&actions)
            return [first, disconnected, interrupted, try source.advance(&actions)]
        }
        let snapshots = try run()
        XCTAssertEqual(snapshots, try run())
        XCTAssertEqual(snapshots[0].edges, [.pressed(.select), .released(.select), .pressed(.select), .pressed(.move)])
        XCTAssertEqual(snapshots[1].edges, [.released(.select), .released(.move)])
        XCTAssertEqual(snapshots[2].edges, [.pressed(.select), .released(.select)])
        XCTAssertTrue(snapshots[3].values.isEmpty)
    }

    func testOverflowClearsHeldInputAndRestoresCurrentConnections() throws {
        let source = NativeSceneInput()
        var actions = ActionInput<Action>(bindings: try .init([
            .init(.key(3), to: .select),
            .init(.controllerAxis(device: 1, code: NativeControllerAxis.leftX.rawValue), to: .move)
        ]), focused: false)
        source.enqueue(.focus(true))
        source.enqueue(.connected(0))
        source.enqueue(.key(3, down: true))
        _ = try source.advance(&actions)
        for _ in 0...NativeSceneInput.maximumPendingEvents { source.enqueue(.key(4, down: true)) }
        source.enqueue(.disconnected(0))
        source.enqueue(.connected(1))
        let reset = try source.advance(&actions)
        XCTAssertEqual(source.overflowCount, 1)
        XCTAssertEqual(reset.edges, [.released(.select)])
        XCTAssertTrue(reset.values.isEmpty)
        source.enqueue(.axis(device: 0, code: NativeControllerAxis.leftX.rawValue, value: 1))
        source.enqueue(.axis(device: 1, code: NativeControllerAxis.leftX.rawValue, value: 0.5))
        let after = try source.advance(&actions)
        XCTAssertEqual(after.values, [.move: 0.5])
        XCTAssertEqual(after.edges, [.pressed(.move)])
    }

    func testStoppedSessionDropsPendingPressAndReleasesHeldAction() throws {
        let source = NativeSceneInput()
        var actions = ActionInput<Action>(bindings: try .init([
            .init(.key(1), to: .select), .init(.controllerButton(device: 0, code: 1), to: .move)
        ]))
        source.enqueue(.connected(0))
        source.enqueue(.key(1, down: true))
        _ = try source.advance(&actions)
        source.enqueue(.button(device: 0, code: 1, down: true))
        source.stop()
        let stopped = try source.advance(&actions)
        XCTAssertEqual(stopped.edges, [.released(.select)])
        source.enqueue(.focus(true))
        source.enqueue(.button(device: 0, code: 1, down: true))
        XCTAssertTrue(try source.advance(&actions).values.isEmpty)
    }

    func testRebindingResetsHeldStateAndRawDrainPreservesTap() throws {
        let source = NativeSceneInput()
        var actions = ActionInput<Action>(bindings: try .init([.init(.key(1), to: .select)]))
        source.enqueue(.key(1, down: true))
        _ = try source.advance(&actions)
        source.enqueue(.key(2, down: true))
        source.enqueue(.key(2, down: false))
        let replacement = try ActionInput<Action>.Bindings([.init(.key(2), to: .select)])
        let snapshot = try actions.advance(source.drain(), replacingBindings: replacement)
        XCTAssertEqual(snapshot.edges, [.released(.select), .pressed(.select), .released(.select)])
        XCTAssertTrue(source.drain().isEmpty)
    }

    func testQueueDropsNonfiniteAxisBeforeActionInputValidation() throws {
        let source = NativeSceneInput()
        var actions = ActionInput<Action>(bindings: try .init([]))
        source.enqueue(.axis(device: 0, code: 0, value: .nan))
        XCTAssertNoThrow(try source.advance(&actions))
    }

    func testNativeViewIgnoresRepeatsAndPreservesKeyTransitions() throws {
        let source = NativeSceneInput()
        let view = NativeSceneInputView(frame: .zero, device: nil)
        view.input = source
        var actions = ActionInput<Action>(bindings: try .init([.init(.key(0), to: .select)]))
        func key(_ type: NSEvent.EventType, repeated: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: 0, context: nil,
                                          characters: "a", charactersIgnoringModifiers: "a",
                                          isARepeat: repeated, keyCode: 0))
        }
        view.keyDown(with: try key(.keyDown))
        view.keyDown(with: try key(.keyDown, repeated: true))
        view.keyUp(with: try key(.keyUp))
        let snapshot = try source.advance(&actions)
        XCTAssertEqual(snapshot.edges, [.pressed(.select), .released(.select)])
        XCTAssertTrue(snapshot.values.isEmpty)
    }
    func testStopPreservesDisconnectEvenWhenPendingEventsAreDiscarded() throws {
        let source = NativeSceneInput()
        var actions = ActionInput<Action>(bindings: try .init([
            .init(.controllerButton(device: 0, code: 1), to: .move)
        ]))
        source.enqueue(.connected(0))
        source.enqueue(.button(device: 0, code: 1, down: true))
        XCTAssertEqual(try source.advance(&actions).edges, [.pressed(.move)])
        // Native state now knows the slot disconnected but the consumer has
        // not drained that event; stop discards the pending batch.
        source.enqueue(.disconnected(0))
        source.stop()
        XCTAssertEqual(try source.advance(&actions).edges, [.released(.move)])
        source.enqueue(.focus(true))
        source.enqueue(.button(device: 0, code: 1, down: true))
        XCTAssertTrue(try source.advance(&actions).values.isEmpty)
        // Only a new explicit connection can authorize fresh input.
        source.enqueue(.connected(0))
        source.enqueue(.button(device: 0, code: 1, down: true))
        XCTAssertEqual(try source.advance(&actions).edges, [.pressed(.move)])
    }

    func testStopAfterOverflowResetsDiscardedConnectionTransitions() throws {
        let source = NativeSceneInput()
        var actions = ActionInput<Action>(bindings: try .init([
            .init(.controllerButton(device: 1, code: 1), to: .move)
        ]))
        source.enqueue(.connected(1))
        _ = try source.advance(&actions)
        for _ in 0...NativeSceneInput.maximumPendingEvents { source.enqueue(.key(8, down: true)) }
        source.enqueue(.disconnected(1))
        source.stop()
        let reset = source.drain()
        XCTAssertEqual(reset.count, NativeSceneInput.maximumControllers + 1)
        _ = try actions.advance(reset)
        source.enqueue(.focus(true))
        source.enqueue(.button(device: 1, code: 1, down: true))
        XCTAssertTrue(try source.advance(&actions).values.isEmpty)
    }
}
