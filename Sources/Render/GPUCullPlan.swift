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

        public init(viewProjection m: simd_float4x4) {
            func row(_ r: Int) -> SIMD4<Float> {
                SIMD4(m[0][r], m[1][r], m[2][r], m[3][r])
            }
            func normalizePlane(_ p: SIMD4<Float>) -> SIMD4<Float> {
                let n = SIMD3(p.x, p.y, p.z)
                let len = simd_length(n)
                return len > 1e-8 ? p / len : .zero
            }
            let r0 = row(0), r1 = row(1), r2 = row(2), r3 = row(3)
            left = normalizePlane(r3 + r0)
            right = normalizePlane(r3 - r0)
            bottom = normalizePlane(r3 + r1)
            top = normalizePlane(r3 - r1)
            near = normalizePlane(r2) // Metal clip Z in [0, 1]
            far = normalizePlane(r3 - r2)
        }

        public func intersectsSphere(center: SIMD3<Float>, radius: Float) -> Bool {
            guard radius >= 0, radius.isFinite,
                  center.x.isFinite, center.y.isFinite, center.z.isFinite else { return false }
            let planes = [left, right, bottom, top, near, far]
            return planes.allSatisfy { p in
                simd_dot(SIMD3(p.x, p.y, p.z), center) + p.w >= -radius
            }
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
