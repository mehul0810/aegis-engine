import Dispatch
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

    // Compare the artifact to the sources pinned into this build. Accepting
    // only the library-to-manifest digest would also admit the old center-tap
    // Hi-Z implementation, even when packaged with a new executable.
    private static let expectedSources: [String: String] = {
        let shaders: [MetalShaderResources.Source] = [
            .productionForward, .productionForwardV2, .cullInstances, .hizPyramid,
            .batchedSkinning, .screenSpaceEffects, .toneMap
        ]
        return Dictionary(uniqueKeysWithValues: shaders.map {
            ("Shaders/\($0.directory)/\($0.rawValue).metal", $0.expectedDigest)
        })
    }()

    // The packaging tool accepts an explicit deployment target. Keep its
    // macOS variants usable when the host meets that deployment requirement.
    // Metal still decides whether the actual library can run on this device.
    private static func supports(_ target: String) -> Bool {
        guard target.utf8.count <= 48 else { return false }
        for prefix in ["air64-apple-macosx", "air64-apple-macos"] where target.hasPrefix(prefix) {
            let components = target.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(components.count) else { return false }
            let numbers = components.compactMap { value -> Int? in
                guard (1...3).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return Int(value)
            }
            guard numbers.count == components.count, numbers[0] >= 14 else { return false }
            let version = OperatingSystemVersion(majorVersion: numbers[0],
                minorVersion: numbers.count > 1 ? numbers[1] : 0, patchVersion: numbers.count > 2 ? numbers[2] : 0)
            return ProcessInfo.processInfo.isOperatingSystemAtLeast(version)
        }
        return false
    }

    /// Load a build-owned library. The manifest checks compatibility and
    /// integrity. The enclosing application must trust the artifact's origin.
    public static func loadVerified(device: any MTLDevice, directory: URL) throws -> (library: any MTLLibrary, manifest: Manifest) {
        let manifestURL = directory.appendingPathComponent("ProductionPipeline.json")
        let data: Data
        do {
            data = try MetalShaderResources.readOwnedRegularFile(
                manifestURL, maximumBytes: maximumManifestBytes, missingReason: .manifestMissing,
                oversized: LoadError.sizeExceeded)
        } catch SceneSnapshotShaderLibraryFallbackReason.manifestMissing {
            throw LoadError.missingManifest
        } catch LoadError.sizeExceeded {
            throw LoadError.sizeExceeded
        } catch {
            throw LoadError.invalidManifest
        }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.schemaVersion == 1, supports(manifest.target),
              manifest.library == "ProductionPipeline.metallib",
              manifest.byteCount > 0, manifest.byteCount <= maximumLibraryBytes,
              manifest.librarySHA256.utf8.count == 64,
              manifest.sourcesSHA256 == expectedSources else {
            throw LoadError.invalidManifest
        }
        let bytes: Data
        do {
            bytes = try MetalShaderResources.readOwnedRegularFile(
                directory.appendingPathComponent(manifest.library),
                maximumBytes: manifest.byteCount, missingReason: .libraryMissing)
        } catch SceneSnapshotShaderLibraryFallbackReason.libraryMissing {
            throw LoadError.missingLibrary
        } catch {
            throw LoadError.digestMismatch
        }
        guard bytes.count == manifest.byteCount,
              MetalShaderResources.sha256(bytes) == manifest.librarySHA256 else { throw LoadError.digestMismatch }

        let payload = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let library = try device.makeLibrary(data: payload)
        let names = Set(library.functionNames)
        guard names.contains("aegis_cull_instances_v2"), names.contains("aegis_cull_instances_hiz_v2") else {
            throw LoadError.invalidManifest
        }
        return (library, manifest)
    }
}
