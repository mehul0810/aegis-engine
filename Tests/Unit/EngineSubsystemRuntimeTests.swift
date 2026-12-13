import XCTest
import Foundation
@testable import AegisCore

final class EngineSubsystemRuntimeTests: XCTestCase {
    private enum StartFailure: Error { case expected }

    func testNestedLifecycleCallsCannotInterruptStartupRollbackOrStop() throws {
        // Calls stay on the graph's single executor. Bound recursion even without the guard.
        final class Owner: @unchecked Sendable { weak var graph: EngineSubsystemRuntime? }
        let owner = Owner()
        let events = EventLog()
        let attemptNestedStart = LockedFlag(true)
        let failOnce = LockedFlag(true)
        let graph = try EngineSubsystemRuntime([
            subsystem("base", events: events),
            EngineSubsystem(identifier: "child", dependencies: ["base"], start: {
                events.append("+child")
                if attemptNestedStart.takeIfSet() {
                    XCTAssertThrowsError(try owner.graph?.start()) { error in
                        XCTAssertEqual(error as? EngineSubsystemLifecycleError,
                                       .invalidState(operation: .start, currentState: .created))
                    }
                }
                owner.graph?.shutdown()
                if failOnce.takeIfSet() { throw StartFailure.expected }
            }, stop: {
                events.append("begin-child-stop")
                owner.graph?.shutdown()
                events.append("end-child-stop")
            })
        ])
        owner.graph = graph
        let cycle = ["+base", "+child", "begin-child-stop", "end-child-stop", "-base"]
        XCTAssertThrowsError(try graph.start())
        XCTAssertEqual(graph.state, .created)
        XCTAssertEqual(events.values, cycle)
        try graph.start()
        XCTAssertEqual(graph.startedIdentifiers, ["base", "child"])
        graph.shutdown()
        XCTAssertEqual(graph.state, .stopped)
        XCTAssertEqual(events.values, cycle + cycle)
    }

    func testStartsDependenciesFirstAndStopsInReverseOrder() throws {
        let events = EventLog()
        let runtime = try EngineSubsystemRuntime([
            subsystem("render", dependencies: ["platform"], events: events),
            subsystem("audio", dependencies: ["platform"], events: events),
            subsystem("platform", events: events)
        ])

        try runtime.start()
        XCTAssertEqual(events.values, ["+platform", "+render", "+audio"])
        XCTAssertEqual(runtime.startedIdentifiers, ["platform", "render", "audio"])
        XCTAssertEqual(runtime.state, .running)

        runtime.shutdown()
        runtime.shutdown()
        XCTAssertEqual(events.values, ["+platform", "+render", "+audio", "-audio", "-render", "-platform"])
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertTrue(runtime.startedIdentifiers.isEmpty)
    }

    func testFailedStartCleansUpPartialSubsystemThenRollsBackAndCanRetry() throws {
        let events = EventLog()
        let shouldFail = LockedFlag(true)
        let runtime = try EngineSubsystemRuntime([
            subsystem("renderer", dependencies: ["platform"], events: events),
            EngineSubsystem(identifier: "audio", dependencies: ["platform"], start: {
                events.append("+audio")
                if shouldFail.takeIfSet() { throw StartFailure.expected }
            }, stop: { events.append("-audio") }),
            subsystem("platform", events: events)
        ])

        XCTAssertThrowsError(try runtime.start()) { error in
            let failure = error as? EngineSubsystemStartFailure
            XCTAssertEqual(failure?.subsystemIdentifier, "audio")
            XCTAssertEqual(failure?.underlyingError as? StartFailure, .expected)
            XCTAssertEqual(failure?.rolledBackSubsystems, ["audio", "renderer", "platform"])
            XCTAssertEqual(failure?.receipt, runtime.lastStartFailureReceipt)
        }
        XCTAssertEqual(events.values, ["+platform", "+renderer", "+audio", "-audio", "-renderer", "-platform"])
        XCTAssertEqual(runtime.state, .created)
        XCTAssertTrue(runtime.startedIdentifiers.isEmpty)

        try runtime.start()
        XCTAssertEqual(runtime.state, .running)
        XCTAssertEqual(runtime.lastStartFailureReceipt?.failedSubsystem, "audio")
        XCTAssertEqual(events.values.suffix(3), ["+platform", "+renderer", "+audio"])
        runtime.shutdown()
        XCTAssertEqual(runtime.lastStartFailureReceipt?.rollbackOrder, ["audio", "renderer", "platform"])
    }

