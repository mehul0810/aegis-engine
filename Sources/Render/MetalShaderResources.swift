import AegisCore
import CryptoKit
import Darwin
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

    struct InvalidSource: LocalizedError, CustomStringConvertible {
        var description: String { "Missing or invalid Metal shader source. Restore the matching Metal resources." }
        var errorDescription: String? { description }
    }

    enum Source: String, CaseIterable {
        case boxVolume = "BoxVolume"
        case cutout = "Cutout"
        case reliefProfile = "ReliefProfile"
        case skinDeformation = "SkinDeformation"
        case street = "Street"
        case productionForward = "ProductionForward"
        case productionForwardV2 = "ProductionForwardV2"
        case portrait = "Portrait"
        case streetMotion = "StreetMotion"
        case contactOcclusion = "ContactOcclusion"
        case proceduralSky = "ProceduralSky"
        case sceneTrace = "SceneTrace"
        case sceneTraceResolve = "SceneTraceResolve"
        case toneMap = "ToneMap"
        case cullInstances = "CullInstances"
        case hizPyramid = "HiZPyramid"
        case batchedSkinning = "BatchedSkinning"
        case screenSpaceEffects = "ScreenSpaceEffects"

        static let maximumBytes = 256 * 1024

        var directory: String {
            switch self {
            case .boxVolume, .cutout, .reliefProfile, .skinDeformation, .street, .productionForward, .productionForwardV2, .streetMotion, .portrait: "Geometry"
            case .contactOcclusion, .proceduralSky, .sceneTrace, .sceneTraceResolve, .toneMap: "PostProcessing"
            case .cullInstances, .hizPyramid, .batchedSkinning, .screenSpaceEffects: "Compute"
            }
        }

        // Bind source to the executable, never a manifest from the resource directory.
        var expectedDigest: String {
            switch self {
            case .boxVolume: "d8dbfa195a305bfad754fcf54becef7dfddc514ee5122de67be0308349ec48a8"
            case .cutout: "ed9980ba9394430c838f2ebd73d27f5b1ee24914cacfa3d56e9f51e97d32fcaa"
            case .reliefProfile: "dcc441842c208162243bc2b47159fad218972e209641708eb67a6562af6adf4d"
            case .skinDeformation: "e3188759fa4813a9b294f62952fde621de48e42361821653abb71d104a610198"
            case .street: SceneSnapshotShaderLibraryLoader.sourceSHA256
            case .productionForward: "c57823eb7f990225f60305310022c51b4dba660763d5169e05cdf542d7d81209"
            case .productionForwardV2: "7e387c64c99fb7730a8559429eaff627a2ee3e5f966cf49650ede6140fe4e983"
            case .portrait: "b39c597749fbf942efbaf46b622ea38049d92f9717337f4f96a09741c001ec5e"
            case .streetMotion: "06241d428231dc36ac74d5409e74d0eb0d944b73de13d4d1a8c4f36471d6223f"
            case .contactOcclusion: "834b740a6bf53f65730f84f1bb6b778ac3df788d1e064eb457d85db0c8f9000e"
            case .proceduralSky: "27ecab8e2d9aeba6706517347b99387cae57c92dcfcbed5ac9656f6b36830f7f"
            case .sceneTrace: "773272699e4fe40116231325593f541c18be121c5b59bf34880b306c73254b54"
            case .sceneTraceResolve: "83342fb026b6f0096519111ca540a9c0b0de19cae750b92d83d666ef54685eeb"
            case .toneMap: "7dc2c0b4b5f9bd9080e5755d7f7cdd3ddb5cd1c37f5247f9eabb62ab3dd3c468"
            case .cullInstances: "eb68dd9fe79254d93776bcec17b7bec733ee1af442b97f4af079c2d27ddc4d79"
            case .hizPyramid: "c17472297d3523d7fb732e5d9dd7f6b94d4aa5b2ab722115cf83f22b677ce580"
            case .batchedSkinning: "ee091c0dada536eedd9b9cedf591401363b886bac586046e572b5ed001686726"
            case .screenSpaceEffects: "cf9d48dcf3f07f7d4072786fddb6c99f0eac2d94a40e3e9c30f722742a30b948"
            }
        }

        func load() throws -> String {
            let bundle = try MetalShaderResources.require()
            guard let url = bundle.url(forResource: rawValue, withExtension: "metal", subdirectory: directory)
            else { throw InvalidSource() }
            return try read(url)
        }

        func read(_ url: URL) throws -> String {
            guard let bytes = try? MetalShaderResources.readOwnedRegularFile(
                url, maximumBytes: Self.maximumBytes, missingReason: .invalidArtifact
            ), MetalShaderResources.sha256(bytes) == expectedDigest,
               let source = String(data: bytes, encoding: .utf8) else { throw InvalidSource() }
            return source
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func readOwnedRegularFile(_ url: URL,
                                     maximumBytes: Int,
                                     missingReason: SceneSnapshotShaderLibraryFallbackReason,
                                     oversized: any Error = SceneSnapshotShaderLibraryFallbackReason.invalidArtifact) throws -> Data {
        guard url.isFileURL, maximumBytes > 0, maximumBytes < Int.max else {
            throw SceneSnapshotShaderLibraryFallbackReason.invalidArtifact
        }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                throw missingReason
            }
            throw SceneSnapshotShaderLibraryFallbackReason.invalidArtifact
        }
        defer { Darwin.close(descriptor) }

        var fileInfo = stat()
        guard Darwin.fstat(descriptor, &fileInfo) == 0,
              fileInfo.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              fileInfo.st_size > 0 else {
            throw SceneSnapshotShaderLibraryFallbackReason.invalidArtifact
        }
        guard fileInfo.st_size <= maximumBytes else { throw oversized }

        let size = Int(fileInfo.st_size)
        var ownedBytes = Data()
        ownedBytes.reserveCapacity(size)
        var buffer = [UInt8](repeating: 0, count: min(64 * 1024, size + 1))
        while ownedBytes.count <= size {
            let requestedCount = min(buffer.count, size + 1 - ownedBytes.count)
            let readCount = buffer.withUnsafeMutableBufferPointer { bytes in
                Darwin.read(descriptor, bytes.baseAddress, requestedCount)
            }
            if readCount == 0 {
                break
            }
            if readCount < 0 {
                if errno == EINTR {
                    continue
                }
                throw SceneSnapshotShaderLibraryFallbackReason.invalidArtifact
            }
            ownedBytes.append(contentsOf: buffer.prefix(readCount))
        }
        guard ownedBytes.count == size else {
            throw SceneSnapshotShaderLibraryFallbackReason.invalidArtifact
        }
        return ownedBytes
    }
}
