import AegisAssets
import AegisCore
import AegisMetal
import CryptoKit
import Foundation

/// Two fixed inspection points on the outbound leg. The objective is to reach x = 3.
struct RouteCheckpoint: Codable, Equatable {
    let tick: Int
    let player: SIMD3<Double>
    let sector: UInt64
    let reached: Bool

    static func decode(_ data: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.tick == 8 || value.tick == 16, value.sector == 1,
              value.player == [1e12 + 1 + Double(value.tick) / 8, -0.375, -1e12 - 5.75],
              value.reached == (value.tick == 16) else { throw CheckpointStore.Failure.invalid }
        return value
    }

    func report(_ pixels: Data) throws {
        let digest = SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        print("Checkpoint", getpid(), digest, String(decoding: try encoder.encode(self), as: UTF8.self))
    }

    enum Mode {
        case record(CheckpointStore)
        case restore(RouteCheckpoint)

        static func open(record: Bool) throws -> Self {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("aegis-route-disposable")
            if record {
                // Exclusive creation. Never overwrite a pre-existing slot.
                guard mkdir(directory.path, 0o700) == 0 else { throw CheckpointStore.Failure.unavailable }
                return .record(try CheckpointStore(directory: directory))
            }
            guard let data = try CheckpointStore(directory: directory).load() else { throw CheckpointStore.Failure.unavailable }
            return .restore(try RouteCheckpoint.decode(data))
        }
    }
}
