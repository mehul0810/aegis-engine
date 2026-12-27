import Foundation
import simd

/// Camera and material choices belong to the offline storefront experiment.
/// Only preintegrated samples cross into the snapshot renderer.
enum StorefrontSpecularView: String, CaseIterable {
    case street, threshold, inside

    private var eyeZ: Double {
        switch self {
        case .street: 4.3
        case .threshold: -1
        case .inside: -2.75
        }
    }

    /// Row-major grid in the plane's tangent/normal and bitangent/normal
    /// ratios. Half-step directions test interpolation without contributing
    /// any samples to it.
    func views(interleaved: Bool) -> [HeldView] {
        let side = interleaved ? 4 : 5
        let offset = interleaved ? 1.5 : 2.0
        return (0..<(side * side)).map { index in
            let x = 0.29 + (Double(index % side) - offset) * 0.14
            let y = 0.89 + (Double(index / side) - offset) * 0.05
            let v = simd_normalize(SIMD3(x, y, eyeZ + 4.504))
            return HeldView(name: "\(rawValue)-\(index)", nv: v.z, sign: 1, azimuth: atan2(y, x))
        }
    }
}

struct StorefrontSpecularCheckPoint: Encodable {
    let viewDirection: SIMD3<Double>
    let coarseOracle, fineOracle, reference: SIMD3<Double>
}
