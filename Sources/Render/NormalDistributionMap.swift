import AegisCore
import simd

/// Bounded coverage for a discrete set of authored tangent-space normals.
struct NormalDistributionMap {
    static let maximumDirections = 4
    let weights: [UInt8]
    let directions: [SIMD4<Float>]

    init?(_ texture: SceneMesh.LinearTexture) {
        let pixels = texture.rgba
        var palette = [SIMD3<UInt8>]()
        palette.reserveCapacity(Self.maximumDirections)
        // Validate the palette before allocating the second full-size image.
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let rgb = SIMD3(pixels[i], pixels[i + 1], pixels[i + 2])
            if !palette.contains(rgb) {
                guard palette.count < Self.maximumDirections else { return nil }
                palette.append(rgb)
            }
        }
        var coverage = [UInt8](repeating: 0, count: pixels.count)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let rgb = SIMD3(pixels[i], pixels[i + 1], pixels[i + 2])
            guard let index = palette.firstIndex(of: rgb) else { return nil }
            coverage[i + index] = 255
        }
        weights = coverage
        directions = palette.map { rgb in
            SIMD4(Float(rgb.x), Float(rgb.y), Float(rgb.z), 0)
        }
    }
}
