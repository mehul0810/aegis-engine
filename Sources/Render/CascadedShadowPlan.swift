import Foundation
import simd

/// Practical Split Scheme (PSSM) cascaded directional shadow planner supporting 1–4 cascades
/// with texel-snapped orthographic projections to eliminate swimming on camera movement.
public struct CascadedShadowPlan: Equatable, Sendable {
    public static let maximumCascades = 4

    public struct Cascade: Equatable, Sendable {
        public let splitNearMeters: Float
        public let splitFarMeters: Float
        public let radiusMeters: Float
        public let texelSizeMeters: Float
        public let viewProjection: simd_float4x4
    }

    public let resolution: Int
    public let blendFactor: Float
    public let cascades: [Cascade]

    /// Computes texel-snapped cascade matrices for a right-handed view frustum.
    public init?(cascadeCount: Int = 4,
                 resolution: Int = 2_048,
                 nearMeters: Float = 0.1,
                 farMeters: Float = 200.0,
                 lambda: Float = 0.65,
                 fovYRadians: Float,
                 aspectRatio: Float,
                 cameraView: simd_float4x4,
                 sunDirectionTowardLight: SIMD3<Float>,
                 casterPaddingMeters: Float = 40.0) {
        guard (1...Self.maximumCascades).contains(cascadeCount),
              [512, 1_024, 2_048, 4_096].contains(resolution),
              nearMeters.isFinite, farMeters.isFinite, nearMeters > 0, farMeters > nearMeters,
              (0...1).contains(lambda),
              fovYRadians.isFinite, fovYRadians > 0.05, fovYRadians < .pi - 0.05,
              aspectRatio.isFinite, aspectRatio > 0.1,
              casterPaddingMeters.isFinite, casterPaddingMeters >= 0,
              simd_length_squared(sunDirectionTowardLight) > 1e-6 else { return nil }

        let sun = simd_normalize(sunDirectionTowardLight)
        let refUp = abs(sun.y) > 0.99 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 1, 0)
        let right = simd_normalize(simd_cross(refUp, sun))
        let up = simd_cross(sun, right)

        // Invert rigid camera view matrix to get world-space camera basis and eye position.
        let invView = cameraView.inverse
        let eye = SIMD3(invView.columns.3.x, invView.columns.3.y, invView.columns.3.z)
        let camRight = SIMD3(invView.columns.0.x, invView.columns.0.y, invView.columns.0.z)
        let camUp = SIMD3(invView.columns.1.x, invView.columns.1.y, invView.columns.1.z)
        let camForward = -SIMD3(invView.columns.2.x, invView.columns.2.y, invView.columns.2.z)

        let tanHalfY = tan(fovYRadians * 0.5)
        let tanHalfX = tanHalfY * aspectRatio

        var built: [Cascade] = []
        built.reserveCapacity(cascadeCount)
        var prevSplit = nearMeters
        let ratio = farMeters / nearMeters
        let span = farMeters - nearMeters

        for i in 0..<cascadeCount {
            let p = Float(i + 1) / Float(cascadeCount)
            let logSplit = nearMeters * pow(ratio, p)
            let linSplit = nearMeters + span * p
            let splitFar = lambda * logSplit + (1 - lambda) * linSplit

            // Bounding sphere enclosing the frustum slice [prevSplit, splitFar].
            let nearH = prevSplit * tanHalfY
            let nearW = prevSplit * tanHalfX
            let farH = splitFar * tanHalfY
            let farW = splitFar * tanHalfX
            let mid = (prevSplit + splitFar) * 0.5
            let center = eye + camForward * mid

            var radius: Float = 0
            for sx in [Float(-1), 1] {
                for sy in [Float(-1), 1] {
                    let cn = eye + camForward * prevSplit + camRight * (sx * nearW) + camUp * (sy * nearH)
                    let cf = eye + camForward * splitFar + camRight * (sx * farW) + camUp * (sy * farH)
                    radius = max(radius, simd_distance(center, cn), simd_distance(center, cf))
                }
            }
            // Quantize radius to avoid sub-texel breathing when rotating the camera.
            radius = max(ceil(radius * 4) * 0.25, 0.5)
            let texel = (2 * radius) / Float(resolution)

            let snappedX = (simd_dot(right, center) / texel).rounded() * texel
            let snappedY = (simd_dot(up, center) / texel).rounded() * texel
            let snappedZ = (simd_dot(sun, center) / texel).rounded() * texel
            let snappedCenter = right * snappedX + up * snappedY + sun * snappedZ

            let lightEye = snappedCenter + sun * (radius + casterPaddingMeters)
            let depthRange = 2 * radius + casterPaddingMeters

            let viewMat = simd_float4x4(columns: (
                SIMD4(right.x, up.x, sun.x, 0),
                SIMD4(right.y, up.y, sun.y, 0),
                SIMD4(right.z, up.z, sun.z, 0),
                SIMD4(-simd_dot(right, lightEye), -simd_dot(up, lightEye), -simd_dot(sun, lightEye), 1)
            ))
            let orthoMat = simd_float4x4(columns: (
                SIMD4(1 / radius, 0, 0, 0),
                SIMD4(0, 1 / radius, 0, 0),
                SIMD4(0, 0, -1 / depthRange, 0),
                SIMD4(0, 0, 0, 1)
            ))

            built.append(Cascade(
                splitNearMeters: prevSplit,
                splitFarMeters: splitFar,
                radiusMeters: radius,
                texelSizeMeters: texel,
                viewProjection: orthoMat * viewMat
            ))
            prevSplit = splitFar
        }

        self.resolution = resolution
        self.blendFactor = lambda
        self.cascades = built
    }

    /// Selects the tightest cascade index covering a positive linear view-space depth.
    public func cascadeIndex(forViewDepth depth: Float) -> Int {
        for (idx, c) in cascades.enumerated() where depth <= c.splitFarMeters {
            return idx
        }
        return cascades.count - 1
    }
}
