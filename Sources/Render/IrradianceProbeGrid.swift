import Foundation
import simd

/// Bounded 3D world-space L2 Spherical Harmonic irradiance probe grid with trilinear
/// interpolation and normal-bias visibility weighting for localized indirect GI.
public struct IrradianceProbeGrid: Sendable {
    public static let maximumProbes = 16 * 8 * 16 // 2,048 probes

    /// 9-band L2 real SH irradiance coefficients (144 bytes per probe, 16-byte aligned).
    public struct Probe: Equatable, Sendable {
        public var sh: (
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
        )

        public init(sh: (
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
        )) {
            self.sh = sh
        }

        public static func == (lhs: Probe, rhs: Probe) -> Bool {
            lhs.sh.0 == rhs.sh.0 && lhs.sh.1 == rhs.sh.1 && lhs.sh.2 == rhs.sh.2 &&
            lhs.sh.3 == rhs.sh.3 && lhs.sh.4 == rhs.sh.4 && lhs.sh.5 == rhs.sh.5 &&
            lhs.sh.6 == rhs.sh.6 && lhs.sh.7 == rhs.sh.7 && lhs.sh.8 == rhs.sh.8
        }

        public static func constantAmbient(_ rgb: SIMD3<Float>) -> Probe {
            let dc = SIMD4<Float>(rgb * 3.5449077, 0) // sqrt(4*pi) * rgb so L0 evaluates to rgb
            return Probe(sh: (dc, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero))
        }

        /// Evaluates diffuse irradiance in linear RGB for a unit surface normal (+Y up).
        public func evaluate(normal nIn: SIMD3<Float>) -> SIMD3<Float> {
            let n = simd_length_squared(nIn) > 1e-8 ? simd_normalize(nIn) : SIMD3(0, 1, 0)
            let b: [Float] = [
                0.282095,
                0.488603 * n.y,
                0.488603 * n.z,
                0.488603 * n.x,
                1.092548 * n.x * n.y,
                1.092548 * n.y * n.z,
                0.315392 * (3 * n.z * n.z - 1),
                1.092548 * n.x * n.z,
                0.546274 * (n.x * n.x - n.y * n.y)
            ]
            let c = [sh.0, sh.1, sh.2, sh.3, sh.4, sh.5, sh.6, sh.7, sh.8]
            var result = SIMD3<Float>.zero
            for i in 0..<9 {
                result += SIMD3(c[i].x, c[i].y, c[i].z) * b[i]
            }
            return simd_max(result, .zero)
        }
    }

    public let origin: SIMD3<Float>
    public let spacing: SIMD3<Float>
    public let countX: Int
    public let countY: Int
    public let countZ: Int
    public var probes: [Probe]

    public var logicalBytes: Int {
        probes.count * 9 * MemoryLayout<SIMD4<Float>>.stride
    }

    public init?(origin: SIMD3<Float>, spacing: SIMD3<Float>,
                 countX: Int, countY: Int, countZ: Int,
                 fill: Probe = .constantAmbient(SIMD3(0.2, 0.22, 0.25))) {
        guard (1...32).contains(countX), (1...16).contains(countY), (1...32).contains(countZ),
              countX * countY * countZ <= Self.maximumProbes,
              spacing.x.isFinite, spacing.y.isFinite, spacing.z.isFinite,
              spacing.x > 0, spacing.y > 0, spacing.z > 0,
              origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return nil }
        self.origin = origin
        self.spacing = spacing
        self.countX = countX
        self.countY = countY
        self.countZ = countZ
        self.probes = Array(repeating: fill, count: countX * countY * countZ)
    }

    public func probeIndex(x: Int, y: Int, z: Int) -> Int? {
        guard (0..<countX).contains(x), (0..<countY).contains(y), (0..<countZ).contains(z) else { return nil }
        return (z * countY + y) * countX + x
    }

    public mutating func setProbe(x: Int, y: Int, z: Int, _ probe: Probe) -> Bool {
        guard let idx = probeIndex(x: x, y: y, z: z) else { return false }
        probes[idx] = probe
        return true
    }

    /// Trilinearly interpolates indirect irradiance across the 8 enclosing probes with
    /// normal-direction visibility weighting (prevents back-wall light leaking).
    public func sampleIrradiance(worldPosition: SIMD3<Float>, normal nIn: SIMD3<Float>,
                                 normalBiasMeters: Float = 0.15) -> SIMD3<Float> {
        let n = simd_length_squared(nIn) > 1e-8 ? simd_normalize(nIn) : SIMD3(0, 1, 0)
        let biased = worldPosition + n * normalBiasMeters
        let gridPos = (biased - origin) / spacing
        let gx = min(max(gridPos.x, 0), Float(countX - 1))
        let gy = min(max(gridPos.y, 0), Float(countY - 1))
        let gz = min(max(gridPos.z, 0), Float(countZ - 1))

        let x0 = min(Int(floor(gx)), countX - 1)
        let y0 = min(Int(floor(gy)), countY - 1)
        let z0 = min(Int(floor(gz)), countZ - 1)
        let x1 = min(x0 + 1, countX - 1)
        let y1 = min(y0 + 1, countY - 1)
        let z1 = min(z0 + 1, countZ - 1)

        let tx = gx - Float(x0)
        let ty = gy - Float(y0)
        let tz = gz - Float(z0)

        var accum = SIMD3<Float>.zero
        var weightSum: Float = 0
        for dz in 0...1 {
            let z = dz == 0 ? z0 : z1
            let wz = dz == 0 ? (1 - tz) : tz
            for dy in 0...1 {
                let y = dy == 0 ? y0 : y1
                let wy = dy == 0 ? (1 - ty) : ty
                for dx in 0...1 {
                    let x = dx == 0 ? x0 : x1
                    let wx = dx == 0 ? (1 - tx) : tx
                    let probePos = origin + SIMD3(Float(x), Float(y), Float(z)) * spacing
                    let toProbe = probePos - biased
                    let dist = simd_length(toProbe)
                    let vis = dist > 1e-4 ? max(0.05, (simd_dot(n, toProbe / dist) + 1.0) * 0.5) : 1.0
                    let w = wx * wy * wz * vis
                    if let idx = probeIndex(x: x, y: y, z: z) {
                        accum += probes[idx].evaluate(normal: n) * w
                        weightSum += w
                    }
                }
            }
        }
        return weightSum > 1e-6 ? accum / weightSum : .zero
    }
}
