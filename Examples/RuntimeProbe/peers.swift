import AegisCore

private enum PeerCheckError: Error { case failed }

func checkPeers() throws {
    func check(_ ok: Bool) throws { if !ok { throw PeerCheckError.failed } }
    func reject(_ expected: LocalPeerSession.Failure, _ body: () throws -> Void) throws {
        do { try body(); throw PeerCheckError.failed }
        catch let failure as LocalPeerSession.Failure { try check(expected == failure) }
    }
    let a = LocalPeerIdentity(id: 1)!, b = LocalPeerIdentity(id: 2)!
    let owner = RuntimeSession<LocalPeerSession>()
    let session = try owner.start { LocalPeerSession(authority: a, replica: b, topic: 7, timeoutTicks: 3)! }
    let host = try session.join(a), guest = try session.join(b)
    try reject(.duplicate) { _ = try session.join(b) }
    try reject(.unauthorized) { _ = try session.join(LocalPeerIdentity(id: 1)!) }
    try reject(.unauthorized) { _ = try session.publish(by: guest, topic: 7, value: 0) }
    try reject(.notSubscribed) { _ = try session.publish(by: host, topic: 8, value: 0) }
    var link: any LocalPeerTransport = LocalPacketQueue()
    for n in 0...4 {
        try session.advance(to: UInt64(n))
        try session.heartbeat(host)
        try session.heartbeat(guest)
        let packet = try session.publish(by: host, topic: 7, value: Int32(-n))
        if n == 4 {
            do { try link.enqueue(packet); throw PeerCheckError.failed } catch LocalPacketQueue.Failure.full {}
        } else { try link.enqueue(packet) }
    }
    _ = try link.take(at: 0)
    let delayed = try link.take(at: 0), current = try link.take(at: 1)
    try session.predict(100, by: guest)
    try reject(.malformed) { try session.reconcile(current, received: [], by: guest) }
    try check(session.replicaValue == 100)
    try session.reconcile(current, received: current.bytes, by: guest)
    try reject(.stale) { try session.reconcile(delayed, received: delayed.bytes, by: guest) }
    try check(session.replicaValue == -3)
    try session.advance(to: 6)
    try session.heartbeat(host)
    try session.advance(to: 7)
    try check(session.memberCount == 1)
    let fresh = try session.join(b)
    let old = try link.take(at: 0)
    try reject(.unauthorized) { try session.reconcile(old, received: old.bytes, by: fresh) }
    let next = try session.publish(by: host, topic: 7, value: 42)
    try session.reconcile(next, received: next.bytes, by: fresh)
    try check(session.replicaValue == 42)
    try session.leave(fresh)
    try session.leave(host)
    owner.stop { $0.close(); link.clear() }
    try check(session.phase == .closed && session.memberCount == 0)
    final class Mock: LocalAchievementService {
        let identity: LocalPeerIdentity
        var received: UInt32?
        init(_ id: LocalPeerIdentity) { identity = id }
        func unlock(_ achievement: UInt32) { received = achievement }
    }
    let service = Mock(a)
    try check(try a.unlock(8, using: service))
    try check(service.received == 8)
    try check(try !a.unlock(8, using: nil))
    var overlay = LocalDataOverlay(key: 7, base: 10, allowed: 1...20)!
    let data: [UInt8] = [1,1,0,0,0,7,0,0,0,20]
    try overlay.install(data, authorizedKey: 7)
    do { try overlay.install(data, authorizedKey: nil); throw PeerCheckError.failed }
    catch LocalDataOverlay.Failure.denied {}
    try check(overlay.value == 20)
    overlay.remove()
    try check(overlay.value == 10)
    print("Local peers: authority, loss, overflow, stale, corrupt, timeout, reconnect, teardown, service and overlay passed")
}
