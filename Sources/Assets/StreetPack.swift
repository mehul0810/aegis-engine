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
    private static let maximumInteriors = 8

    public static func bundledLab() throws -> StreetLayout {
        guard let url = try assetResources.require().url(forResource: "street-v1", withExtension: "json", subdirectory: "Scenes")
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
        do { try AssetJSONShape.validate(data) }
        catch { throw ScenePackError.malformed }
        do { pack = try JSONDecoder().decode(Pack.self, from: data) }
        catch is AssetJSONArrayLimitError { throw ScenePackError.invalidGeometry }
        catch { throw ScenePackError.malformed }
        guard pack.version == 1 || pack.version == 2 else { throw ScenePackError.unsupportedVersion(pack.version) }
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
        let rawInteriors = pack.interiors?.values ?? []
        guard rawInteriors.count <= maximumInteriors, pack.version == 2 || rawInteriors.isEmpty
        else { throw ScenePackError.invalidGeometry }
        var interiors: [Int: StreetInterior] = [:]
        for item in rawInteriors {
            guard buildings.indices.contains(item.building), interiors[item.building] == nil,
                  let room = StreetInterior(bounds: buildings[item.building],
                                            doorCenter: item.doorCenter, doorWidth: item.doorWidth)
            else { throw ScenePackError.invalidGeometry }
            let corridor = room.facingNegativeX
                ? Bounds([8.75, room.doorway.lower.y], room.doorway.upper)
                : Bounds(room.doorway.lower, [-8.75, room.doorway.upper.y])
            guard !buildings.enumerated().contains(where: { index, b in
                index != item.building && (overlaps(b, room.bounds) || overlaps(b, corridor))
            }) else { throw ScenePackError.invalidGeometry }
            interiors[item.building] = room
        }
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
                            carStart: car, goal: goal, interiors: interiors)
    }

    private static func overlaps(_ a: Bounds, _ b: Bounds) -> Bool {
        a.lower.x <= b.upper.x && b.lower.x <= a.upper.x
            && a.lower.y <= b.upper.y && b.lower.y <= a.upper.y
    }

    private struct Room: Decodable {
        let building: Int
        let doorCenter: Float
        let doorWidth: Float
    }

    private struct Pack: Decodable {
        let version: Int
        let bounds: StreetBounds
        let buildings: BoundedJSONArray<StreetBounds, BuildingCountLimit>
        let player: StreetPoint
        let car: StreetPoint
        let goal: StreetPoint
        let interiors: BoundedJSONArray<Room, InteriorCountLimit>?
    }

    private typealias StreetPoint = BoundedJSONArray<Float, PointComponentLimit>
    private typealias StreetBounds = BoundedJSONArray<StreetPoint, BoundsCornerLimit>

    private enum PointComponentLimit: AssetJSONArrayLimit {
        static let maximumCount = 2
    }

    private enum BoundsCornerLimit: AssetJSONArrayLimit {
        static let maximumCount = 2
    }

    private enum BuildingCountLimit: AssetJSONArrayLimit {
        static let maximumCount = StreetPack.maximumBuildings
    }

    private enum InteriorCountLimit: AssetJSONArrayLimit {
        static let maximumCount = StreetPack.maximumInteriors
    }

    private static func point(_ raw: StreetPoint) throws -> SIMD2<Float> {
        guard raw.count == 2, raw.allSatisfy({ $0.isFinite && abs($0) <= 1024 })
        else { throw ScenePackError.invalidGeometry }
        return SIMD2(raw[0], raw[1])
    }

    private static func box(_ raw: StreetBounds) throws -> Bounds {
        guard raw.count == 2 else { throw ScenePackError.invalidGeometry }
        let a = try point(raw[0]), b = try point(raw[1])
        guard b.x - a.x >= 1, b.y - a.y >= 1 else { throw ScenePackError.invalidGeometry }
        return Bounds(a, b)
    }
}
