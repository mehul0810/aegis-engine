import AegisCore
import Foundation

extension SkinnedMeshPack {
    /// Optional independent measurement gate. Ordinary V1/V2 pack callers
    /// keep their existing behavior without implying measured anatomy.
    public enum MeasurementRejection: Error {
        case missingBody
        case unmatchedReference
        case outsideTolerance(SkeletalBody.MeasurementComparison)
    }

    /// Verify the rest-space profile before encoding and again against the
    /// actual bounded V2 representation (which normalizes read transforms).
    /// Only return bytes when both comparisons accept the frozen reference.
    public static func encode(binding: SkinBinding, clip: SkeletalClip, body: SkeletalBody,
                              measurementReference: SkeletalBody.MeasurementReference,
                              limits: Limits = .lab) throws -> Data {
        try requireMeasurements(body, reference: measurementReference)
        let bytes = try encode(binding: binding, clip: clip, body: body, limits: limits)
        _ = try decode(bytes, measurementReference: measurementReference, limits: limits)
        return bytes
    }

    /// Validate the actual loaded body before exposing an asset to a caller
    /// that requires independent measurements. Does not mutate a live rig.
    public static func decode(_ data: Data, measurementReference: SkeletalBody.MeasurementReference,
                              limits: Limits = .lab) throws -> Asset {
        let asset = try decode(data, limits: limits)
        try requireMeasurements(asset.body, reference: measurementReference)
        return asset
    }

    /// Preserve bounded file reads and the original no-final-symlink policy.
    public static func read(from url: URL, measurementReference: SkeletalBody.MeasurementReference,
                            limits: Limits = .lab) throws -> Asset {
        let asset = try read(from: url, limits: limits)
        try requireMeasurements(asset.body, reference: measurementReference)
        return asset
    }

    private static func requireMeasurements(_ body: SkeletalBody?,
                                            reference: SkeletalBody.MeasurementReference) throws {
        guard let body else { throw MeasurementRejection.missingBody }
        guard let result = body.compareMeasurements(to: reference) else {
            throw MeasurementRejection.unmatchedReference
        }
        guard result.accepted else { throw MeasurementRejection.outsideTolerance(result) }
    }
}
