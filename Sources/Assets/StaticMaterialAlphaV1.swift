/// Offline V1 coverage contract. Base-color RGB is sRGB, while the unassociated
/// alpha byte and the base-color factor's alpha component are both linear.
enum StaticMaterialAlphaV1: Equatable {
    case opaque
    case mask(cutoff: Double, factor: Double)

    init(mode: String?, cutoff: Double?, factor: Double) throws {
        switch mode ?? "OPAQUE" {
        case "OPAQUE":
            // Retain the static importer's existing unit-alpha requirement.
            guard cutoff == nil, factor == 1 else { throw StaticMaterialAlphaError.invalidOpaqueAlpha }
            self = .opaque
        case "MASK":
            let threshold = cutoff ?? 0.5
            guard threshold.isFinite, threshold >= 0, (0...1).contains(factor) else {
                throw StaticMaterialAlphaError.invalidMaskAlpha
            }
            self = .mask(cutoff: threshold, factor: factor)
        case "BLEND":
            throw StaticMaterialAlphaError.unsupportedBlend
        default:
            throw StaticMaterialAlphaError.unknownMode
        }
    }

    func covers(alphaByte: UInt8) -> Bool {
        switch self {
        case .opaque: true
        case let .mask(cutoff, factor): Double(alphaByte) / 255 * factor >= cutoff
        }
    }
}

public enum StaticMaterialAlphaError: Error, Equatable, CustomStringConvertible {
    case unsupportedBlend, unknownMode, invalidOpaqueAlpha, invalidMaskAlpha, maskPackUnavailable

    public var description: String {
        switch self {
        case .unsupportedBlend: "Static material alphaMode BLEND is unsupported."
        case .unknownMode: "Unknown static material alphaMode."
        case .invalidOpaqueAlpha: "An opaque static material requires unit factor alpha and no alphaCutoff."
        case .invalidMaskAlpha: "MASK requires a finite nonnegative cutoff and a factor alpha in 0...1."
        case .maskPackUnavailable: "Opaque packs cannot store MASK. Use compileMask for supported glTF cutouts."
        }
    }
}
