import AegisCore
import XCTest

final class LocalPeerLobbyTests: XCTestCase {
    func testStartRollbackAdmissionTimeoutReconnectAndTeardown() throws {
        let host = try XCTUnwrap(LocalPeerIdentity(id: 1))
        let guest = try XCTUnwrap(LocalPeerIdentity(id: 2))
        let lobby = LocalPeerLobby()
        XCTAssertEqual(lobby.status.phase, .inactive)
        XCTAssertThrowsError(try lobby.start(authority: host, replica: host, topic: 7, timeoutTicks: 3))
        XCTAssertEqual(lobby.status.generation, 0)
        XCTAssertThrowsError(try lobby.join(host))
        try lobby.start(authority: host, replica: guest, topic: 7, timeoutTicks: 3)
        let a = try lobby.join(host)
        XCTAssertEqual(lobby.status.phase, .waitingForPair)
        XCTAssertThrowsError(try lobby.join(LocalPeerIdentity(id: 2)!))
        let b = try lobby.join(guest)
        XCTAssertEqual(lobby.status.phase, .active)
        try lobby.publish(by: a, topic: 7, value: 10)
        let old = try lobby.take()
        try lobby.advance(to: 1)
        try lobby.publish(by: a, topic: 7, value: 11)
        XCTAssertEqual(lobby.status.queuedDeliveries, 1)

        let before = lobby.status
        XCTAssertThrowsError(try lobby.start(authority: host, replica: guest, topic: 7, timeoutTicks: 3))
        XCTAssertThrowsError(try lobby.join(guest))
        XCTAssertThrowsError(try lobby.advance(to: 0))
        XCTAssertEqual(lobby.status, before)
        try lobby.heartbeat(a)
        try lobby.advance(to: 3)
        XCTAssertEqual(lobby.status.phase, .waitingForPair)
        XCTAssertEqual(lobby.status.memberCount, 1)
        XCTAssertEqual(lobby.status.queuedDeliveries, 0)
        XCTAssertNil(lobby.status.replicaValue)
        XCTAssertThrowsError(try lobby.heartbeat(b))

        let fresh = try lobby.join(guest)
        XCTAssertThrowsError(try lobby.receive(old, received: old.bytes, by: fresh))
        try lobby.publish(by: a, topic: 7, value: 12)
        let current = try lobby.take()
        try lobby.receive(current, received: current.bytes, by: fresh)
        XCTAssertEqual(lobby.status.replicaValue, 12)

        try lobby.heartbeat(a)
        try lobby.advance(to: 4)
        try lobby.publish(by: a, topic: 7, value: 13)
        let queued = lobby.status
        XCTAssertThrowsError(try lobby.leave(b))
        XCTAssertEqual(lobby.status, queued)
        try lobby.leave(a)
        XCTAssertEqual(lobby.status.queuedDeliveries, 0)
        XCTAssertEqual(lobby.status.phase, .waitingForPair)
        lobby.stop()
        lobby.stop()
        XCTAssertEqual(lobby.status.phase, .inactive)
        XCTAssertEqual(lobby.status.memberCount, 0)
        XCTAssertEqual(lobby.status.queuedDeliveries, 0)
        XCTAssertNil(lobby.status.tick)
        XCTAssertThrowsError(try lobby.take())
        try lobby.start(authority: host, replica: guest, topic: 7, timeoutTicks: 3)
        let newHost = try lobby.join(host), newGuest = try lobby.join(guest)
        XCTAssertEqual(lobby.status.generation, 2)
        XCTAssertThrowsError(try lobby.publish(by: a, topic: 7, value: 14))
        XCTAssertThrowsError(try lobby.receive(current, received: current.bytes, by: newGuest))
        try lobby.publish(by: newHost, topic: 7, value: 15)
        let packet = try lobby.take()
        try lobby.receive(packet, received: packet.bytes, by: newGuest)
        XCTAssertEqual(lobby.status.replicaValue, 15)
    }

    func testQueueSaturationAndFaultsDoNotEvictOlderMail() throws {
        let a = try XCTUnwrap(LocalPeerIdentity(id: 1)), b = try XCTUnwrap(LocalPeerIdentity(id: 2))
        let lobby = LocalPeerLobby()
        try lobby.start(authority: a, replica: b, topic: 3, timeoutTicks: 10)
        let host = try lobby.join(a), guest = try lobby.join(b)
        for tick in 0..<4 {
            try lobby.advance(to: UInt64(tick))
            try lobby.publish(by: host, topic: 3, value: Int32(tick))
        }
        try lobby.advance(to: 4)
        XCTAssertThrowsError(try lobby.publish(by: host, topic: 3, value: 4)) {
            XCTAssertEqual($0 as? LocalPacketQueue.Failure, .full)
        }
        XCTAssertEqual(lobby.status.queuedDeliveries, 4)
        XCTAssertThrowsError(try lobby.take(at: 4))
        let oldest = try lobby.take()
        // Overflow consumed issuance; draining does not grant a second send.
        XCTAssertThrowsError(try lobby.publish(by: host, topic: 3, value: 5))
        let newest = try lobby.take(at: 2)
        try lobby.predict(99, by: guest)
        var damaged = newest.bytes
        damaged[0] ^= 1
        XCTAssertThrowsError(try lobby.receive(newest, received: damaged, by: guest))
        XCTAssertEqual(lobby.status.replicaValue, 99)
        try lobby.receive(newest, received: newest.bytes, by: guest)
        XCTAssertEqual(lobby.status.replicaValue, 3)
        XCTAssertThrowsError(try lobby.receive(oldest, received: oldest.bytes, by: guest))
        lobby.stop()
        XCTAssertEqual(lobby.status.queuedDeliveries, 0)
    }

    func testIndependentOwnersAndBothMembersExpiring() throws {
        let a = try XCTUnwrap(LocalPeerIdentity(id: 1)), b = try XCTUnwrap(LocalPeerIdentity(id: 2))
        let first = LocalPeerLobby(), second = LocalPeerLobby()
        for lobby in [first, second] {
            try lobby.start(authority: a, replica: b, topic: 3, timeoutTicks: 2)
        }
        let oldHost = try first.join(a)
        _ = try first.join(b)
        let otherHost = try second.join(a), otherGuest = try second.join(b)
        try first.publish(by: oldHost, topic: 3, value: 1)
        try second.publish(by: otherHost, topic: 3, value: 2)
        let retained = try first.take()
        XCTAssertThrowsError(try second.receive(retained, received: retained.bytes, by: otherGuest))
        try first.advance(to: 1)
        try first.publish(by: oldHost, topic: 3, value: 3)
        try first.advance(to: 2)
        XCTAssertEqual(first.status.memberCount, 0)
        XCTAssertEqual(first.status.queuedDeliveries, 0)
        XCTAssertEqual(second.status.memberCount, 2)
        XCTAssertEqual(second.status.queuedDeliveries, 1)
        first.stop()
        XCTAssertEqual(second.status.phase, .active)
    }
}
