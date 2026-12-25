import AegisCore
import simd

/// Bind an ordinary compliant prop's authored uncompressed and compressed
/// surfaces to the existing one-hop vertex interpolation renderer. Numeric
/// compression is consumer-owned (e.g. accepted CompliantProp displacement
/// magnitude). The collider remains owned by the physics simulation.
public struct CompliantPropSurface: Sendable {
    public enum Failure: Error, Equatable {
        case invalidLimits, incompatibleSurfaces, budget, invalidPin
        case displacementExceeded(vertex: Int), invalidNormal(vertex: Int)
        case interpolationCollapse(triangle: Int), invalidCompression, wrongMesh
    }

    public let source: SceneRenderMesh
    public let target: SceneRenderMesh
    public let rigidFallback: SceneRenderMesh
    public let fullCompressionMetres: Double
    public let maximumVertexDisplacementMetres: Double
    public let minimumProjectedAreaRatio: Double
    public let logicalMeshBytes: Int

    public init(sourceIdentifier: SceneRenderIdentifier, targetIdentifier: SceneRenderIdentifier,
                uncompressed: SceneMesh, compressed: SceneMesh, pinnedVertices: [Int],
                fullCompressionMetres: Double, maximumVertexDisplacementMetres: Double,
                minimumProjectedAreaRatio: Double, maximumLogicalMeshBytes: Int) throws {
        guard (0.000_001...1).contains(fullCompressionMetres),
              (0.000_001...1).contains(maximumVertexDisplacementMetres),
              (0.001...1).contains(minimumProjectedAreaRatio),
              (1...(32 * 1024 * 1024)).contains(maximumLogicalMeshBytes) else { throw Failure.invalidLimits }
        // Preserve the generic renderer's one-hop topology/material contract.
        guard sourceIdentifier != targetIdentifier, !uncompressed.hasNormalMap, !compressed.hasNormalMap,
              uncompressed.vertices.count == compressed.vertices.count,
              uncompressed.indices == compressed.indices, uncompressed.submeshes == compressed.submeshes,
              uncompressed.materials == compressed.materials,
              zip(uncompressed.vertices, compressed.vertices).allSatisfy({ $0.uv == $1.uv }) else {
            throw Failure.incompatibleSurfaces
        }
        guard uncompressed.logicalByteCount <= maximumLogicalMeshBytes,
              compressed.logicalByteCount <= maximumLogicalMeshBytes - uncompressed.logicalByteCount else {
            throw Failure.budget
        }
        guard pinnedVertices.count <= uncompressed.vertices.count else { throw Failure.invalidPin }
        var pins = Set<Int>()
        for index in pinnedVertices {
            guard uncompressed.vertices.indices.contains(index), pins.insert(index).inserted,
                  uncompressed.vertices[index].position == compressed.vertices[index].position else {
                throw Failure.invalidPin
            }
        }

        // Check every corresponding surface vertex before registration.
        for index in uncompressed.vertices.indices {
            let a = uncompressed.vertices[index], b = compressed.vertices[index]
            guard simd_distance(SIMD3<Double>(a.position), SIMD3<Double>(b.position))
                    <= maximumVertexDisplacementMetres else { throw Failure.displacementExceeded(vertex: index) }
            // A positive common hemisphere avoids a vanishing interpolated
            // normal in the existing renderer's normalized linear blend.
            guard simd_dot(a.normal, b.normal) > 0 else { throw Failure.invalidNormal(vertex: index) }
        }

        // Valid endpoints alone do not establish a valid in-between mesh.
        // Project the cross product of both interpolated triangle edges
        // onto the reference face normal. The result is a quadratic in
        // blend weight. Checking its exact interval minimum rejects flips
        // and collapses anywhere in [0,1], without per-frame geometry tests.
        for offset in stride(from: 0, to: uncompressed.indices.count, by: 3) {
            let triangle = offset / 3
            let ia = Int(uncompressed.indices[offset])
            let ib = Int(uncompressed.indices[offset + 1])
            let ic = Int(uncompressed.indices[offset + 2])
            func point(_ mesh: SceneMesh, _ index: Int) -> SIMD3<Double> {
                SIMD3<Double>(mesh.vertices[index].position)
            }
            let a = point(uncompressed, ia), b = point(uncompressed, ib), c = point(uncompressed, ic)
            let aa = point(compressed, ia), bb = point(compressed, ib), cc = point(compressed, ic)
            let e = b - a, f = c - a
            let de = (bb - aa) - e, df = (cc - aa) - f
            let initial = simd_cross(e, f)
            let area = simd_length(initial)
            guard area.isFinite, area > 0 else { throw Failure.interpolationCollapse(triangle: triangle) }
            let normal = initial / area
            let linear = simd_dot(simd_cross(de, f) + simd_cross(e, df), normal)
            let quadratic = simd_dot(simd_cross(de, df), normal)
            func projectedArea(_ t: Double) -> Double {
                area + t * (linear + t * quadratic)
            }
            var minimum = min(area, projectedArea(1))
            if quadratic > 0 {
                let extremum = -linear / (2 * quadratic)
                if (0...1).contains(extremum) { minimum = min(minimum, projectedArea(extremum)) }
            }
            guard minimum.isFinite, minimum >= area * minimumProjectedAreaRatio else {
                throw Failure.interpolationCollapse(triangle: triangle)
            }
        }

        source = .init(identifier: sourceIdentifier, mesh: uncompressed, vertexTarget: targetIdentifier)
        target = .init(identifier: targetIdentifier, mesh: compressed)
        rigidFallback = .init(identifier: sourceIdentifier, mesh: uncompressed)
        self.fullCompressionMetres = fullCompressionMetres
        self.maximumVertexDisplacementMetres = maximumVertexDisplacementMetres
        self.minimumProjectedAreaRatio = minimumProjectedAreaRatio
        logicalMeshBytes = uncompressed.logicalByteCount + compressed.logicalByteCount
    }

    /// Convert a bounded accepted compression measurement into the
    /// existing instance blend weight. No physical event or collision
    /// state is changed by choosing the rigid visual fallback.
    public func instance(_ original: SceneRenderInstance, compressionMetres: Double,
                         deformationEnabled: Bool = true) throws -> SceneRenderInstance {
        guard original.meshIdentifier == source.identifier else { throw Failure.wrongMesh }
        guard (0...fullCompressionMetres).contains(compressionMetres) else { throw Failure.invalidCompression }
        let blend = deformationEnabled ? Float(compressionMetres / fullCompressionMetres) : 0
        guard let result = original.blendingVertices(by: blend) else { throw Failure.invalidCompression }
        return result
    }
}
