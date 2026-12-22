import Foundation

/// SwiftPM's generated accessor traps when the entire bundle is missing.
/// Resolve only the package's normal deployment locations, without invoking it.
enum MetalShaderResources {
    private final class Marker {}
    static let name = "AegisEngine_AegisMetal.bundle"

    struct Unavailable: LocalizedError, CustomStringConvertible {
        var description: String { "Missing or invalid \(MetalShaderResources.name). Restore the matching Metal resources." }
        var errorDescription: String? { description }
    }

    static func locate() -> Bundle? {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["PACKAGE_RESOURCE_BUNDLE_PATH"] ?? environment["PACKAGE_RESOURCE_BUNDLE_URL"],
           override.hasPrefix("/"), let bundle = find(in: URL(fileURLWithPath: override)) {
            return bundle
        }
        #endif
        let owner = Bundle(for: Marker.self)
        if let bundle = find(in: Bundle.main.resourceURL)
            ?? find(in: owner.resourceURL)
            ?? find(in: Bundle.main.bundleURL) {
            return bundle
        }
        // Classic SwiftPM places resources beside its XCTest plug-in.
        // Never search a parent directory in a shipping app or CLI.
        guard owner.bundleURL.pathExtension == "xctest" else { return nil }
        return find(in: owner.bundleURL.deletingLastPathComponent())
    }

    private static func find(in directory: URL?) -> Bundle? {
        guard let url = directory?.appendingPathComponent(name, isDirectory: true) else { return nil }
        return Bundle(url: url)
    }

    static func require() throws -> Bundle {
        guard let bundle = locate() else { throw Unavailable() }
        return bundle
    }
}
