import CryptoKit
import Foundation
import Metal

/// Verified loader for precompiled `ProductionPipeline.metallib` + `ProductionPipeline.json`
/// artifacts emitted by `Scripts/compile-production-metallib.py`, with explicit SHA-256 verification.
public enum ProductionMetalLibraryLoader {
    public struct Manifest: Decodable, Equatable, Sendable {
        public let schemaVersion: Int
        public let target: String
        public let library: String
        public let byteCount: Int
        public let librarySHA256: String
        public let sourcesSHA256: [String: String]
    }

    public enum LoadError: Error, Equatable {
        case missingManifest
        case invalidManifest
        case missingLibrary
        case digestMismatch
        case sizeExceeded
    }

    public static let maximumManifestBytes = 16 * 1_024
    public static let maximumLibraryBytes = 16 * 1_024 * 1_024

    /// Loads and cryptographically verifies `ProductionPipeline.metallib` from `directory`.
    public static func loadVerified(device: any MTLDevice, directory: URL) throws -> (library: any MTLLibrary, manifest: Manifest) {
        let manifestURL = directory.appendingPathComponent("ProductionPipeline.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw LoadError.missingManifest
        }
        let manifestData = try Data(contentsOf: manifestURL)
        guard manifestData.count <= maximumManifestBytes else { throw LoadError.sizeExceeded }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: manifestData),
              manifest.schemaVersion == 1,
              manifest.library == "ProductionPipeline.metallib",
              manifest.byteCount > 0, manifest.byteCount <= maximumLibraryBytes,
              manifest.librarySHA256.count == 64 else {
            throw LoadError.invalidManifest
        }

        let libURL = directory.appendingPathComponent(manifest.library)
        guard FileManager.default.fileExists(atPath: libURL.path) else {
            throw LoadError.missingLibrary
        }
        let libData = try Data(contentsOf: libURL)
        guard libData.count == manifest.byteCount else { throw LoadError.digestMismatch }
        let actualHash = SHA256.hash(data: libData).map { String(format: "%02x", $0) }.joined()
        guard actualHash == manifest.librarySHA256 else { throw LoadError.digestMismatch }

        let library = try device.makeLibrary(URL: libURL)
        return (library, manifest)
    }
}
