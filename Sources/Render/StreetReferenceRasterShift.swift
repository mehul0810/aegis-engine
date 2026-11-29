import simd

// Package-only reference; shifts rasterized geometry in target pixels, X right and Y down.
package enum StreetReferenceRasterShift {
    package static func matrix(_ shift: SIMD2<Float>, width: Int, height: Int) -> simd_float4x4? {
        guard shift.x.isFinite, shift.y.isFinite, abs(shift.x)<0.5, abs(shift.y)<0.5,
              width>0, height>0, width<=4096, height<=2160 else { return nil }
        var result=matrix_identity_float4x4
        result.columns.3.x=2*shift.x/Float(width)
        result.columns.3.y = -2*shift.y/Float(height)
        return result
    }
}
