import AegisAssets
import AegisCore
import Foundation

private struct WalkCheckpoint: Encodable {
    let name: String
    let tick: Int
    let xMeters: Float
    let zMeters: Float
    let driving: Bool
}

private enum ReferenceRouteError: Error {
    case missingEastRoom
    case missedCheckpoint(WalkCheckpoint)
}

/// Opening leg of the service-counter route. Each input sample advances one lab tick.
func referenceWalkCheck() throws -> Data {
    let street = try StreetPack.bundledLab()
    guard let index = street.buildings.firstIndex(where: { $0.contains([12, 7]) }),
          let room = StreetInterior(bounds: street.buildings[index], doorCenter: 7, doorWidth: 2.4)
    else { throw ReferenceRouteError.missingEastRoom }

    let layout = StreetLayout(footprint: street.footprint, buildings: street.buildings,
                              playerStart: [7, 7], carStart: street.carStart, goal: street.goal,
                              interiors: [index: room])
    var simulation = StreetSimulation(layout: layout)
    var checkpoints: [WalkCheckpoint] = []
    var tick = 0

    func advance(_ ticks: Int, _ controls: Controls) {
        for _ in 0..<ticks {
            simulation.advance(elapsed: StreetSimulation.fixedStep, controls: controls)
        }
        tick += ticks
    }

    func capture(_ name: String, within expected: Bounds) throws {
        let state = simulation.snapshot
        let position = state.player.position
        let point = WalkCheckpoint(name: name, tick: tick, xMeters: position.x,
                                   zMeters: position.y, driving: state.driving)
        guard expected.contains(position), !state.driving, state.car.position == street.carStart else {
            throw ReferenceRouteError.missedCheckpoint(point)
        }
        checkpoints.append(point)
    }

    let curb = Bounds([6.95, 6.95], [7.05, 7.05])
    try capture("curb", within: curb)
    advance(45, Controls(steer: 1))
    advance(56, Controls(throttle: 1))
    try capture("threshold", within: room.doorway)
    advance(40, Controls(throttle: 1))
    try capture("counter", within: Bounds([12.2, 6.9], [12.4, 7.1]))
    advance(96, Controls(throttle: -1))
    try capture("curb-return", within: curb)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(checkpoints)
}