    func testReceiptsBoundedAndRedactedForFailureAtEveryStartupStage() throws {
        struct SensitiveError: Error, CustomStringConvertible {
            var description: String { "private-user-path-and-secret" }
        }
        let count = EngineSubsystemRuntime.maximumSubsystems
        let names = (0..<count).map { "s\($0)" + String(repeating: "x", count: 61 - String($0).count) }
        for failed in names.indices {
            let log = EventLog()
            let shouldFail = LockedFlag(true)
            let graph = try EngineSubsystemRuntime(names.enumerated().map { index, name in
                EngineSubsystem(identifier: name, dependencies: index == 0 ? [] : [names[index - 1]],
                    start: {
                        log.append("+" + name)
                        if index == failed && shouldFail.takeIfSet() { throw SensitiveError() }
                    }, stop: { log.append("-" + name) })
            })
            XCTAssertThrowsError(try graph.start()) { error in
                let receipt = (error as? EngineSubsystemStartFailure)?.receipt
                XCTAssertEqual(receipt, graph.lastStartFailureReceipt)
                XCTAssertEqual(receipt?.schemaVersion, 1)
                XCTAssertEqual(receipt?.failedSubsystem, names[failed])
                XCTAssertEqual(receipt?.rollbackOrder, Array(names[0...failed].reversed()))
                XCTAssertEqual(receipt?.outcome, .rollbackHooksReturned)
            }
            let receipt = try XCTUnwrap(graph.lastStartFailureReceipt)
            let json = try JSONEncoder().encode(receipt)
            XCTAssertLessThan(json.count, 5_000)
            XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("private-user-path-and-secret"))
            XCTAssertEqual(Array(log.values.suffix(failed + 1)), names[0...failed].reversed().map { "-" + $0 })
            XCTAssertEqual(graph.state, .created)
            try graph.start()
            XCTAssertEqual(graph.lastStartFailureReceipt, receipt)
            graph.shutdown()
        }
    }

    func testRejectsInvalidGraphsBeforeRunningAnySubsystem() {
        let events = EventLog()
        XCTAssertThrowsError(try EngineSubsystemRuntime([
            subsystem("same", events: events), subsystem("same", events: events)
        ])) { XCTAssertEqual($0 as? EngineSubsystemConfigurationError, .duplicateIdentifier("same")) }
        XCTAssertThrowsError(try EngineSubsystemRuntime([
            subsystem("render", dependencies: ["missing"], events: events)
        ])) {
            XCTAssertEqual($0 as? EngineSubsystemConfigurationError,
                           .unknownDependency(subsystem: "render", dependency: "missing"))
        }
        XCTAssertThrowsError(try EngineSubsystemRuntime([
            subsystem("a", dependencies: ["b"], events: events),
            subsystem("b", dependencies: ["a"], events: events)
        ])) {
            XCTAssertEqual($0 as? EngineSubsystemConfigurationError, .dependencyCycle(["a", "b"]))
        }
        XCTAssertThrowsError(try EngineSubsystemRuntime([
            subsystem("bad id", events: events)
        ])) { XCTAssertEqual($0 as? EngineSubsystemConfigurationError, .invalidIdentifier("bad id")) }
        XCTAssertTrue(events.values.isEmpty)
    }

    func testBoundsGraphSizeAndLifecycleTransitions() throws {
        XCTAssertThrowsError(try EngineSubsystemRuntime([])) {
            XCTAssertEqual($0 as? EngineSubsystemConfigurationError, .invalidCapacity)
        }
        let oversized = (0...EngineSubsystemRuntime.maximumSubsystems).map {
            subsystem("s\($0)", events: EventLog())
        }
        XCTAssertThrowsError(try EngineSubsystemRuntime(oversized)) {
            XCTAssertEqual($0 as? EngineSubsystemConfigurationError,
                           .tooManySubsystems(limit: EngineSubsystemRuntime.maximumSubsystems))
        }

        let runtime = try EngineSubsystemRuntime([subsystem("core", events: EventLog())])
        try runtime.start()
        XCTAssertThrowsError(try runtime.start())
        runtime.shutdown()
        XCTAssertThrowsError(try runtime.start())
    }

    private func subsystem(_ id: String, dependencies: [String] = [], events: EventLog) -> EngineSubsystem {
        EngineSubsystem(identifier: id, dependencies: dependencies,
                        start: { events.append("+\(id)") }, stop: { events.append("-\(id)") })
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
        func append(_ value: String) { lock.lock(); defer { lock.unlock() }; storage.append(value) }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        func takeIfSet() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let old = value
            value = false
            return old
        }
    }
}
