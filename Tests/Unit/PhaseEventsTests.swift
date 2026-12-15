import AegisCore
import XCTest

final class PhaseEventsTests: XCTestCase {
    func testOrderingAtomicOverflowStaleAndReentry() throws {
        typealias Bus = PhaseEvents<UInt32>
        XCTAssertNil(Bus(maximumEvents: 1025, maximumReceivers: 1))
        let bus = try XCTUnwrap(Bus(maximumEvents: 2, maximumReceivers: 4))
        XCTAssertThrowsError(try bus.enqueue([1]))
        var trace: [UInt32] = []
        let late = try bus.subscribe(.presentation) { trace.append($0 + 30) }
        _ = try bus.subscribe(.physics) { [weak bus] value in
            trace.append(value)
            do { try bus?.flush(); XCTFail("Nested delivery") } catch {}
        }
        _ = try bus.subscribe(.gameplay) { trace.append($0 + 10) }
        _ = try bus.subscribe(.gameplay) { trace.append($0 + 20) }
        XCTAssertThrowsError(try bus.subscribe(.physics) { _ in })
        for _ in 0..<2 {
            trace.removeAll()
            try bus.enqueue([1])
            XCTAssertThrowsError(try bus.enqueue([2,3]))
            XCTAssertEqual(bus.count, 1)
            XCTAssertThrowsError(try bus.close())
            XCTAssertThrowsError(try bus.unsubscribe(late))
            try bus.enqueue([2])
            try bus.flush()
            XCTAssertEqual(trace, [1,2,11,21,12,22,31,32])
        }
        try bus.unsubscribe(late)
        _ = try bus.subscribe(.physics) { _ in }
        XCTAssertThrowsError(try bus.unsubscribe(late))
        try bus.close()
        XCTAssertThrowsError(try bus.enqueue([1]))
    }

    func testInvalidCompositionAndProviderLifetime() throws {
        typealias Rules = GameplayRules
        let rule = Rules.Rule(from: 1, input: 1, to: 1, action: 9, provider: 2)
        XCTAssertThrowsError(try Rules(version: 2, states: [1], start: 1, rules: [rule]))
        XCTAssertThrowsError(try Rules(version: 1, states: [1], start: 1, rules: [rule,rule])) {
            XCTAssertEqual($0 as? Rules.Failure, .duplicateTransition(1))
        }
        XCTAssertThrowsError(try Rules(version: 1, states: [1], start: 1, rules: Array(repeating: rule, count: 257)))
        XCTAssertThrowsError(try Rules(version: 1, states: [2], start: 2, rules: [rule])) {
            XCTAssertEqual($0 as? Rules.Failure, .invalidReference(0))
        }
        var rules = try Rules(version: 1, states: [1], start: 1, rules: [rule])
        XCTAssertThrowsError(try rules.setProvider(9, available: true))
        try rules.setProvider(2, available: true)
        XCTAssertEqual(try rules.advance(input: 1), 9)
        try rules.setProvider(2, available: false)
        XCTAssertThrowsError(try rules.advance(input: 1))
        XCTAssertEqual(rules.state, 1)
        rules.close()
        XCTAssertThrowsError(try rules.setProvider(2, available: true))
    }

    func testBoundedBatches() throws {
        let bus = try XCTUnwrap(PhaseEvents<UInt16>(maximumEvents: 64, maximumReceivers: 4))
        let batch = [UInt16](repeating: 1, count: 32)
        var count = 0
        for phase in [PhaseEvents<UInt16>.Phase.physics, .gameplay, .presentation, .presentation] {
            _ = try bus.subscribe(phase) { count += Int($0) }
        }
        var rules = try GameplayRules(version: 1, states: [1], start: 1,
            rules: (1...256).map { .init(from: 1, input: UInt16($0), to: 1, action: 1) })
        var times = [UInt64]()
        for _ in 0..<1000 {
            let start = DispatchTime.now().uptimeNanoseconds
            try bus.enqueue(batch)
            try bus.flush()
            _ = try rules.advance(input: 256)
            times.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        let tail = times.sorted()[989]
        print("Dispatch and rule p99 ns", tail, "logical bytes", bus.logicalStorageBytes, rules.logicalRuleBytes)
        XCTAssertEqual(count, 128000)
        XCTAssertLessThan(bus.logicalStorageBytes + rules.logicalRuleBytes, 65536)
        if ProcessInfo.processInfo.environment["AEGIS_MEASURE_RULES"] == "1" { XCTAssertLessThan(tail, 1000000) }
    }
}
