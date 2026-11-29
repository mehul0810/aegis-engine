import simd

// Package-only contract for the single built-in synthetic car reference.
// These are not scene/entity identifiers or an engine consumer API.
package struct StreetRigidFixtureVertex {
    package let point: SIMD4<Float>
    package let normal: SIMD4<Float>
    package let texcoord: SIMD4<Float>
}
package struct StreetRigidFixturePart {
    package let originHeading: SIMD4<Float>
    package let scaleMaterial: SIMD4<Float>
    package let color: SIMD4<Float>
}
package enum StreetRigidFixture {
    package static let partCount = 11
    package static let facesPerPart = 6
    // Zero is reserved for background and non-car geometry in this separate texture.
    package static func identity(part: Int, face: Int) -> UInt16? {
        guard (0..<partCount).contains(part), (0..<facesPerPart).contains(face) else { return nil }
        return UInt16(part*facesPerPart+face+1)
    }
}
