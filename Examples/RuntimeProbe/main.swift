import AegisCore
import AegisPhysics
import Foundation

private enum ProbeError: Error { case mismatch }

/// The first composition opens a gate. The second grants an item and
/// requires a separate provider to spend it.
private func gameplay() throws {
    let world = try PhysicsWorld(maxBodies: 2)
    try world.enableContactEvents()
    _ = try world.createBox(position: [0,-0.5,0], halfExtent: [2,0.5,2], motion: .stationary)
    _ = try world.createSphere(position: [0,0.49,0], radius: 0.5, motion: .dynamic)
    try world.step(seconds: 1/60)
    let batch = try world.drainContactEvents()
    guard batch.events.count == 1, batch.events[0].phase == .began,
          let events = PhaseEvents<PhysicsContact>(maximumEvents: 8, maximumReceivers: 3)
    else { throw ProbeError.mismatch }
    var gate = try GameplayRules(version: 1, states: [1,2], start: 1,
        rules: [.init(from: 1, input: 1, to: 2, action: 7)])
    var trace = [Int]()
    _ = try events.subscribe(.presentation) { _ in trace.append(Int(gate.state)) }
    _ = try events.subscribe(.physics) { event in trace.append(event.phase == .began ? 1 : 0) }
    let token = try events.subscribe(.gameplay) { _ in trace.append(Int((try? gate.advance(input: 1)) ?? 0)) }
    try events.enqueue(batch.events)
    try events.flush()
    guard trace == [1,7,2] else { throw ProbeError.mismatch }
    try events.unsubscribe(token)
    try events.close()

    var item = try GameplayRules(version: 1, states: [1,2,3], start: 1, rules: [
        .init(from: 1, input: 10, to: 2, action: 20),
        .init(from: 2, input: 11, to: 3, action: 21, provider: 5)])
    guard try item.advance(input: 10) == 20 else { throw ProbeError.mismatch }
    do { _ = try item.advance(input: 11); throw ProbeError.mismatch }
    catch GameplayRules.Failure.providerUnavailable(5) {}
    try item.setProvider(5, available: true)
    guard try item.advance(input: 11) == 21, item.state == 3 else { throw ProbeError.mismatch }
    item.close()
}

try gameplay()
try checkScenes()
try checkCinema()
try checkPeers()
print("Runtime probe passed")
