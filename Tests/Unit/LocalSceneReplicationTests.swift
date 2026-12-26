import AegisCore
import XCTest

final class LocalSceneReplicationTests: XCTestCase {
    private typealias Replication = LocalSceneReplication

    private func state(_ entries: [(UInt64, Int32)]) throws -> Replication.State {
        try XCTUnwrap(Replication.State(records: entries.map { .init(key: $0.0, value: $0.1) }))
    }

    private func fixture(timeout: UInt64 = 10) throws
        -> (LocalPeerSession, Replication, LocalPeerIdentity, LocalPeerIdentity,
            LocalPeerSession.Member, LocalPeerSession.Member) {
        let a = try XCTUnwrap(LocalPeerIdentity(id: 1)), b = try XCTUnwrap(LocalPeerIdentity(id: 2))
        let session = try XCTUnwrap(LocalPeerSession(authority: a, replica: b, topic: 7, timeoutTicks: timeout))
        let host = try session.join(a), guest = try session.join(b)
        return (session, Replication(session: session), a, b, host, guest)
    }

    func testFullThenIncrementalInterestUpdateReconcilesAgainstAuthorityNotPrediction() throws {
        let (session, replication, _, _, host, guest) = try fixture()
        let first = try state([(4, 20), (1, Int32.min), (2, 10), (3, 15)])
        XCTAssertThrowsError(try replication.publish(first, by: guest, topic: 7))
        XCTAssertThrowsError(try replication.publish(first, by: host, topic: 8))
        XCTAssertThrowsError(try replication.predict(first, by: guest))
        let full = try replication.publish(first, by: host, topic: 7)
        XCTAssertEqual(full.kind, .full)
        XCTAssertNil(full.baseTick)
        XCTAssertEqual(full.bytes.count, 24 + 4 * 13)
        XCTAssertEqual(Array(full.bytes.prefix(24)), [2,0,0,0,0,7,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,4])
        XCTAssertEqual(Array(full.bytes[24..<37]), [0,0,0,0,0,0,0,0,1,128,0,0,0])
        try replication.reconcile(full, received: full.bytes, by: guest)
        XCTAssertEqual(replication.authoritativeState, first)
        XCTAssertEqual(replication.acceptedTick, 0)

        try session.advance(to: 1)
        let predicted = try state([(1, 0), (2, 999), (3, 99), (4, 99)])
        try replication.predict(predicted, by: guest)
        XCTAssertEqual(replication.replicaState, predicted)
        let next = try state([(1, Int32.min), (2, 11), (4, 20), (5, Int32.max)])
        let delta = try replication.publish(next, by: host, topic: 7)
        XCTAssertEqual(delta.kind, .incremental)
        XCTAssertEqual(delta.baseTick, 0)
        XCTAssertEqual(delta.bytes.count, 24 + 3 * 13)
        XCTAssertLessThan(delta.bytes.count, full.bytes.count)
        XCTAssertThrowsError(try replication.reconcile(delta, received: delta.bytes, by: host))
        XCTAssertEqual(replication.replicaState, predicted)

        for index in delta.bytes.indices {
            var damaged = delta.bytes
            damaged[index] ^= 1
            XCTAssertThrowsError(try replication.reconcile(delta, received: damaged, by: guest)) {
                XCTAssertEqual($0 as? Replication.Failure, index == 0 ? .unsupportedVersion : .malformed)
            }
        }
        XCTAssertThrowsError(try replication.reconcile(delta, received: [], by: guest))
        XCTAssertThrowsError(try replication.reconcile(delta, received: delta.bytes + [0], by: guest))
        XCTAssertEqual(replication.authoritativeState, first)
        XCTAssertEqual(replication.replicaState, predicted)
        try replication.reconcile(delta, received: delta.bytes, by: guest)
        XCTAssertEqual(replication.replicaState, next)
        XCTAssertNil(replication.authoritativeState?.value(for: 3))
        XCTAssertEqual(replication.authoritativeState?.value(for: 5), Int32.max)
        XCTAssertThrowsError(try replication.reconcile(delta, received: delta.bytes, by: guest))
        XCTAssertThrowsError(try replication.reconcile(full, received: full.bytes, by: guest))
    }

    func testLostDeltaCannotRollBackPredictionAndFullRecovers() throws {
        let (session, replication, _, _, host, guest) = try fixture()
        let baseline = try state([(1, 1), (2, 2), (3, 3)])
        let first = try replication.publish(baseline, by: host, topic: 7)
        try replication.reconcile(first, received: first.bytes, by: guest)
        try session.advance(to: 1)
        let second = try state([(1, 11), (2, 2), (3, 3)])
        let lost = try replication.publish(second, by: host, topic: 7)
        XCTAssertEqual(lost.kind, .incremental)
        try session.advance(to: 2)
        let third = try state([(1, 11), (2, 22), (3, 3)])
        let delayed = try replication.publish(third, by: host, topic: 7)
        XCTAssertEqual(delayed.baseTick, 1)
        try replication.predict(third, by: guest)
        XCTAssertThrowsError(try replication.reconcile(delayed, received: delayed.bytes, by: guest)) {
            XCTAssertEqual($0 as? Replication.Failure, .missingBaseline)
        }
        XCTAssertEqual(replication.acceptedTick, 0)
        XCTAssertEqual(replication.authoritativeState, baseline)
        XCTAssertEqual(replication.replicaState, third)

        try session.advance(to: 3)
        let recovery = try replication.publish(third, by: host, topic: 7, forceFull: true)
        XCTAssertEqual(recovery.kind, .full)
        try replication.reconcile(recovery, received: recovery.bytes, by: guest)
        XCTAssertEqual(replication.acceptedTick, 3)
        XCTAssertEqual(replication.authoritativeState, third)
        XCTAssertThrowsError(try replication.reconcile(lost, received: lost.bytes, by: guest))
        XCTAssertThrowsError(try replication.reconcile(delayed, received: delayed.bytes, by: guest))

        // Unchanged interest-scoped state can use an empty delta receipt.
        try session.advance(to: 4)
        let emptyDelta = try replication.publish(third, by: host, topic: 7)
        XCTAssertEqual(emptyDelta.kind, .incremental)
        XCTAssertEqual(emptyDelta.bytes.count, 24)
        try replication.reconcile(emptyDelta, received: emptyDelta.bytes, by: guest)
        XCTAssertEqual(replication.acceptedTick, 4)
        XCTAssertEqual(replication.replicaState, third)
    }

