import simd

/// Why a diagnostic frame has no previous camera transform. This is not a per-pixel history verdict.
public enum StreetMotionResetReason: Equatable, Sendable {
    case initial, cameraCut, cameraReset, resize, skippedFrame, invalidInput, submissionFailed
}

/// A transform pair does not establish that a previous pixel is unoccluded or reusable.
public enum StreetMotionFrameStatus: Equatable, Sendable {
    case noPrevious(StreetMotionResetReason)
    case paired
}

/// Public rendering supplies unjittered world-to-Metal-clip transforms. The package-only
/// offscreen jitter reference instead records its shifted raster transforms.
public struct StreetMotionFrame: Sendable {
    public let status: StreetMotionFrameStatus
    public let currentViewProjection: simd_float4x4
    public let previousViewProjection: simd_float4x4?
    public let width: Int
    public let height: Int
    let driving: Bool
}

/// State is advanced only after the corresponding GPU command has completed successfully.
struct StreetMotionHistory {
    private struct Previous {
        let matrix: simd_float4x4
        let width: Int
        let height: Int
        let cameraEpoch: UInt64
        let driving: Bool
    }
    private var previous: Previous?
    private(set) var resetReason: StreetMotionResetReason = .initial

    static func supports(width: Int, height: Int, validateStaticHistory: Bool = false) -> Bool {
        // Motion-only: 20 bytes/pixel, 192 MiB. History: 28 bytes/pixel, 256 MiB.
        guard (1...4096).contains(width), (1...2160).contains(height) else { return false }
        return width * height * (validateStaticHistory ? 28 : 20) <= (validateStaticHistory ? 256 : 192) * 1024 * 1024
    }

    private static func valid(_ matrix: simd_float4x4) -> Bool {
        for column in 0..<4 { for row in 0..<4 {
            let value = matrix[column][row]
            if !value.isFinite || abs(value) > 1_000_000 { return false }
        }}
        func double(_ value: SIMD4<Float>) -> SIMD4<Double> {
            SIMD4(Double(value.x), Double(value.y), Double(value.z), Double(value.w))
        }
        let d = simd_determinant(simd_double4x4(columns: (double(matrix.columns.0), double(matrix.columns.1),
                                                            double(matrix.columns.2), double(matrix.columns.3))))
        return d.isFinite && abs(d) > 1e-12
    }

    mutating func invalidate(_ reason: StreetMotionResetReason) {
        previous = nil
        resetReason = reason
    }

    mutating func prepare(matrix: simd_float4x4, width: Int, height: Int, cameraEpoch: UInt64,
                          driving: Bool = false, validateStaticHistory: Bool = false) -> StreetMotionFrame? {
        guard Self.supports(width: width, height: height, validateStaticHistory: validateStaticHistory), Self.valid(matrix) else {
            invalidate(.invalidInput)
            return nil
        }
        if let prior = previous {
            if prior.width != width || prior.height != height { invalidate(.resize) }
            else if prior.cameraEpoch != cameraEpoch { invalidate(.cameraReset) }
            else if prior.driving != driving { invalidate(.cameraCut) }
        }
        return StreetMotionFrame(status: previous == nil ? .noPrevious(resetReason) : .paired,
                                 currentViewProjection: matrix, previousViewProjection: previous?.matrix,
                                 width: width, height: height, driving: driving)
    }

    mutating func complete(_ frame: StreetMotionFrame, cameraEpoch: UInt64) {
        previous = Previous(matrix: frame.currentViewProjection, width: frame.width, height: frame.height,
                            cameraEpoch: cameraEpoch, driving: frame.driving)
    }
}
