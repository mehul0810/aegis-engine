import AegisCore
import Foundation
import XCTest

final class LocalPeerTests: XCTestCase {
    private let a = LocalPeerIdentity(id: 1)!, b = LocalPeerIdentity(id: 2)!
    private typealias Lobby = LocalPeerSession

    private func lobby() -> Lobby {
        Lobby(authority: a, replica: b, topic: 7, timeoutTicks: 3)!
    }

    func testMembershipAndLifetime() throws {
        XCTAssertNil(LocalPeerIdentity(id: 0))
        XCTAssertNil(Lobby(authority: a, replica: a, topic: 7, timeoutTicks: 3))
        XCTAssertNil(Lobby(authority: a, replica: b, topic: 7, timeoutTicks: 3601))
        let owner = RuntimeSession<Lobby>()
        let game = try owner.start(lobby)
        XCTAssertThrowsError(try owner.start(lobby))
        let host = try game.join(a)
        XCTAssertThrowsError(try game.publish(by: host, topic: 7, value: 1))
        XCTAssertThrowsError(try game.join(LocalPeerIdentity(id: 2)!))
        let guest = try game.join(b)
        XCTAssertThrowsError(try game.join(a))
        XCTAssertEqual(game.memberCount, 2)
        let old = try game.publish(by: host, topic: 7, value: 1)
        try game.advance(to: 2)
        XCTAssertEqual(game.phase, .playing)
        XCTAssertThrowsError(try game.advance(to: 1))
        try game.heartbeat(host)
        try game.advance(to: 3)
        XCTAssertEqual(game.memberCount, 1)
        XCTAssertThrowsError(try game.heartbeat(guest))
        let fresh = try game.join(b)
        XCTAssertThrowsError(try game.reconcile(old, received: old.bytes, by: fresh))
        let current = try game.publish(by: host, topic: 7, value: 2)
        try game.reconcile(current, received: current.bytes, by: fresh)
        XCTAssertEqual(game.replicaValue, 2)
        try game.leave(host)
        XCTAssertNil(game.replicaValue)
        let replacement = try game.join(a)
        XCTAssertThrowsError(try game.reconcile(current, received: current.bytes, by: fresh))
        XCTAssertThrowsError(try game.publish(by: replacement, topic: 7, value: 3))
        try game.leave(fresh)
        try game.leave(replacement)
        owner.stop { $0.close() }
        XCTAssertThrowsError(try game.join(b))
        XCTAssertEqual(game.memberCount, 0)
        let retry = try owner.start(lobby)
        _ = try retry.join(a)
        let peer = try retry.join(b)
        XCTAssertThrowsError(try retry.reconcile(old, received: old.bytes, by: peer))
        owner.stop { $0.close() }
        XCTAssertEqual(retry.memberCount, 0)
    }

    func testFaultsAndAuthoritativeRecovery() throws {
        let game = lobby()
        let host = try game.join(a), guest = try game.join(b)
        XCTAssertThrowsError(try game.publish(by: guest, topic: 7, value: 0))
        XCTAssertThrowsError(try game.publish(by: host, topic: 8, value: 0))
        XCTAssertThrowsError(try game.predict(0, by: host))
        var queue = LocalPacketQueue()
        for i in 0...4 {
            try game.advance(to: UInt64(i))
            try game.heartbeat(host)
            try game.heartbeat(guest)
            let packet = try game.publish(by: host, topic: 7, value: Int32(-i))
            XCTAssertEqual(packet.bytes.count, 17)
            XCTAssertThrowsError(try game.publish(by: host, topic: 7, value: 0))
            if i < 4 { try queue.enqueue(packet) }
            else { XCTAssertThrowsError(try queue.enqueue(packet)) }
        }
        XCTAssertEqual(queue.count, 4)
        XCTAssertThrowsError(try queue.take(at: -1))
        XCTAssertThrowsError(try queue.take(at: 4))
        _ = try queue.take(at: 0) // Lost
        let delayed = try queue.take(at: 0)
        let latest = try queue.take(at: 1)
        XCTAssertEqual(latest.bytes, [1,0,0,0,7,0,0,0,0,0,0,0,3,255,255,255,253])
        try game.predict(99, by: guest)
        for index in latest.bytes.indices {
            var damaged = latest.bytes
            damaged[index] ^= 1
            XCTAssertThrowsError(try game.reconcile(latest, received: damaged, by: guest)) {
                XCTAssertEqual($0 as? Lobby.Failure, index == 0 ? .unsupportedVersion : .malformed)
            }
        }
        XCTAssertThrowsError(try game.reconcile(latest, received: [], by: guest))
        XCTAssertThrowsError(try game.reconcile(latest, received: latest.bytes + [0], by: guest))
        XCTAssertThrowsError(try game.reconcile(latest, received: latest.bytes, by: host))
        XCTAssertNil(game.acceptedTick)
        XCTAssertEqual(game.replicaValue, 99)
        try game.reconcile(latest, received: latest.bytes, by: guest)
        for stale in [delayed, latest] {
            XCTAssertThrowsError(try game.reconcile(stale, received: stale.bytes, by: guest)) {
                XCTAssertEqual($0 as? Lobby.Failure, .stale)
            }
        }
        XCTAssertEqual(game.acceptedTick, 3)
        XCTAssertEqual(game.replicaValue, -3)
        queue.clear()
        XCTAssertEqual(queue.count, 0)
        game.close()
    }

