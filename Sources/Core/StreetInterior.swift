import simd

/// A ground-floor room, with a static doorway facing the street at x=0.
public struct StreetInterior: Equatable, Sendable {
    public static let wallThickness: Float = 0.24
    public let bounds: Bounds
    public let doorway: Bounds
    /// The ordered street-facing segments on either side of the doorway.
    /// `walls` begins with these segments; remaining walls face the interior or room ends.
    public let streetFacingWalls: [Bounds]
    public let walls: [Bounds]
    public let facingNegativeX: Bool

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
}
