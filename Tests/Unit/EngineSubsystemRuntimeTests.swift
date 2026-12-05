import XCTest
@testable import AegisCore

final class EngineSubsystemRuntimeTests: XCTestCase {
    private enum StartFailure: Error { case expected }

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
        }
        XCTAssertEqual(events.values, ["+platform", "+renderer", "+audio", "-audio", "-renderer", "-platform"])
        XCTAssertEqual(runtime.state, .created)
        XCTAssertTrue(runtime.startedIdentifiers.isEmpty)

        try runtime.start()
        XCTAssertEqual(runtime.state, .running)
        XCTAssertEqual(events.values.suffix(3), ["+platform", "+renderer", "+audio"])
        runtime.shutdown()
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