    func testOrderedBudget() throws {
        let game = lobby()
        let host = try game.join(a), guest = try game.join(b)
        var link = LocalPacketQueue()
        let start = ProcessInfo.processInfo.systemUptime
        for tick in 0..<10000 {
            try game.advance(to: UInt64(tick))
            try game.heartbeat(host)
            try game.heartbeat(guest)
            let value = tick.isMultiple(of: 2) ? Int32.min : Int32.max
            try link.enqueue(game.publish(by: host, topic: 7, value: value))
            let packet = try link.take(at: 0)
            try game.reconcile(packet, received: packet.bytes, by: guest)
            XCTAssertEqual(game.replicaValue, value)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print("Local replication 10000 ticks, 170000 payload bytes, seconds \(elapsed)")
        XCTAssertLessThan(elapsed, 2)
        XCTAssertEqual(link.count, 0)
        game.close()
    }

    func testServiceAndDataRemoval() throws {
        final class Mock: LocalAchievementService {
            let identity: LocalPeerIdentity
            var last: UInt32?
            var offline = true
            enum Failure: Error { case unavailable }
            init(_ id: LocalPeerIdentity) { identity = id }
            func unlock(_ achievement: UInt32) throws {
                if offline { throw Failure.unavailable }
                last = achievement
            }
        }
        let service = Mock(a)
        XCTAssertFalse(try a.unlock(42, using: nil))
        XCTAssertThrowsError(try a.unlock(42, using: service))
        service.offline = false
        XCTAssertThrowsError(try b.unlock(42, using: service))
        XCTAssertThrowsError(try a.unlock(0, using: service))
        XCTAssertNil(service.last)
        XCTAssertTrue(try a.unlock(42, using: service))
        XCTAssertEqual(service.last, 42)
        let base = try XCTUnwrap(LocalDataOverlay(key: 7, base: 10, allowed: 1...20))
        var active = base
        let valid: [UInt8] = [1,1,0,0,0,7,0,0,0,20]
        try active.install(valid, authorizedKey: 7)
        for (index, value) in [(0,2),(1,3),(5,8),(9,21)] {
            var invalid = valid
            invalid[index] = UInt8(value)
            XCTAssertThrowsError(try active.install(invalid, authorizedKey: 7))
            XCTAssertEqual(active.value, 20)
        }
        XCTAssertThrowsError(try active.install(valid, authorizedKey: nil))
        XCTAssertThrowsError(try active.install([], authorizedKey: 7))
        XCTAssertThrowsError(try active.install(valid + [0], authorizedKey: 7))
        XCTAssertEqual(active.value, 20)
        XCTAssertEqual(base.value, 10)
        active.remove()
        XCTAssertEqual(active.value, 10)
        XCTAssertFalse(try a.unlock(42, using: nil))
        var simulation = StreetSimulation(layout: .testStreet)
        for _ in 0..<32 { simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1)) }
        XCTAssertLessThan(simulation.snapshot.player.position.y, 7)
    }
}
