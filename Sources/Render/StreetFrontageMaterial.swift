import AegisCore

/// One explicitly selected solid exterior shell's street-facing X plane.
/// Sources are bounded RGBA8 images; an optional shared pixel rectangle is copied
/// before mip generation so atlas neighbors cannot bleed into a repeated tile.
public struct StreetFrontageMaterial: Equatable, Sendable {
    public struct Tile: Equatable, Sendable {
        public let x: Int, y: Int, width: Int, height: Int
        public init?(x: Int, y: Int, width: Int, height: Int) {
            guard (0..<256).contains(x), (0..<256).contains(y),
                  (1...256).contains(width), (1...256).contains(height),
                  x + width <= 256, y + height <= 256 else { return nil }
            self.x = x; self.y = y; self.width = width; self.height = height
        }
    }
    public let buildingIndex: Int
    public let baseColor: SceneMesh.BaseColor
    public let metallicRoughnessMap: SceneMesh.LinearTexture
    public let factors: SceneMesh.MetallicRoughness
    public let metersPerTile: Float
    public let tile: Tile

    /// Base color is sRGB; roughness is G and metalness B in the linear map.
    /// Image sizes must match. World-space Z/Y repeat with no camera-dependent offset.
    public init?(buildingIndex: Int, baseColor: SceneMesh.BaseColor,
                 metallicRoughnessMap: SceneMesh.LinearTexture, factors: SceneMesh.MetallicRoughness,
                 metersPerTile: Float, tile: Tile? = nil) {
        guard (0..<64).contains(buildingIndex), (0.25...64).contains(metersPerTile),
              baseColor.width == metallicRoughnessMap.width, baseColor.height == metallicRoughnessMap.height,
              let region = tile ?? Tile(x: 0, y: 0, width: baseColor.width, height: baseColor.height),
              region.x + region.width <= baseColor.width, region.y + region.height <= baseColor.height else { return nil }
        self.buildingIndex = buildingIndex; self.baseColor = baseColor
        self.metallicRoughnessMap = metallicRoughnessMap; self.factors = factors
        self.metersPerTile = metersPerTile; self.tile = region
    }

    func supports(_ layout: StreetLayout) -> Bool {
        guard StreetGeometryBudget.supports(layout), layout.buildings.indices.contains(buildingIndex),
              layout.interiors[buildingIndex] == nil else { return false }
        let bounds = layout.buildings[buildingIndex]
        return bounds.lower.x < bounds.upper.x && bounds.lower.y < bounds.upper.y
            && (bounds.upper.x < 0 || bounds.lower.x > 0)
    }

    func cropped(_ bytes: [UInt8]) -> [UInt8] {
        var result = [UInt8](); result.reserveCapacity(tile.width * tile.height * 4)
        for y in tile.y..<(tile.y + tile.height) {
            let start = (y * baseColor.width + tile.x) * 4
            result.append(contentsOf: bytes[start..<(start + tile.width * 4)])
        }
        return result
    }
}