    func testReconnectDropsPriorBaselineAndEnvelopeProvenance() throws {
        let (session, replication, _, b, host, guest) = try fixture()
        let first = try state([(1, 1), (2, 2)])
        let packet = try replication.publish(first, by: host, topic: 7)
        try replication.reconcile(packet, received: packet.bytes, by: guest)
        let predicted = try state([(1, 9), (2, 9)])
        try replication.predict(predicted, by: guest)
        try session.leave(guest)
        XCTAssertNil(replication.authoritativeState)
        XCTAssertNil(replication.replicaState)
        let fresh = try session.join(b)
        XCTAssertNil(replication.replicaState)
        XCTAssertThrowsError(try replication.reconcile(packet, received: packet.bytes, by: fresh))
        try session.advance(to: 1)
        let new = try state([(1, 11), (2, 2)])
        let reset = try replication.publish(new, by: host, topic: 7)
        XCTAssertEqual(reset.kind, .full)
        try replication.reconcile(reset, received: reset.bytes, by: fresh)
        XCTAssertEqual(replication.replicaState, new)
        XCTAssertThrowsError(try replication.predict(first, by: guest))
        session.close()
        XCTAssertNil(replication.authoritativeState)
    }

    func testBoundedCanonicalStatesAndQueueSaturation() throws {
        XCTAssertNil(Replication.State(records: [.init(key: 0, value: 1)]))
        XCTAssertNil(Replication.State(records: [.init(key: 1, value: 1), .init(key: 1, value: 2)]))
        XCTAssertNil(Replication.State(records: (1...65).map { .init(key: UInt64($0), value: 0) }))
        let ordered = try state((1...64).map { (UInt64($0), Int32($0)) })
        let reversed = try state((1...64).reversed().map { (UInt64($0), Int32($0)) })
        XCTAssertEqual(ordered, reversed)
        let (session, replication, _, _, host, guest) = try fixture()
        var mailbox = LocalScenePacketQueue()
        for tick in 0..<4 {
            try session.advance(to: UInt64(tick))
            let packet = try replication.publish(ordered, by: host, topic: 7, forceFull: true)
            try mailbox.enqueue(packet)
        }
        XCTAssertEqual(mailbox.count, 4)
        XCTAssertEqual(mailbox.payloadBytes, 4 * (24 + 64 * 13))
        XCTAssertLessThanOrEqual(mailbox.payloadBytes, 4 * Replication.maximumPayloadBytes)
        try session.advance(to: 4)
        let overflow = try replication.publish(ordered, by: host, topic: 7, forceFull: true)
        XCTAssertThrowsError(try mailbox.enqueue(overflow))
        XCTAssertThrowsError(try mailbox.take(at: -1))
        XCTAssertThrowsError(try mailbox.take(at: 4))
        XCTAssertEqual(mailbox.count, 4)
        let newest = try mailbox.take(at: 3)
        try replication.reconcile(newest, received: newest.bytes, by: guest)
        XCTAssertEqual(replication.acceptedTick, 3)
        XCTAssertEqual(replication.replicaState, ordered)
        let oldest = try mailbox.take()
        XCTAssertThrowsError(try replication.reconcile(oldest, received: oldest.bytes, by: guest))
        mailbox.clear()
        XCTAssertEqual(mailbox.payloadBytes, 0)
    }

    func testAutomaticFullRecoveryRepairsUnconfirmedIssuance() throws {
        let (session, replication, _, _, host, guest) = try fixture()
        let baseline = try state([(1, 1), (2, 2), (3, 3)])
        let first = try replication.publish(baseline, by: host, topic: 7, recoverUnconfirmed: true)
        try replication.reconcile(first, received: first.bytes, by: guest)
        try session.advance(to: 1)
        let intermediate = try state([(1, 11), (2, 2), (3, 3)])
        let lost = try replication.publish(intermediate, by: host, topic: 7, recoverUnconfirmed: true)
        XCTAssertEqual(lost.kind, .incremental)
        try session.advance(to: 2)
        let replacement = try state([(1, 11), (2, 22), (3, 3)])
        let recovery = try replication.publish(replacement, by: host, topic: 7, recoverUnconfirmed: true)
        XCTAssertEqual(recovery.kind, .full)
        XCTAssertNil(recovery.baseTick)
        // Arrival of the delayed intermediate before recovery is harmless.
        try replication.reconcile(lost, received: lost.bytes, by: guest)
        try replication.reconcile(recovery, received: recovery.bytes, by: guest)
        XCTAssertEqual(replication.authoritativeState, replacement)
        XCTAssertThrowsError(try replication.reconcile(lost, received: lost.bytes, by: guest))
        try session.advance(to: 3)
        let delta = try replication.publish(replacement, by: host, topic: 7, recoverUnconfirmed: true)
        XCTAssertEqual(delta.kind, .incremental)
        XCTAssertEqual(delta.baseTick, 2)
        XCTAssertEqual(delta.bytes.count, 24)
    }

}
