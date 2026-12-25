import Dispatch
import Foundation
import Metal

/// Selects how the generic scene renderer obtains its Metal shader library.
public enum SceneSnapshotShaderLibraryMode: Sendable, Equatable {
    /// Compile the bundled shader source, preserving the current renderer behavior.
    case source
    /// Prefer the verified library from `shaderLibraryBundle` (or AegisMetal's bundle when nil),
    /// then compile AegisMetal's source if the artifact is unavailable or invalid.
    case bundledWithSourceFallback
}

/// Identifies a source fallback without exposing file paths or Metal error details.
public enum SceneSnapshotShaderLibraryFallbackReason: Error, Sendable, Equatable {
    case libraryMissing
    case manifestMissing
    case invalidArtifact
    case incompatibleArtifact
    case digestMismatch
    case metalRejected
}

/// Reports which shader-library path a renderer selected.
public enum SceneSnapshotShaderLibrarySelection: Sendable, Equatable {
    case source
    case bundled
    case sourceFallback(SceneSnapshotShaderLibraryFallbackReason)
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
    case sourceUnavailable
}

struct SceneSnapshotShaderLibraryLoadResult {
    let library: any MTLLibrary
    let selection: SceneSnapshotShaderLibrarySelection
}

enum SceneSnapshotShaderLibraryLoader {
    static let libraryName = "SceneSnapshot.metallib"
    static let manifestName = "SceneSnapshot.json"
    static let maximumLibraryBytes = 8 * 1024 * 1024
    static let maximumManifestBytes = 4 * 1024
    static let schemaVersion = 1
    static let shaderABI = 21
    static let metalTarget = "air64-apple-macos14.0"
    static let language = "metal3.1"
    // Update these pins alongside the offline builder when shader sources or its Metal toolchain change.
    static let sourceSHA256 = "94cb835f93456efc289e17227e116590299d13414f9a76d85ac0678e4bce0f26"
    static let librarySHA256 = "25768c4a2ea585d9541c13213a9a0ac416ea852bb05249f5370c39c1c6e09b97"
    static let requiredFunctions = [
        "vertex": ["street_snapshot_vertex", "street_snapshot_vertex_blend", "street_snapshot_vertex_tangent", "street_rain_vertex", "street_glass_vertex", "street_snapshot_motion_vertex"],
        "fragment": [
            "street_snapshot_fragment", "street_snapshot_fragment_hdr", "street_snapshot_fragment_material",
            "street_snapshot_fragment_textured", "street_snapshot_fragment_textured_hdr",
            "street_snapshot_fragment_material_textured", "street_snapshot_fragment_material_mapped", "street_rain_fragment", "street_glass_fragment", "street_snapshot_fragment_shell", "street_snapshot_fragment_diffuse_skin", "street_snapshot_motion_fragment",
            "street_snapshot_receiver_material", "street_snapshot_receiver_textured", "street_snapshot_receiver_mapped",
        ],
    ]

    static func load(device: any MTLDevice,
                     bundle: Bundle? = MetalShaderResources.locate(),
                     shaderLibraryBundle: Bundle? = nil,
                     mode: SceneSnapshotShaderLibraryMode = .source,
                     requireArtifact: Bool = false) throws -> SceneSnapshotShaderLibraryLoadResult {
        // A verified consumer artifact can stand alone without source resources.
        let sourceURL = requireArtifact ? nil : sourceURL(in: bundle)
        guard mode == .bundledWithSourceFallback else {
            guard bundle != nil else { throw MetalShaderResources.Unavailable() }
            return try load(device: device, libraryURL: nil, manifestURL: nil, sourceURL: sourceURL, mode: .source)
        }
        guard let artifactBundle = shaderLibraryBundle ?? bundle else { throw MetalShaderResources.Unavailable() }
        let resources = artifactURLs(in: artifactBundle)
        let libraryURL = resources.libraryURL
        let manifestURL = resources.manifestURL
        return try load(device: device, libraryURL: libraryURL, manifestURL: manifestURL,
                        sourceURL: sourceURL, mode: mode)
    }

    static func artifactURLs(in bundle: Bundle) -> (libraryURL: URL?, manifestURL: URL?) {
        (
            bundle.url(forResource: "SceneSnapshot", withExtension: "metallib",
                       subdirectory: "Geometry/Precompiled"),
            bundle.url(forResource: "SceneSnapshot", withExtension: "json",
                       subdirectory: "Geometry/Precompiled")
        )
    }

    static func sourceURL(in bundle: Bundle? = MetalShaderResources.locate()) -> URL? {
        bundle?.url(forResource: "Street", withExtension: "metal", subdirectory: "Geometry")
    }

