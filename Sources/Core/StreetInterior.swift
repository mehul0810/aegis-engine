import simd

/// A ground-floor room with a static doorway in one axis-aligned wall.
public struct StreetInterior: Equatable, Sendable {
    /// The wall containing the doorway, named by its bounding-box side.
    public enum Facing: CaseIterable, Equatable, Sendable {
        case lowX, highX, lowZ, highZ
    }

    public static let wallThickness: Float = 0.24
    public let bounds: Bounds
    public let doorway: Bounds
    /// The ordered street-facing segments on either side of the doorway.
    /// `walls` begins with these segments; remaining walls face the interior or room ends.
    public let streetFacingWalls: [Bounds]
    public let walls: [Bounds]
    public let facing: Facing
    /// Compatibility indicator for the original X-facing street rooms.
    /// False also includes Z-facing rooms; use `facing` for general rooms.
    public let facingNegativeX: Bool

    /// Legacy street-lab initializer: chooses the wall facing X=0 and retains
    /// its original placement and size restrictions.
    public init?(bounds: Bounds, doorCenter: Float, doorWidth: Float) {
        let low = bounds.lower, high = bounds.upper
        guard (low.x >= 8.75 || high.x <= -8.75),
              high.x - low.x >= 3, high.y - low.y >= 4,
              (1.2...3).contains(doorWidth), doorCenter.isFinite else { return nil }
        let a = doorCenter - doorWidth / 2, b = doorCenter + doorWidth / 2
        guard a >= low.y + 0.7, b <= high.y - 0.7 else { return nil }
        let thickness = Self.wallThickness
        let frontAtLow = low.x > 0
        let front = frontAtLow ? SIMD2(low.x, low.x + thickness) : SIMD2(high.x - thickness, high.x)
        let rear = frontAtLow ? SIMD2(high.x - thickness, high.x) : SIMD2(low.x, low.x + thickness)
        self.bounds = bounds
        facing = frontAtLow ? .lowX : .highX
        facingNegativeX = frontAtLow
        doorway = Bounds([front.x, a], [front.y, b])
        let streetWalls = [Bounds([front.x, low.y], [front.y, a]),
                           Bounds([front.x, b], [front.y, high.y])]
        streetFacingWalls = streetWalls
        walls = streetWalls + [
            Bounds([rear.x, low.y], [rear.y, high.y]),
            Bounds(low, [high.x, low.y + thickness]),
            Bounds([low.x, high.y - thickness], high),
        ]
    }

    /// Creates a room facing any of its four walls. `doorCenter` is a world Z
    /// coordinate for an X wall and a world X coordinate for a Z wall. Door
    /// sides and `streetFacingWalls` are ordered by that tangent coordinate.
    /// This initializer imposes no street-origin or world-coordinate limit.
    public init?(bounds: Bounds, facing: Facing, doorCenter: Float, doorWidth: Float) {
        let low = bounds.lower, high = bounds.upper
        let xFacing = facing == .lowX || facing == .highX
        let normalSpan = xFacing ? high.x - low.x : high.y - low.y
        let tangentLow = xFacing ? low.y : low.x
        let tangentHigh = xFacing ? high.y : high.x
        let tangentSpan = tangentHigh - tangentLow
        guard low.x.isFinite, low.y.isFinite, high.x.isFinite, high.y.isFinite,
              normalSpan.isFinite, tangentSpan.isFinite,
              normalSpan >= 3, tangentSpan >= 4,
              doorCenter.isFinite, doorWidth.isFinite, (1.2...3).contains(doorWidth)
        else { return nil }
        let a = doorCenter - doorWidth / 2, b = doorCenter + doorWidth / 2
        guard a.isFinite, b.isFinite, a < b,
              a - tangentLow >= 0.7, tangentHigh - b >= 0.7 else { return nil }
        let thickness = Self.wallThickness
        let frontLow: Float
        let frontHigh: Float
        let rearLow: Float
        let rearHigh: Float
        if facing == .lowX || facing == .lowZ {
            let lower = xFacing ? low.x : low.y
            let upper = xFacing ? high.x : high.y
            frontLow = lower
            frontHigh = lower + thickness
            rearLow = upper - thickness
            rearHigh = upper
        } else {
            let lower = xFacing ? low.x : low.y
            let upper = xFacing ? high.x : high.y
            frontLow = upper - thickness
            frontHigh = upper
            rearLow = lower
            rearHigh = lower + thickness
        }
        // At large coordinates Float may not represent a 24 cm wall. Reject
        // a collapsed wall rather than returning a room with a collision gap.
        guard frontLow.isFinite, frontHigh.isFinite, rearLow.isFinite, rearHigh.isFinite,
              frontLow < frontHigh, rearLow < rearHigh,
              tangentLow + thickness > tangentLow,
              tangentHigh - thickness < tangentHigh else { return nil }
        let frontWalls: [Bounds]
        let otherWalls: [Bounds]
        let door: Bounds
        if xFacing {
            door = Bounds([frontLow, a], [frontHigh, b])
            frontWalls = [Bounds([frontLow, tangentLow], [frontHigh, a]),
                          Bounds([frontLow, b], [frontHigh, tangentHigh])]
            otherWalls = [Bounds([rearLow, tangentLow], [rearHigh, tangentHigh]),
                          Bounds(low, [high.x, low.y + thickness]),
                          Bounds([low.x, high.y - thickness], high)]
        } else {
            door = Bounds([a, frontLow], [b, frontHigh])
            frontWalls = [Bounds([tangentLow, frontLow], [a, frontHigh]),
                          Bounds([b, frontLow], [tangentHigh, frontHigh])]
            otherWalls = [Bounds([tangentLow, rearLow], [tangentHigh, rearHigh]),
                          Bounds(low, [low.x + thickness, high.y]),
                          Bounds([high.x - thickness, low.y], high)]
        }
        self.bounds = bounds
        self.facing = facing
        self.facingNegativeX = facing == .lowX
        self.doorway = door
        self.streetFacingWalls = frontWalls
        self.walls = frontWalls + otherWalls
    }

}
