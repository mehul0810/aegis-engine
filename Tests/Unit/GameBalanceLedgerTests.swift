import AegisCore
import XCTest

final class GameBalanceLedgerTests: XCTestCase {
    func testAtomicTransferAndRetryProtection() throws {
        var ledger = try GameBalanceLedger<Int>(capacity: 3)
        try ledger.create(2)
        try ledger.create(1)
        try ledger.create(3)
        try ledger.setBalance(100, for: 1, expectedRevision: ledger.revision)
        let revision = ledger.revision
        XCTAssertThrowsError(try ledger.transfer([
            .init(from: 1, to: 2, amount: 50), .init(from: 1, to: 3, amount: 51)
        ], expectedRevision: revision))
        XCTAssertEqual(ledger.revision, revision)
        XCTAssertEqual(ledger.balance(of: 1), 100)
        XCTAssertEqual(ledger.balance(of: 2), 0)
        try ledger.transfer([.init(from: 1, to: 2, amount: 50)], expectedRevision: revision)
        XCTAssertThrowsError(try ledger.transfer([.init(from: 1, to: 2, amount: 50)], expectedRevision: revision))
        XCTAssertEqual(ledger.snapshot().map(\.account), [1, 2, 3])
        XCTAssertEqual(ledger.snapshot().map(\.balance), [50, 50, 0])
        XCTAssertThrowsError(try ledger.remove(1))
    }

    func testOverflowAndInvalidOperationsDoNotMutate() throws {
        var ledger = try GameBalanceLedger<String>(capacity: 2)
        try ledger.create("a")
        try ledger.create("b")
        try ledger.setBalance(1, for: "a", expectedRevision: ledger.revision)
        try ledger.setBalance(.max, for: "b", expectedRevision: ledger.revision)
        let old = ledger.snapshot()
        let revision = ledger.revision
        XCTAssertThrowsError(try ledger.transfer([.init(from: "a", to: "b", amount: 1)], expectedRevision: revision))
        XCTAssertThrowsError(try ledger.transfer([.init(from: "a", to: "a", amount: 1)], expectedRevision: revision))
        XCTAssertThrowsError(try ledger.transfer([.init(from: "a", to: "c", amount: 1)], expectedRevision: revision))
        XCTAssertEqual(ledger.snapshot(), old)
        XCTAssertEqual(ledger.revision, revision)
        XCTAssertThrowsError(try ledger.create("c"))
    }
}