    static func load(device: any MTLDevice,
                     libraryURL: URL?,
                     manifestURL: URL?,
                     sourceURL: URL?,
                     mode: SceneSnapshotShaderLibraryMode = .source) throws -> SceneSnapshotShaderLibraryLoadResult {
        if mode == .source {
            return try sourceFallback(device: device, sourceURL: sourceURL, reason: nil)
        }
        guard let libraryURL else {
            return try sourceFallback(device: device, sourceURL: sourceURL, reason: .libraryMissing)
        }
        guard let manifestURL else {
            return try sourceFallback(device: device, sourceURL: sourceURL, reason: .manifestMissing)
        }

        do {
            let libraryData = try verifiedLibraryData(libraryURL: libraryURL, manifestURL: manifestURL)
            let dispatchData = libraryData.withUnsafeBytes { DispatchData(bytes: $0) }
            let library = try device.makeLibrary(data: dispatchData)
            try validateFunctions(in: library)
            return SceneSnapshotShaderLibraryLoadResult(library: library, selection: .bundled)
        } catch let reason as SceneSnapshotShaderLibraryFallbackReason {
            return try sourceFallback(device: device, sourceURL: sourceURL, reason: reason)
        } catch {
            return try sourceFallback(device: device, sourceURL: sourceURL, reason: .metalRejected)
        }
    }

    static func verifiedLibraryData(libraryURL: URL,
                                    manifestURL: URL,
                                    expectedLibrarySHA256: String = librarySHA256) throws -> Data {
        let libraryData = try MetalShaderResources.readOwnedRegularFile(
            libraryURL, maximumBytes: maximumLibraryBytes, missingReason: .libraryMissing
        )
        let manifestData = try MetalShaderResources.readOwnedRegularFile(
            manifestURL, maximumBytes: maximumManifestBytes, missingReason: .manifestMissing
        )
        guard libraryData.starts(with: Data("MTLB".utf8)) else {
            throw SceneSnapshotShaderLibraryFallbackReason.invalidArtifact
        }

        let manifest: SceneSnapshotMetalLibraryManifest
        do {
            manifest = try JSONDecoder().decode(SceneSnapshotMetalLibraryManifest.self, from: manifestData)
        } catch {
            throw SceneSnapshotShaderLibraryFallbackReason.invalidArtifact
        }
        guard manifest.schemaVersion == schemaVersion,
              manifest.shaderABI == shaderABI,
              manifest.metalTarget == metalTarget,
              manifest.language == language,
              manifest.sourceSHA256 == sourceSHA256,
              manifest.requiredFunctions == requiredFunctions,
              manifest.library == libraryName,
              libraryURL.lastPathComponent == libraryName else {
            throw SceneSnapshotShaderLibraryFallbackReason.incompatibleArtifact
        }
        guard manifest.byteCount == libraryData.count,
              manifest.librarySHA256 == expectedLibrarySHA256,
              expectedLibrarySHA256 == MetalShaderResources.sha256(libraryData) else {
            throw SceneSnapshotShaderLibraryFallbackReason.digestMismatch
        }
        return libraryData
    }

    private static func sourceFallback(device: any MTLDevice,
                                       sourceURL: URL?,
                                       reason: SceneSnapshotShaderLibraryFallbackReason?) throws
        -> SceneSnapshotShaderLibraryLoadResult {
        let library = try loadSource(device: device, sourceURL: sourceURL)
        return SceneSnapshotShaderLibraryLoadResult(
            library: library,
            selection: reason.map(SceneSnapshotShaderLibrarySelection.sourceFallback) ?? .source
        )
    }

    private static func loadSource(device: any MTLDevice, sourceURL: URL?) throws -> any MTLLibrary {
        guard let sourceURL else { throw SceneSnapshotShaderLibraryError.sourceUnavailable }
        let source: String
        do {
            source = try MetalShaderResources.Source.street.read(sourceURL)
        } catch {
            throw SceneSnapshotShaderLibraryError.sourceUnavailable
        }
        return try device.makeLibrary(source: source, options: nil)
    }

    private static func validateFunctions(in library: any MTLLibrary) throws {
        for name in requiredFunctions["vertex"] ?? [] {
            guard let function = library.makeFunction(name: name), function.functionType == .vertex else {
                throw SceneSnapshotShaderLibraryFallbackReason.metalRejected
            }
        }
        for name in requiredFunctions["fragment"] ?? [] {
            guard let function = library.makeFunction(name: name), function.functionType == .fragment else {
                throw SceneSnapshotShaderLibraryFallbackReason.metalRejected
            }
        }
    }
}
