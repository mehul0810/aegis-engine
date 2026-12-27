import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import QuartzCore

/// Sample state at a committed tick. Handles, GPU resources, physics bodies
/// and queue ownership are recreated by the new session.
struct RouteWorldSave: Codable, Equatable, Sendable {
    struct Actor: Codable, Equatable, Sendable {
        let identity: UInt64
        let appearance: UInt64
        let speed: Double
        let cell: UInt64
        let crossings: Int

        static func player(cell: UInt64, crossings: Int) -> Self {
            Self(identity: 103, appearance: 103, speed: 7.5, cell: cell, crossings: crossings)
        }
    }

    let actor: Actor
    let generation: UInt64
    let visitedCells: UInt8

    // Wrapping the state prevents a V1 reader from silently discarding it.
    private struct Record: Codable {
        let version: Int
        let state: RouteCheckpoint
    }

    static func encode(_ value: RouteCheckpoint) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let bytes = try encoder.encode(Record(version: 2, state: value))
        guard bytes.count <= 512 else { throw CheckpointStore.Failure.invalid }
        return bytes
    }

    /// These two-cell sectors have a fixed script. V1 knows only the first
    /// two outbound states, from which all missing fields can be derived.
    private static func expected(_ tick: Int) throws -> RouteCheckpoint {
        guard [8, 16, 28].contains(tick) else { throw CheckpointStore.Failure.invalid }
        let inbound = tick == 28
        let position = SIMD3<Double>(1e12 + 1 + Double(min(tick, 32 - tick)) / 8, -0.375, -1e12 - 5.75)
        let actor = Actor.player(cell: inbound ? 1 : 2, crossings: inbound ? 2 : 1)
        let world = Self(actor: actor, generation: UInt64(actor.crossings + 1),
                         visitedCells: tick == 8 ? 0b0110 : 0b1110)
        return RouteCheckpoint(tick: tick, player: position, sector: inbound ? 0 : 1,
                               reached: tick >= 16, world: world)
    }

    static func decode(_ bytes: Data) throws -> RouteCheckpoint {
        // V2 is deliberately canonical. Reject extra or ambiguous members,
        // reinterpretation of older versions and invalid state before use.
        guard (1...512).contains(bytes.count),
              let record = try? JSONDecoder().decode(Record.self, from: bytes),
              record.version == 2, record.state == (try expected(record.state.tick)),
              bytes == (try encode(record.state)) else { throw CheckpointStore.Failure.invalid }
        return record.state
    }

    @MainActor
    static func run(_ operation: String) async throws {
        if operation == "autosave" {
            try await ContinuityRoute.compareAutosave(preview: false, includeWorld: true)
            return
        }
        guard ["restore", "migrate", "interrupt"].contains(operation) else {
            throw RenderError.badCommand("Expected autosave, restore, migrate or interrupt")
        }
        let start = CACurrentMediaTime()
        let store = try CheckpointStore(directory: RouteCheckpoint.Mode.directory)
        guard let prior = try store.loadSnapshot() else { throw CheckpointStore.Failure.unavailable }
        let state: RouteCheckpoint
        let sourceVersion: Int
        if let old = try? RouteCheckpoint.decode(prior.payload) {
            sourceVersion = 1
            state = try expected(old.tick)
        } else {
            sourceVersion = 2
            state = try decode(prior.payload)
        }
        if operation != "restore" {
            guard sourceVersion == 1 else { throw CheckpointStore.Failure.invalid }
            let saved = try store.replace(encode(state), replacing: prior,
                validatePrevious: { _ = try RouteCheckpoint.decode($0) },
                validateReplacement: { _ = try decode($0) },
                beforePublish: { if operation == "interrupt" { _exit(73) } })
            guard try store.loadSnapshot() == saved, try decode(saved.payload) == state else {
                throw CheckpointStore.Failure.invalid
            }
        }
        print("World storage", getpid(), sourceVersion, (CACurrentMediaTime() - start) * 1000)
        if operation == "restore" {
            try await ContinuityRoute.sessions(visible: false, checkpoint: .restore(state))
        }
    }
}
