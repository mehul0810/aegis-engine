import AegisCore
import Foundation

/// SwiftPM's generated accessor traps when the entire bundle is missing.
/// Resolve only the package's normal deployment locations, without invoking it.
enum MetalShaderResources {
    private final class Marker {}
    private static let resources = PackageResourceBundle("AegisEngine_AegisMetal.bundle", marker: Marker.self)

    struct Unavailable: LocalizedError, CustomStringConvertible {
        var description: String { "Missing or invalid AegisEngine_AegisMetal.bundle. Restore the matching Metal resources." }
        var errorDescription: String? { description }
    }

    static func locate() -> Bundle? { resources.locate() }

    static func require() throws -> Bundle {
        guard let bundle = locate() else { throw Unavailable() }
        return bundle
    }
}
