import AegisCore
import Foundation
import simd

public enum ScenePackError: Error, Equatable {
    case resourceMissing, tooLarge, malformed, unsupportedVersion(Int), invalidGeometry
}

/// Loads a small data-only street description. No executable, file references, or external URLs are accepted.
public enum StreetPack {
    public static let maximumBytes = 32 * 1024
    private static let maximumBuildings = 64

    public static func bundledLab() throws -> StreetLayout {
        guard let url = Bundle.module.url(forResource: "street-v1", withExtension: "json", subdirectory: "Scenes")
        else { throw ScenePackError.resourceMissing }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        // Read from this fixed, bundled path only. Read at most a single byte past the limit.
        while data.count <= maximumBytes {
            guard let part = try handle.read(upToCount: maximumBytes + 1 - data.count), !part.isEmpty else { break }
            data.append(part)
        }
        return try decode(data)
    }

    public static func decode(_ data: Data) throws -> StreetLayout {
        guard data.count <= maximumBytes else { throw ScenePackError.tooLarge }
        let pack: Pack
        do { pack = try JSONDecoder().decode(Pack.self, from: data) }
        catch { throw ScenePackError.malformed }
        guard pack.version == 1 else { throw ScenePackError.unsupportedVersion(pack.version) }
        guard pack.buildings.count <= maximumBuildings else { throw ScenePackError.invalidGeometry }
        let footprint = try box(pack.bounds)
        let dimensions = footprint.upper - footprint.lower
        // Street v1 is intentionally small. The road renderer assumes at least 10m on either side of x=0.
        guard footprint.lower.x <= -10, footprint.upper.x >= 10,
              dimensions.x <= 256, dimensions.y >= 16, dimensions.y <= 256
        else { throw ScenePackError.invalidGeometry }
        let buildings = try pack.buildings.map(box)
        guard buildings.allSatisfy({
            footprint.contains($0.lower) && footprint.contains($0.upper)
                && ($0.upper.x <= -8.75 || $0.lower.x >= 8.75)
        }) else { throw ScenePackError.invalidGeometry }
        let player = try point(pack.player)
        let car = try point(pack.car)
        let goal = try point(pack.goal)
        guard simd_distance(player, car) >= 2.6, simd_distance(car, goal) >= 4,
              abs(goal.x) <= 1.3 else { throw ScenePackError.invalidGeometry }
        for (position, radius): (SIMD2<Float>, Float) in [(player, 0.35), (car, 2.35), (goal, 3)] {
            guard footprint.contains(position, margin: -radius),
                  !buildings.contains(where: { $0.contains(position, margin: radius) })
            else { throw ScenePackError.invalidGeometry }
        }
        return StreetLayout(footprint: footprint, buildings: buildings, playerStart: player,
                            carStart: car, goal: goal)
    }

    private struct Pack: Decodable {
        let version: Int
        let bounds: [[Float]]
        let buildings: [[[Float]]]
        let player: [Float]
        let car: [Float]
        let goal: [Float]
    }

    private static func point(_ raw: [Float]) throws -> SIMD2<Float> {
        guard raw.count == 2, raw.allSatisfy({ $0.isFinite && abs($0) <= 1024 })
        else { throw ScenePackError.invalidGeometry }
        return SIMD2(raw[0], raw[1])
    }

    private static func box(_ raw: [[Float]]) throws -> Bounds {
        guard raw.count == 2 else { throw ScenePackError.invalidGeometry }
        let a = try point(raw[0]), b = try point(raw[1])
        guard b.x - a.x >= 1, b.y - a.y >= 1 else { throw ScenePackError.invalidGeometry }
        return Bounds(a, b)
    }
}
