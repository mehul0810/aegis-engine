import AegisCore
import Foundation

private struct RunReport: Encodable {
    let schemaVersion: Int
    let status: String
    let steps: Int
    let driving: Bool
    let goalReached: Bool
    let goalZMeters: Float
    let arrivalStep: Int
    let finalPlayerPosition: [Float]
    let finalVehiclePosition: [Float]
}

private enum CleanRoomRunError: Error, CustomStringConvertible {
    case vehicleEntryFailed(position: SIMD2<Float>)
    case destinationNotReached(position: SIMD2<Float>)

    var description: String {
        switch self {
        case let .vehicleEntryFailed(position):
            "The scripted route could not enter the vehicle at player position \(position.x),\(position.y)."
        case let .destinationNotReached(position):
            "The vehicle did not reach the destination; final position was \(position.x),\(position.y)."
        }
    }
}

@main
enum CleanRoomGame {
    static func main() {
        do {
            let layout = try routeLayout()
            #if REPLAY_PREFLIGHT
            if CommandLine.arguments.count > 1 {
                do {
                    exit(try DriveReplay.run(layout: layout))
                } catch {
                    FileHandle.standardError.write(Data("Invalid replay or route\n".utf8))
                    exit(EXIT_FAILURE)
                }
            }
            #endif
            let report = try runRoute(layout: layout)
            let data = try JSONEncoder().encode(report)
            print(String(decoding: data, as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("CLEAN_ROOM_GAME_ERROR: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func routeLayout() throws -> StreetLayout {
        #if AUTHORED_GOAL
        let goalZ = try RouteGoal.load()
        #else
        let goalZ: Float = -20
        #endif
        // This fixture is authored as structured source in the consuming game package.
        return StreetLayout(
            footprint: Bounds([-12, -26], [12, 12]),
            buildings: [Bounds([-10, -20], [-4, -11]), Bounds([4, -20], [10, -11])],
            playerStart: [0, 7],
            carStart: [0, 2],
            goal: [0, goalZ]
        )
    }

    private static func runRoute(layout: StreetLayout) throws -> RunReport {
        var simulation = StreetSimulation(layout: layout)
        var steps = 0

        for _ in 0..<45 {
            simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1))
            steps += 1
        }
        for _ in 0..<12 {
            simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(interact: true))
            steps += 1
        }
        guard simulation.snapshot.driving else {
            throw CleanRoomRunError.vehicleEntryFailed(position: simulation.snapshot.player.position)
        }
        var arrivalStep: Int?
        for _ in 0..<360 {
            simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1))
            steps += 1
            if arrivalStep == nil, simulation.snapshot.goalReached {
                arrivalStep = steps
            }
        }
        guard simulation.snapshot.goalReached, let arrivalStep else {
            throw CleanRoomRunError.destinationNotReached(position: simulation.snapshot.car.position)
        }

        return RunReport(schemaVersion: 1, status: "completed", steps: steps,
                         driving: simulation.snapshot.driving, goalReached: simulation.snapshot.goalReached,
                         goalZMeters: layout.goal.y, arrivalStep: arrivalStep,
                         finalPlayerPosition: [simulation.snapshot.player.position.x,
                                               simulation.snapshot.player.position.y],
                         finalVehiclePosition: [simulation.snapshot.car.position.x,
                                                simulation.snapshot.car.position.y])
    }
}
