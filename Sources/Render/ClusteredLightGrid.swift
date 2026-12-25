import Foundation
import simd

/// Bounded 3D view-frustum froxel grid for clustered forward lighting (up to 1,024 lights).
/// Uses logarithmic depth slicing to match perspective precision and outputs flat,
/// Metal-aligned header and light-index arrays suitable for direct GPU upload.
public struct ClusteredLightGrid: Sendable {
    public static let maximumLightsPerView = 1_024
    public static let maximumClusters = 16 * 9 * 24 // 3,456 froxels
    public static let maximumIndicesPerCluster = 64

    public struct Configuration: Equatable, Sendable {
        public let clustersX: Int
        public let clustersY: Int
        public let clustersZ: Int
        public let nearMeters: Float
        public let farMeters: Float
        public let maxLightsPerCluster: Int

        public var clusterCount: Int { clustersX * clustersY * clustersZ }

        public init?(clustersX: Int = 16, clustersY: Int = 9, clustersZ: Int = 24,
                     nearMeters: Float = 0.1, farMeters: Float = 250.0,
                     maxLightsPerCluster: Int = 64) {
            guard (1...32).contains(clustersX), (1...18).contains(clustersY),
                  (1...32).contains(clustersZ),
                  nearMeters.isFinite, farMeters.isFinite, nearMeters > 0, farMeters > nearMeters,
                  (1...ClusteredLightGrid.maximumIndicesPerCluster).contains(maxLightsPerCluster),
                  clustersX * clustersY * clustersZ <= ClusteredLightGrid.maximumClusters else {
                return nil
            }
            self.clustersX = clustersX
            self.clustersY = clustersY
            self.clustersZ = clustersZ
            self.nearMeters = nearMeters
            self.farMeters = farMeters
            self.maxLightsPerCluster = maxLightsPerCluster
        }

        /// Linear near/far view-space depth interval for depth slice `z` (0..<clustersZ).
        public func sliceDepthRange(z: Int) -> (near: Float, far: Float)? {
            guard (0..<clustersZ).contains(z) else { return nil }
            let ratio = farMeters / nearMeters
            let sliceNear = nearMeters * pow(ratio, Float(z) / Float(clustersZ))
            let sliceFar = nearMeters * pow(ratio, Float(z + 1) / Float(clustersZ))
            return (sliceNear, sliceFar)
        }

        /// Logarithmic depth slice index for a positive view-space depth.
        public func sliceIndex(viewDepth: Float) -> Int? {
            guard viewDepth.isFinite, viewDepth >= nearMeters, viewDepth <= farMeters else { return nil }
            let normalized = log(viewDepth / nearMeters) / log(farMeters / nearMeters)
            return min(max(Int(normalized * Float(clustersZ)), 0), clustersZ - 1)
        }
    }

    public struct LightBounds: Equatable, Sendable {
        /// View-space position (right-handed, negative Z forward).
        public let viewPosition: SIMD3<Float>
        public let radiusMeters: Float

        public init?(viewPosition: SIMD3<Float>, radiusMeters: Float) {
            guard viewPosition.x.isFinite, viewPosition.y.isFinite, viewPosition.z.isFinite,
                  radiusMeters.isFinite, radiusMeters > 0 else { return nil }
            self.viewPosition = viewPosition
            self.radiusMeters = radiusMeters
        }
    }

    /// GPU-aligned header: `(offset, count)` per froxel into `lightIndices`.
    public struct ClusterRange: Equatable, Sendable {
        public let offset: UInt32
        public let count: UInt32
    }

    public let configuration: Configuration
    public let ranges: [ClusterRange]
    public let lightIndices: [UInt16]
    public let truncatedClusterCount: Int

    public var logicalBytes: Int {
        ranges.count * MemoryLayout<ClusterRange>.stride + lightIndices.count * MemoryLayout<UInt16>.stride
    }

    /// Assigns view-space light spheres into froxels using conservative depth and
    /// screen-space AABB projection. Bounded to `maximumLightsPerView`.
    public static func build(configuration: Configuration,
                             lights: [LightBounds],
                             projectionScale: SIMD2<Float>) -> ClusteredLightGrid? {
        guard lights.count <= maximumLightsPerView,
              projectionScale.x.isFinite, projectionScale.x > 0,
              projectionScale.y.isFinite, projectionScale.y > 0 else { return nil }

        let total = configuration.clusterCount
        var buckets = Array(repeating: [UInt16](), count: total)
        var truncated = 0

        for (index, light) in lights.enumerated() {
            let depth = -light.viewPosition.z
            let minDepth = max(depth - light.radiusMeters, configuration.nearMeters)
            let maxDepth = min(depth + light.radiusMeters, configuration.farMeters)
            guard minDepth <= maxDepth,
                  let z0 = configuration.sliceIndex(viewDepth: minDepth),
                  let z1 = configuration.sliceIndex(viewDepth: maxDepth) else { continue }

            // Conservative projected NDC extent across the light sphere's nearest clamped depth.
            let halfX = (light.radiusMeters * projectionScale.x) / minDepth
            let halfY = (light.radiusMeters * projectionScale.y) / minDepth
            let centerNDCX = (light.viewPosition.x * projectionScale.x) / max(depth, configuration.nearMeters)
            let centerNDCY = (light.viewPosition.y * projectionScale.y) / max(depth, configuration.nearMeters)

            let minX = max(Int(floor((centerNDCX - halfX + 1) * 0.5 * Float(configuration.clustersX))), 0)
            let maxX = min(Int(floor((centerNDCX + halfX + 1) * 0.5 * Float(configuration.clustersX))),
                           configuration.clustersX - 1)
            let minY = max(Int(floor((centerNDCY - halfY + 1) * 0.5 * Float(configuration.clustersY))), 0)
            let maxY = min(Int(floor((centerNDCY + halfY + 1) * 0.5 * Float(configuration.clustersY))),
                           configuration.clustersY - 1)
            guard minX <= maxX, minY <= maxY else { continue }

            let lightID = UInt16(index)
            for z in z0...z1 {
                for y in minY...maxY {
                    for x in minX...maxX {
                        let flat = (z * configuration.clustersY + y) * configuration.clustersX + x
                        if buckets[flat].count < configuration.maxLightsPerCluster {
                            buckets[flat].append(lightID)
                        } else {
                            truncated += 1
                        }
                    }
                }
            }
        }

        var ranges: [ClusterRange] = []
        ranges.reserveCapacity(total)
        var packed: [UInt16] = []
        for bucket in buckets {
            ranges.append(ClusterRange(offset: UInt32(packed.count), count: UInt32(bucket.count)))
            packed.append(contentsOf: bucket)
        }
        return ClusteredLightGrid(configuration: configuration, ranges: ranges,
                                  lightIndices: packed, truncatedClusterCount: truncated)
    }

    public func range(x: Int, y: Int, z: Int) -> ClusterRange? {
        guard (0..<configuration.clustersX).contains(x),
              (0..<configuration.clustersY).contains(y),
              (0..<configuration.clustersZ).contains(z) else { return nil }
        return ranges[(z * configuration.clustersY + y) * configuration.clustersX + x]
    }
}
