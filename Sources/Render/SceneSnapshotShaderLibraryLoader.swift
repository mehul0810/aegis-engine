import CryptoKit
import Foundation
import Metal

/// Selects how the generic scene renderer obtains its Metal shader library.
public enum SceneSnapshotShaderLibraryMode: Sendable, Equatable {
    /// Compile the bundled shader source, preserving the current renderer behavior.
    case source
    /// Prefer the verified bundled library and compile source if the artifact is unavailable or invalid.
    case bundledWithSourceFallback
}

struct SceneSnapshotMetalLibraryManifest: Decodable, Equatable {
    let schemaVersion: Int
    let shaderABI: Int
    let metalTarget: String
    let language: String
    let sourceSHA256: String
    let requiredFunctions: [String: [String]]
    let library: String
    let byteCount: Int
    let librarySHA256: String
}

enum SceneSnapshotShaderLibraryError: Error, Equatable {
    case invalidArtifact
    case invalidLibrary
    case sourceUnavailable
}

enum SceneSnapshotShaderLibraryLoader {
    static let libraryName = "SceneSnapshot.metallib"
    static let manifestName = "SceneSnapshot.json"
    static let maximumLibraryBytes = 8 * 1024 * 1024
    static let maximumManifestBytes = 4 * 1024
    static let schemaVersion = 1
    static let shaderABI = 3
    static let metalTarget = "air64-apple-macos14.0"
    static let language = "metal3.1"
    // Update these pins alongside the offline builder when shader sources or its Metal toolchain change.
    static let sourceSHA256 = "7058eeffc8ed33fcfc4edf101582bb803c8fc220bac76f55246b8ef4bd935556"
    static let librarySHA256 = "d490dfb163e9e13b71cba351b2f2aaaf4ff1fe80b7a9ac1d320c13b0682e6151"
    static let requiredFunctions = [
        "vertex": ["street_snapshot_vertex", "street_snapshot_vertex_tangent"],
        "fragment": [
            "street_fragment", "street_fragment_hdr", "street_fragment_material",
            "street_snapshot_fragment_textured", "street_snapshot_fragment_textured_hdr",
            "street_snapshot_fragment_material_textured", "street_snapshot_fragment_material_mapped",
        ],
    ]

    static func load(device: any MTLDevice,
                     bundle: Bundle = .module,
                     mode: SceneSnapshotShaderLibraryMode = .source) throws -> any MTLLibrary {
        let libraryURL = bundle.url(forResource: "SceneSnapshot", withExtension: "metallib",
                                    subdirectory: "Geometry/Precompiled")
        let manifestURL = bundle.url(forResource: "SceneSnapshot", withExtension: "json",
                                     subdirectory: "Geometry/Precompiled")
        return try load(device: device, libraryURL: libraryURL, manifestURL: manifestURL,
                        sourceURL: sourceURL(in: bundle), mode: mode)
    }

    static func sourceURL(in bundle: Bundle = .module) -> URL? {
        bundle.url(forResource: "Street", withExtension: "metal", subdirectory: "Geometry")
    }

    static func load(device: any MTLDevice,
                     libraryURL: URL?,
                     manifestURL: URL?,
                     sourceURL: URL?,
                     mode: SceneSnapshotShaderLibraryMode = .source) throws -> any MTLLibrary {
        if mode == .source {
            return try loadSource(device: device, sourceURL: sourceURL)
        }
        return try selectLibrary(
            bundled: {
                guard let libraryURL, let manifestURL else {
                    throw SceneSnapshotShaderLibraryError.invalidArtifact
                }
                let verifiedURL = try verifiedLibraryURL(
                    libraryURL: libraryURL,
                    manifestURL: manifestURL,
                    expectedLibrarySHA256: librarySHA256
                )
                let library: any MTLLibrary
                do {
                    library = try device.makeLibrary(URL: verifiedURL)
                } catch {
                    throw SceneSnapshotShaderLibraryError.invalidLibrary
                }
                try validateFunctions(in: library)
                return library
            },
            source: { try loadSource(device: device, sourceURL: sourceURL) }
        )
    }

    private static func loadSource(device: any MTLDevice, sourceURL: URL?) throws -> any MTLLibrary {
        guard let sourceURL else { throw SceneSnapshotShaderLibraryError.sourceUnavailable }
        let source: String
        do {
            source = try String(contentsOf: sourceURL, encoding: .utf8)
        } catch {
            throw SceneSnapshotShaderLibraryError.sourceUnavailable
        }
        return try device.makeLibrary(source: source, options: nil)
    }

    static func selectLibrary<Library>(
        bundled: () throws -> Library,
        source: () throws -> Library
    ) throws -> Library {
        do {
            return try bundled()
        } catch {
            return try source()
        }
    }

    static func verifiedLibraryURL(libraryURL: URL,
                                   manifestURL: URL,
                                   expectedLibrarySHA256: String) throws -> URL {
        do {
            let libraryData = try readRegularFile(libraryURL, maximumBytes: maximumLibraryBytes)
            let manifestData = try readRegularFile(manifestURL, maximumBytes: maximumManifestBytes)
            guard libraryData.starts(with: Data("MTLB".utf8)) else {
                throw SceneSnapshotShaderLibraryError.invalidArtifact
            }
            let manifest = try JSONDecoder().decode(SceneSnapshotMetalLibraryManifest.self, from: manifestData)
            guard manifest.schemaVersion == schemaVersion,
                  manifest.shaderABI == shaderABI,
                  manifest.metalTarget == metalTarget,
                  manifest.language == language,
                  manifest.sourceSHA256 == sourceSHA256,
                  manifest.requiredFunctions == requiredFunctions,
                  manifest.library == libraryName,
                  libraryURL.lastPathComponent == libraryName,
                  manifest.byteCount == libraryData.count,
                  manifest.librarySHA256 == expectedLibrarySHA256,
                  expectedLibrarySHA256 == sha256(libraryData) else {
                throw SceneSnapshotShaderLibraryError.invalidArtifact
            }
            return libraryURL
        } catch let error as SceneSnapshotShaderLibraryError {
            throw error
        } catch {
            throw SceneSnapshotShaderLibraryError.invalidArtifact
        }
    }

    private static func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.intValue > 0,
              size.intValue <= maximumBytes else {
            throw SceneSnapshotShaderLibraryError.invalidArtifact
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func validateFunctions(in library: any MTLLibrary) throws {
        for name in requiredFunctions["vertex"] ?? [] {
            guard let function = library.makeFunction(name: name), function.functionType == .vertex else {
                throw SceneSnapshotShaderLibraryError.invalidLibrary
            }
        }
        for name in requiredFunctions["fragment"] ?? [] {
            guard let function = library.makeFunction(name: name), function.functionType == .fragment else {
                throw SceneSnapshotShaderLibraryError.invalidLibrary
            }
        }
    }
}
