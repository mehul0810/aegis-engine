import Metal
import simd

/// Bounded GPU-driven frustum culling and indirect draw batch descriptor.
/// Designed to replace per-frame CPU scan/sort at 65k+ instances with compute
/// compaction into `MTLDrawIndexedPrimitivesIndirectArguments` buffers.
public struct GPUCullPlan: Sendable {
    public static let maximumInstances = 262_144
    public static let maximumBatches = 4_096

    /// Six world/view-space inward-facing frustum planes: `(nx, ny, nz, d)`.
    public struct FrustumPlanes: Equatable, Sendable {
        public let left: SIMD4<Float>
        public let right: SIMD4<Float>
        public let bottom: SIMD4<Float>
        public let top: SIMD4<Float>
        public let near: SIMD4<Float>
        public let far: SIMD4<Float>

        // Row subtraction can destroy the scale of the original projection.
        // Retain the absolute coefficients of both inputs in normalized
        // plane units. The Metal struct uses this same order.
        let leftScale, rightScale, bottomScale, topScale, nearScale, farScale: SIMD4<Float>

        public init(viewProjection m: simd_float4x4) {
            func row(_ r: Int) -> SIMD4<Float> {
                SIMD4(m[0][r], m[1][r], m[2][r], m[3][r])
            }
            func plane(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> (SIMD4<Float>, SIMD4<Float>) {
                let p = a + b
                let len = simd_length(SIMD3(p.x, p.y, p.z))
                guard len > 1e-8 else { return (.zero, .zero) }
                return (p / len, (simd_abs(a) + simd_abs(b)) / len)
            }
            let r0 = row(0), r1 = row(1), r2 = row(2), r3 = row(3)
            (left, leftScale) = plane(r3, r0)
            (right, rightScale) = plane(r3, -r0)
            (bottom, bottomScale) = plane(r3, r1)
            (top, topScale) = plane(r3, -r1)
            (near, nearScale) = plane(r2, .zero) // Metal clip Z in [0, 1]
            (far, farScale) = plane(r3, -r2)
        }

        public func intersectsSphere(center: SIMD3<Float>, radius: Float) -> Bool {
            guard radius >= 0, radius.isFinite,
                  center.x.isFinite, center.y.isFinite, center.z.isFinite else { return false }
            let point = SIMD4(center, 1)
            let extent = SIMD4(simd_abs(center) + radius, 1)
            func inside(_ plane: SIMD4<Float>, _ scale: SIMD4<Float>) -> Bool {
                // Allow 16 Float ULPs at the scale of the uncombined clip
                // rows, including the sphere's extent. Uncertainty is visible.
                let margin = max(1, simd_dot(scale, extent)) * 0x1p-19
                return !(simd_dot(plane, point) < -radius - margin)
            }
            return inside(left, leftScale) && inside(right, rightScale)
                && inside(bottom, bottomScale) && inside(top, topScale)
                && inside(near, nearScale) && inside(far, farScale)
        }
    }

    /// 16-byte GPU-aligned bounding sphere + batch identifier (`w`).
    public struct InstanceBound: Equatable, Sendable {
        public let centerAndRadius: SIMD4<Float>
        public let batchIndex: UInt32
        public let lodMask: UInt32
        public let flags: UInt32
        public let reserved: UInt32

        public init(center: SIMD3<Float>, radius: Float, batchIndex: UInt32,
                    lodMask: UInt32 = 1, flags: UInt32 = 0) {
            self.centerAndRadius = SIMD4(center.x, center.y, center.z, max(radius, 0))
            self.batchIndex = batchIndex
            self.lodMask = lodMask
            self.flags = flags
            self.reserved = 0
        }
    }

    public let instanceCount: Int
    public let batchCount: Int

    public var indirectArgumentsBytes: Int {
        batchCount * MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride
    }

    public var visibleIndexBufferBytes: Int {
        instanceCount * MemoryLayout<UInt32>.stride
    }

    public var instanceBoundsBytes: Int {
        instanceCount * MemoryLayout<InstanceBound>.stride
    }

    public var totalLogicalBytes: Int {
        indirectArgumentsBytes + visibleIndexBufferBytes + instanceBoundsBytes
    }

    public init?(instanceCount: Int, batchCount: Int, maximumBytes: Int) {
        guard (1...Self.maximumInstances).contains(instanceCount),
              (1...Self.maximumBatches).contains(batchCount),
              maximumBytes > 0 else { return nil }
        self.instanceCount = instanceCount
        self.batchCount = batchCount
        guard totalLogicalBytes <= maximumBytes else { return nil }
    }
}
