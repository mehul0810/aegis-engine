import Foundation

/// Linear reflectance and perceptual roughness. A recipe describes one opaque
/// substrate and one deposit. Textures and per-instance coverage stay caller-owned.
public struct SurfaceRecipe: Equatable, Sendable {
    public enum Rejection: Error { case invalidRecipe }
    public static let byteLimit = 4096
    public let base: SIMD4<Float>
    public let deposit: SIMD4<Float>
    /// Coverage, relief in metres, UV repeats per metre, and wet roughness.
    public let parameters: SIMD4<Float>

    private struct Record: Decodable {
        let version: Int
        let base, deposit: SIMD4<Float>
        let coverage, relief, repeats, wetRoughness: Float
    }

    public init(data: Data) throws {
        guard data.count <= Self.byteLimit else { throw Rejection.invalidRecipe }
        let v = try JSONDecoder().decode(Record.self, from: data)
        func valid(_ c: SIMD4<Float>) -> Bool {
            (0..<4).allSatisfy { (0...1).contains(c[$0]) } && c.w >= 0.04
        }
        guard v.version == 1, valid(v.base), valid(v.deposit),
              (0...1).contains(v.coverage), (0...0.012).contains(v.relief),
              (0.125...64).contains(v.repeats), (0.04...1).contains(v.wetRoughness)
        else { throw Rejection.invalidRecipe }
        base = v.base
        deposit = v.deposit
        parameters = [v.coverage,v.relief,v.repeats,v.wetRoughness]
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: BoundedAssetFile.read(url, maximumBytes: Self.byteLimit))
    }

    /// Stage and validate the entire set before replacing any instance.
    /// Call between frames on the owning thread, never from a draw loop.
    public struct Palette: Sendable {
        public private(set) var surfaces: [SurfaceRecipe]
        public private(set) var revision: UInt64 = 0

        public init(files: [URL]) throws {
            guard (1...32).contains(files.count) else { throw Rejection.invalidRecipe }
            surfaces = try files.map { try SurfaceRecipe(contentsOf: $0) }
        }

        @discardableResult public mutating func reload(files: [URL]) throws -> Bool {
            guard files.count == surfaces.count else { throw Rejection.invalidRecipe }
            let next = try Palette(files: files)
            guard surfaces != next.surfaces else { return false }
            surfaces = next.surfaces
            revision &+= 1
            return true
        }
    }
}
