import AegisAssets
import AegisCore
import Darwin
import Foundation

struct PreflightDiagnostic: Encodable {
    let severity: String
    let code: String
    let message: String
    let scene: String
    let view: UInt64?
    let instance: UInt64?
    let asset: UInt64?
    let sourceField: String
}

struct PreflightSceneSummary: Encodable {
    let path: String
    let schemaVersion: Int?
    let viewIdentifiers: [UInt64]
    let instanceCount: Int?
    let meshIdentifiers: [UInt64]
}

struct PreflightAssetSummary: Encodable {
    let identifier: UInt64
    let path: String
    let vertexCount: Int
    let indexCount: Int
    let logicalByteCount: Int
}

struct PreflightManifestSummary: Encodable {
    let path: String
    let assetCount: Int?
    let resolvedAssets: [PreflightAssetSummary]
}

struct PreflightReport: Encodable {
    let schemaVersion: Int
    let command: String
    let status: String
    let scene: PreflightSceneSummary
    let assetManifest: PreflightManifestSummary
    let diagnostics: [PreflightDiagnostic]
}

struct PreflightOptions {
    let command: String
    let scenePath: String
    let manifestPath: String
}

enum PreflightFileError: Error {
    case unavailable
    case notRegular
    case tooLarge(actualBytes: Int, limit: Int)
    case changedWhileReading
}

private enum ManifestDecodeFailure: Error {
    case tooManyAssets
}

private enum SafeAssetPathError: Error {
    case unsafePath
    case unavailable
    case notRegular
    case tooLarge(actualBytes: Int)
    case changedWhileReading
}

private final class TemporaryAssetDirectory {
    let url: URL

    init() throws {
        var template = Array((NSTemporaryDirectory() + "aegis-scene-preflight.XXXXXX").utf8CString)
        guard let path = template.withUnsafeMutableBufferPointer({ buffer -> UnsafeMutablePointer<CChar>? in
            guard let baseAddress = buffer.baseAddress else { return nil }
            return mkdtemp(baseAddress)
        }) else {
            throw SafeAssetPathError.unavailable
        }
        url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func write(_ data: Data, fileName: String) throws -> URL {
        let fileURL = url.appendingPathComponent(fileName, isDirectory: false)
        let descriptor = fileURL.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw SafeAssetPathError.unavailable }
        defer { _ = Darwin.close(descriptor) }

        var written = 0
        while written < data.count {
            let count = data.withUnsafeBytes { bytes -> Int in
                guard let baseAddress = bytes.baseAddress else { return -1 }
                return Darwin.write(descriptor, baseAddress.advanced(by: written), data.count - written)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SafeAssetPathError.unavailable
            }
            guard count > 0 else { throw SafeAssetPathError.unavailable }
            written += count
        }
        return fileURL
    }
}

private struct SceneAssetManifest: Decodable {
    static let currentSchemaVersion = 1
    static let maximumEncodedBytes = 256 * 1_024
    static let maximumAssetCount = 1_024
    static let maximumPathBytes = 1_024
    static let maximumPathComponents = 32

    let schemaVersion: Int
    let assets: [SceneAssetManifestEntry]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, assets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        var entries = try container.nestedUnkeyedContainer(forKey: .assets)
        if let count = entries.count, count > Self.maximumAssetCount {
            throw ManifestDecodeFailure.tooManyAssets
        }
        var values: [SceneAssetManifestEntry] = []
        if let count = entries.count {
            values.reserveCapacity(count)
        }
        while !entries.isAtEnd {
            guard values.count < Self.maximumAssetCount else {
                throw ManifestDecodeFailure.tooManyAssets
            }
            values.append(try entries.decode(SceneAssetManifestEntry.self))
        }
        assets = values
    }
}

private struct SceneAssetManifestEntry: Decodable {
    let meshIdentifier: UInt64
    let path: String
}

private struct ResolvedManifestEntry {
    let index: Int
    let path: String
}

enum ScenePreflight {
    static let reportSchemaVersion = 1

    private struct SceneDiagnosticProbe: Decodable {
        let schemaVersion: Int
        let views: [ViewProbe]
        let instances: [InstanceProbe]
    }

    private struct ViewProbe: Decodable {
        let identifier: UInt64
        let camera: CameraProbe
        let projection: ProjectionProbe
        let worldOriginMeters: [Double]
        let maximumAxisOffsetMeters: Double
        let visibilityMask: UInt64
        let directionalLight: DirectionalLightProbe?
    }

    private struct CameraProbe: Decodable {
        let positionMeters: [Double]
        let orientationXYZW: [Float]
    }

    private struct ProjectionProbe: Decodable {
        let verticalFieldOfViewRadians: Float
        let aspectRatio: Float
        let nearPlaneMeters: Float
        let farPlaneMeters: Float
    }

    private struct DirectionalLightProbe: Decodable {
        let directionTowardLight: [Float]
        let linearColor: [Float]
        let intensity: Float
    }

    private struct InstanceProbe: Decodable {
        let identifier: UInt64
        let entityIdentifier: UInt64
        let meshIdentifier: UInt64
        let positionMeters: [Double]
        let orientationXYZW: [Float]
        let scale: [Float]
        let visibilityMask: UInt64
    }

    private struct ValidatedView {
        let identifier: UInt64
        let value: SceneRenderView
    }

    private struct ValidatedInstance {
        let index: Int
        let identifier: UInt64
        let value: SceneRenderInstance
    }

    private enum DiagnosticJSONContainer {
        case object(memberCount: Int, expectingKey: Bool)
        case array(elementCount: Int, expectingElement: Bool)
    }

    static func run(_ options: PreflightOptions) -> PreflightReport {
        var sceneSummary = PreflightSceneSummary(path: options.scenePath,
                                                schemaVersion: nil,
                                                viewIdentifiers: [],
                                                instanceCount: nil,
                                                meshIdentifiers: [])
        var manifestSummary = PreflightManifestSummary(path: options.manifestPath,
                                                       assetCount: nil,
                                                       resolvedAssets: [])
        var diagnostics: [PreflightDiagnostic] = []
        let sceneURL = URL(fileURLWithPath: options.scenePath).standardizedFileURL

        let sceneData: Data
        do {
            sceneData = try readBoundedFile(sceneURL,
                                            maximumBytes: SceneDocument.maximumEncodedBytes)
        } catch let error as PreflightFileError {
            diagnostics.append(sceneFileDiagnostic(error, scenePath: options.scenePath))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        } catch {
            diagnostics.append(diagnostic(code: "scene.read_failed",
                                          message: "The scene file could not be read.",
                                          scene: options.scenePath,
                                          sourceField: "$"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        let document: SceneDocument
        do {
            // Keep the engine's bounded decoder authoritative for scene acceptance.
            document = try SceneDocument.decode(sceneData)
        } catch let error as SceneDocumentError {
            diagnostics.append(sceneDocumentDiagnostic(error, data: sceneData,
                                                       scenePath: options.scenePath))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        } catch {
            diagnostics.append(diagnostic(code: "scene.invalid",
                                          message: "The scene document is invalid.",
                                          scene: options.scenePath,
                                          sourceField: "$"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        let instances = document.instances
        let meshIdentifiers = Array(Set(instances.map { $0.meshIdentifier.rawValue })).sorted()
        let assetBudget = SceneMeshAssetCatalogBudget.standard
        sceneSummary = PreflightSceneSummary(
            path: options.scenePath,
            schemaVersion: SceneDocument.schemaVersion,
            viewIdentifiers: document.views.map { $0.identifier.rawValue },
            instanceCount: instances.count,
            meshIdentifiers: meshIdentifiers
        )
        guard meshIdentifiers.count <= assetBudget.maximumUniqueMeshes else {
            diagnostics.append(diagnostic(code: "asset.too_many_meshes",
                                          message: "The scene references \(meshIdentifiers.count) unique meshes; the catalog limit is \(assetBudget.maximumUniqueMeshes).",
                                          scene: options.scenePath,
                                          sourceField: "instances[].meshIdentifier"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        let manifestURL = URL(fileURLWithPath: options.manifestPath).standardizedFileURL
        let rootURL = manifestURL.deletingLastPathComponent().standardizedFileURL
        let assetDirectory: Int32
        do {
            assetDirectory = try openAssetRootDirectory(rootURL)
        } catch {
            diagnostics.append(diagnostic(code: "manifest.read_failed",
                                          message: "The asset manifest directory could not be opened safely.",
                                          scene: options.scenePath,
                                          sourceField: "$"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }
        defer { _ = Darwin.close(assetDirectory) }

        let manifest: SceneAssetManifest
        do {
            let data = try readBoundedFileAtRoot(rootDescriptor: assetDirectory,
                                                 fileName: manifestURL.lastPathComponent,
                                                 maximumBytes: SceneAssetManifest.maximumEncodedBytes)
            manifest = try JSONDecoder().decode(SceneAssetManifest.self, from: data)
        } catch ManifestDecodeFailure.tooManyAssets {
            diagnostics.append(diagnostic(code: "manifest.too_many_assets",
                                          message: "The asset manifest contains more than 1,024 entries.",
                                          scene: options.scenePath,
                                          sourceField: "assets"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        } catch let error as PreflightFileError {
            diagnostics.append(manifestFileDiagnostic(error, scenePath: options.scenePath))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        } catch let error as DecodingError {
            diagnostics.append(diagnostic(code: "manifest.malformed",
                                          message: "The asset manifest is not valid version 1 JSON.",
                                          scene: options.scenePath,
                                          sourceField: decodingField(error)))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        } catch {
            diagnostics.append(diagnostic(code: "manifest.malformed",
                                          message: "The asset manifest is not valid version 1 JSON.",
                                          scene: options.scenePath,
                                          sourceField: "$"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        manifestSummary = PreflightManifestSummary(path: options.manifestPath,
                                                   assetCount: manifest.assets.count,
                                                   resolvedAssets: [])
        guard manifest.schemaVersion == SceneAssetManifest.currentSchemaVersion else {
            diagnostics.append(diagnostic(code: "manifest.unsupported_version",
                                          message: "The asset manifest schema version is not supported.",
                                          scene: options.scenePath,
                                          sourceField: "schemaVersion"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        var resolvedEntries: [UInt64: ResolvedManifestEntry] = [:]
        var seenIdentifiers = Set<UInt64>()
        for (index, entry) in manifest.assets.enumerated() {
            let field = "assets[\(index)].meshIdentifier"
            guard entry.meshIdentifier > 0 else {
                diagnostics.append(diagnostic(code: "manifest.invalid_identifier",
                                              message: "Mesh identifiers must be greater than zero.",
                                              scene: options.scenePath,
                                              asset: entry.meshIdentifier,
                                              sourceField: field))
                continue
            }
            guard seenIdentifiers.insert(entry.meshIdentifier).inserted else {
                diagnostics.append(diagnostic(code: "manifest.duplicate_identifier",
                                              message: "The asset manifest repeats this mesh identifier.",
                                              scene: options.scenePath,
                                              asset: entry.meshIdentifier,
                                              sourceField: field))
                continue
            }
            guard isSafeRelativePath(entry.path) else {
                diagnostics.append(diagnostic(code: "manifest.unsafe_path",
                                              message: "Asset paths must be bounded relative paths without empty, dot, or parent components.",
                                              scene: options.scenePath,
                                              asset: entry.meshIdentifier,
                                              sourceField: "assets[\(index)].path"))
                continue
            }
            resolvedEntries[entry.meshIdentifier] = ResolvedManifestEntry(index: index,
                                                                           path: entry.path)
        }
        if !diagnostics.isEmpty {
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        var firstInstanceByMesh: [UInt64: (index: Int, identifier: UInt64, view: UInt64?)] = [:]
        for (index, instance) in instances.enumerated() {
            let meshID = instance.meshIdentifier.rawValue
            guard firstInstanceByMesh[meshID] == nil else { continue }
            let visibleView = document.views.first { instance.isVisible(in: $0) }?.identifier.rawValue
            firstInstanceByMesh[meshID] = (index, instance.identifier.rawValue, visibleView)
        }
        for meshID in meshIdentifiers where resolvedEntries[meshID] == nil {
            let reference = firstInstanceByMesh[meshID]
            diagnostics.append(diagnostic(code: "asset.missing",
                                          message: "The scene references mesh \(meshID), but the asset manifest has no mapping for it.",
                                          scene: options.scenePath,
                                          view: reference?.view,
                                          instance: reference?.identifier,
                                          asset: meshID,
                                          sourceField: reference.map { "instances[\($0.index)].meshIdentifier" }
                                              ?? "instances[].meshIdentifier"))
        }
        if !diagnostics.isEmpty {
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        let stagedAssets: TemporaryAssetDirectory
        do {
            stagedAssets = try TemporaryAssetDirectory()
        } catch {
            diagnostics.append(diagnostic(code: "asset.read_failed",
                                          message: "A private temporary asset directory could not be created.",
                                          scene: options.scenePath,
                                          sourceField: "assets"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }
        var stagedURLs: [UInt64: URL] = [:]
        var stagedSourceBytes = 0
        for meshIdentifier in meshIdentifiers {
            guard let entry = resolvedEntries[meshIdentifier] else { continue }
            let reference = firstInstanceByMesh[meshIdentifier]
            let remainingBudget = assetBudget.maximumAggregateSourceBytes - stagedSourceBytes
            guard remainingBudget > 0 else {
                diagnostics.append(diagnostic(code: "asset.source_budget_exceeded",
                                              message: "Referenced mesh sources exceed the catalog limit of \(assetBudget.maximumAggregateSourceBytes) bytes.",
                                              scene: options.scenePath,
                                              view: reference?.view,
                                              instance: reference?.identifier,
                                              asset: meshIdentifier,
                                              sourceField: "assets[\(entry.index)].path"))
                return report(options, scene: sceneSummary, manifest: manifestSummary,
                              diagnostics: diagnostics)
            }
            let maximumReadBytes = min(StaticMeshPack.maximumInputBytes, remainingBudget)
            let data: Data
            do {
                data = try readAssetFile(rootDescriptor: assetDirectory,
                                         relativePath: entry.path,
                                         maximumBytes: maximumReadBytes)
            } catch let error as SafeAssetPathError {
                diagnostics.append(assetPathDiagnostic(error,
                                                       options: options,
                                                       entry: entry,
                                                       meshIdentifier: meshIdentifier,
                                                       reference: reference,
                                                       stagedSourceBytes: stagedSourceBytes,
                                                       assetBudget: assetBudget,
                                                       maximumReadBytes: maximumReadBytes))
                return report(options, scene: sceneSummary, manifest: manifestSummary,
                              diagnostics: diagnostics)
            } catch {
                diagnostics.append(diagnostic(code: "asset.read_failed",
                                              message: "The referenced mesh file could not be read safely.",
                                              scene: options.scenePath,
                                              view: reference?.view,
                                              instance: reference?.identifier,
                                              asset: meshIdentifier,
                                              sourceField: "assets[\(entry.index)].path"))
                return report(options, scene: sceneSummary, manifest: manifestSummary,
                              diagnostics: diagnostics)
            }
            do {
                stagedURLs[meshIdentifier] = try stagedAssets.write(data,
                                                                     fileName: "\(meshIdentifier).mesh")
            } catch {
                diagnostics.append(diagnostic(code: "asset.read_failed",
                                              message: "The referenced mesh could not be staged for bounded catalog validation.",
                                              scene: options.scenePath,
                                              view: reference?.view,
                                              instance: reference?.identifier,
                                              asset: meshIdentifier,
                                              sourceField: "assets[\(entry.index)].path"))
                return report(options, scene: sceneSummary, manifest: manifestSummary,
                              diagnostics: diagnostics)
            }
            stagedSourceBytes += data.count
        }

        let catalog: SceneMeshAssetCatalog
        do {
            catalog = try SceneMeshAssetCatalog.load(for: document) { identifier in
                stagedURLs[identifier.rawValue]
            }
        } catch let error as SceneMeshAssetCatalogError {
            diagnostics.append(assetCatalogDiagnostic(error,
                                                      options: options,
                                                      resolvedEntries: resolvedEntries,
                                                      references: firstInstanceByMesh))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        } catch {
            diagnostics.append(diagnostic(code: "asset.load_failed",
                                          message: "A referenced mesh asset could not be loaded.",
                                          scene: options.scenePath,
                                          sourceField: "assets"))
            return report(options, scene: sceneSummary, manifest: manifestSummary,
                          diagnostics: diagnostics)
        }

        let loaded = catalog.assets.map { asset in
            let entry = resolvedEntries[asset.identifier.rawValue]
            return PreflightAssetSummary(identifier: asset.identifier.rawValue,
                                         path: entry?.path ?? "",
                                         vertexCount: asset.mesh.vertices.count,
                                         indexCount: asset.mesh.indices.count,
                                         logicalByteCount: asset.mesh.logicalByteCount)
        }
        manifestSummary = PreflightManifestSummary(path: options.manifestPath,
                                                   assetCount: manifest.assets.count,
                                                   resolvedAssets: loaded)
        return report(options, scene: sceneSummary, manifest: manifestSummary,
                      diagnostics: diagnostics)
    }

    private static func report(_ options: PreflightOptions,
                               scene: PreflightSceneSummary,
                               manifest: PreflightManifestSummary,
                               diagnostics: [PreflightDiagnostic]) -> PreflightReport {
        PreflightReport(schemaVersion: reportSchemaVersion,
                        command: options.command,
                        status: diagnostics.isEmpty ? "valid" : "invalid",
                        scene: scene,
                        assetManifest: manifest,
                        diagnostics: diagnostics)
    }

    private static func readBoundedFile(_ url: URL, maximumBytes: Int) throws -> Data {
        guard url.isFileURL, maximumBytes > 0 else { throw PreflightFileError.unavailable }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else {
            let error = errno
            if error == ELOOP { throw PreflightFileError.notRegular }
            throw PreflightFileError.unavailable
        }
        defer { _ = Darwin.close(descriptor) }

        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else {
            throw PreflightFileError.unavailable
        }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw PreflightFileError.notRegular
        }
        guard let fileSize = Int(exactly: metadata.st_size), fileSize >= 0 else {
            throw PreflightFileError.unavailable
        }
        guard fileSize <= maximumBytes else {
            throw PreflightFileError.tooLarge(actualBytes: fileSize, limit: maximumBytes)
        }

        var data = Data()
        data.reserveCapacity(fileSize)
        var buffer = [UInt8](repeating: 0, count: min(64 * 1_024, maximumBytes + 1))
        while data.count <= maximumBytes {
            let requested = min(buffer.count, maximumBytes + 1 - data.count)
            let count = buffer.withUnsafeMutableBufferPointer { bytes in
                Darwin.read(descriptor, bytes.baseAddress, requested)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw PreflightFileError.unavailable
            }
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= maximumBytes else {
            throw PreflightFileError.tooLarge(actualBytes: data.count, limit: maximumBytes)
        }
        guard data.count == fileSize else { throw PreflightFileError.changedWhileReading }
        return data
    }

    private static func readBoundedFileAtRoot(rootDescriptor: Int32,
                                              fileName: String,
                                              maximumBytes: Int) throws -> Data {
        do {
            return try readAssetFile(rootDescriptor: rootDescriptor,
                                     relativePath: fileName,
                                     maximumBytes: maximumBytes)
        } catch let error as SafeAssetPathError {
            switch error {
            case .tooLarge(let actualBytes):
                throw PreflightFileError.tooLarge(actualBytes: actualBytes, limit: maximumBytes)
            case .notRegular:
                throw PreflightFileError.notRegular
            case .changedWhileReading:
                throw PreflightFileError.changedWhileReading
            case .unsafePath, .unavailable:
                throw PreflightFileError.unavailable
            }
        }
    }

    private static func openAssetRootDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw SafeAssetPathError.unavailable
        }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        }
        guard descriptor >= 0 else { throw SafeAssetPathError.unavailable }
        return descriptor
    }

    private static func readAssetFile(rootDescriptor: Int32,
                                      relativePath: String,
                                      maximumBytes: Int) throws -> Data {
        guard maximumBytes > 0, maximumBytes < Int.max else {
            throw SafeAssetPathError.unavailable
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw SafeAssetPathError.unsafePath
        }

        var directory = Darwin.dup(rootDescriptor)
        guard directory >= 0 else { throw SafeAssetPathError.unavailable }
        defer { _ = Darwin.close(directory) }

        for component in components.dropLast() {
            let next = component.withCString {
                Darwin.openat(directory, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
            }
            guard next >= 0 else {
                let code = errno
                if code == ELOOP || code == ENOTDIR { throw SafeAssetPathError.unsafePath }
                throw SafeAssetPathError.unavailable
            }
            _ = Darwin.close(directory)
            directory = next
        }

        guard let last = components.last else { throw SafeAssetPathError.unsafePath }
        let descriptor = last.withCString {
            Darwin.openat(directory, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else {
            if errno == ELOOP { throw SafeAssetPathError.notRegular }
            throw SafeAssetPathError.unavailable
        }
        defer { _ = Darwin.close(descriptor) }

        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else {
            throw SafeAssetPathError.unavailable
        }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw SafeAssetPathError.notRegular
        }
        guard let fileSize = Int(exactly: metadata.st_size), fileSize >= 0 else {
            throw SafeAssetPathError.unavailable
        }
        guard fileSize <= maximumBytes else {
            throw SafeAssetPathError.tooLarge(actualBytes: fileSize)
        }

        var data = Data()
        data.reserveCapacity(fileSize)
        var buffer = [UInt8](repeating: 0, count: min(64 * 1_024, maximumBytes + 1))
        while data.count <= maximumBytes {
            let requested = min(buffer.count, maximumBytes + 1 - data.count)
            let count = buffer.withUnsafeMutableBufferPointer { bytes in
                Darwin.read(descriptor, bytes.baseAddress, requested)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SafeAssetPathError.unavailable
            }
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= maximumBytes else {
            throw SafeAssetPathError.tooLarge(actualBytes: data.count)
        }
        guard data.count == fileSize else { throw SafeAssetPathError.changedWhileReading }
        return data
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              path.utf8.count <= SceneAssetManifest.maximumPathBytes,
              !path.utf8.contains(0), !path.hasPrefix("/"), !path.contains("\\") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.count <= SceneAssetManifest.maximumPathComponents else { return false }
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func sceneFileDiagnostic(_ error: PreflightFileError,
                                            scenePath: String) -> PreflightDiagnostic {
        switch error {
        case .tooLarge(_, let limit):
            return diagnostic(code: "scene.too_large",
                              message: "The scene exceeds the \(limit / 1_024 / 1_024) MiB input limit.",
                              scene: scenePath, sourceField: "$")
        case .notRegular:
            return diagnostic(code: "scene.not_regular_file",
                              message: "The scene must be a regular, non-symlink file.",
                              scene: scenePath, sourceField: "$")
        case .unavailable, .changedWhileReading:
            return diagnostic(code: "scene.read_failed",
                              message: "The scene file could not be read safely.",
                              scene: scenePath, sourceField: "$")
        }
    }

    private static func manifestFileDiagnostic(_ error: PreflightFileError,
                                               scenePath: String) -> PreflightDiagnostic {
        switch error {
        case .tooLarge(_, let limit):
            return diagnostic(code: "manifest.too_large",
                              message: "The asset manifest exceeds the \(limit / 1_024) KiB input limit.",
                              scene: scenePath, sourceField: "$")
        case .notRegular:
            return diagnostic(code: "manifest.not_regular_file",
                              message: "The asset manifest must be a regular, non-symlink file.",
                              scene: scenePath, sourceField: "$")
        case .unavailable, .changedWhileReading:
            return diagnostic(code: "manifest.read_failed",
                              message: "The asset manifest could not be read safely.",
                              scene: scenePath, sourceField: "$")
        }
    }

    private static func assetPathDiagnostic(
        _ error: SafeAssetPathError,
        options: PreflightOptions,
        entry: ResolvedManifestEntry,
        meshIdentifier: UInt64,
        reference: (index: Int, identifier: UInt64, view: UInt64?)?,
        stagedSourceBytes: Int,
        assetBudget: SceneMeshAssetCatalogBudget,
        maximumReadBytes: Int
    ) -> PreflightDiagnostic {
        let field = "assets[\(entry.index)].path"
        switch error {
        case .unsafePath:
            return diagnostic(code: "manifest.unsafe_path",
                              message: "Asset paths cannot traverse symbolic links or leave the manifest directory.",
                              scene: options.scenePath,
                              view: reference?.view,
                              instance: reference?.identifier,
                              asset: meshIdentifier,
                              sourceField: field)
        case .notRegular:
            return diagnostic(code: "asset.malformed",
                              message: "The referenced mesh must be a regular, non-symlink file.",
                              scene: options.scenePath,
                              view: reference?.view,
                              instance: reference?.identifier,
                              asset: meshIdentifier,
                              sourceField: field)
        case .tooLarge(let actualBytes):
            if maximumReadBytes < StaticMeshPack.maximumInputBytes {
                let (required, overflow) = stagedSourceBytes.addingReportingOverflow(actualBytes)
                return diagnostic(code: "asset.source_budget_exceeded",
                                  message: "Referenced mesh sources need \(overflow ? "more than \(Int.max)" : "\(required)") bytes; the catalog limit is \(assetBudget.maximumAggregateSourceBytes) bytes.",
                                  scene: options.scenePath,
                                  view: reference?.view,
                                  instance: reference?.identifier,
                                  asset: meshIdentifier,
                                  sourceField: field)
            }
            return diagnostic(code: "asset.too_large",
                              message: "The referenced mesh exceeds its bounded pack input limit.",
                              scene: options.scenePath,
                              view: reference?.view,
                              instance: reference?.identifier,
                              asset: meshIdentifier,
                              sourceField: field)
        case .unavailable, .changedWhileReading:
            return diagnostic(code: "asset.read_failed",
                              message: "The referenced mesh file could not be read safely.",
                              scene: options.scenePath,
                              view: reference?.view,
                              instance: reference?.identifier,
                              asset: meshIdentifier,
                              sourceField: field)
        }
    }

    private static func sceneDocumentDiagnostic(_ error: SceneDocumentError,
                                                data: Data,
                                                scenePath: String) -> PreflightDiagnostic {
        switch error {
        case .tooLarge:
            return diagnostic(code: "scene.too_large",
                              message: "The scene exceeds the bounded scene-document input limit.",
                              scene: scenePath, sourceField: "$")
        case .malformed:
            return diagnostic(code: "scene.malformed",
                              message: "The scene is not valid bounded UTF-8 JSON.",
                              scene: scenePath,
                              sourceField: sceneProbeField(data) ?? "$")
        case .unsupportedVersion:
            return diagnostic(code: "scene.unsupported_version",
                              message: "The scene schema version is not supported.",
                              scene: scenePath, sourceField: "schemaVersion")
        case .invalidScene:
            return invalidSceneDiagnostic(data, scenePath: scenePath)
                ?? diagnostic(code: "scene.invalid",
                              message: "The scene fields or view-relative instance positions are invalid.",
                              scene: scenePath, sourceField: "$")
        }
    }

    private static func sceneProbeField(_ data: Data) -> String? {
        guard sceneDiagnosticStructureIsWithinBounds(data) else { return nil }
        do {
            _ = try JSONDecoder().decode(SceneDiagnosticProbe.self, from: data)
            return nil
        } catch let error as DecodingError {
            return decodingField(error)
        } catch {
            return nil
        }
    }

    /// Mirrors SceneDocument's fixed preflight caps before the diagnostic-only decoder runs.
    /// The fallback must not allocate wider arrays or deeper objects than the authoritative decoder.
    private static func sceneDiagnosticStructureIsWithinBounds(_ data: Data) -> Bool {
        let maximumJSONDepth = 8
        let maximumJSONObjectMemberCount = 32
        let maximumJSONArrayWidth = SceneDocument.maximumInstanceCount
        let maximumJSONStructureItems = 100_000
        guard data.count <= SceneDocument.maximumEncodedBytes,
              String(data: data, encoding: .utf8) != nil,
              !data.contains(0) else { return false }

        var containers: [DiagnosticJSONContainer] = []
        containers.reserveCapacity(maximumJSONDepth)
        var insideString = false
        var escaped = false
        var structureItems = 0

        func addStructureItem() -> Bool {
            guard structureItems < maximumJSONStructureItems else { return false }
            structureItems += 1
            return true
        }

        func countArrayElement() -> Bool {
            guard let index = containers.indices.last,
                  case .array(let count, true) = containers[index] else { return true }
            guard count < maximumJSONArrayWidth, addStructureItem() else { return false }
            containers[index] = .array(elementCount: count + 1, expectingElement: false)
            return true
        }

        for byte in data {
            if insideString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    insideString = false
                }
                continue
            }
            switch byte {
            case 0x22:
                if case .object(let count, true)? = containers.last {
                    guard count < maximumJSONObjectMemberCount,
                          addStructureItem() else { return false }
                    containers[containers.count - 1] = .object(memberCount: count + 1,
                                                                expectingKey: false)
                } else if !countArrayElement() {
                    return false
                }
                insideString = true
            case 0x7B, 0x5B:
                guard countArrayElement(), containers.count < maximumJSONDepth else { return false }
                if byte == 0x7B {
                    containers.append(.object(memberCount: 0, expectingKey: true))
                } else {
                    containers.append(.array(elementCount: 0, expectingElement: true))
                }
            case 0x7D, 0x5D:
                guard let container = containers.popLast() else { return false }
                if byte == 0x7D {
                    guard case .object = container else { return false }
                } else {
                    guard case .array = container else { return false }
                }
            case 0x2C:
                guard let last = containers.indices.last else { continue }
                switch containers[last] {
                case let .object(count, expectingKey):
                    if !expectingKey {
                        containers[last] = .object(memberCount: count, expectingKey: true)
                    }
                case let .array(count, expectingElement):
                    if !expectingElement {
                        containers[last] = .array(elementCount: count, expectingElement: true)
                    }
                }
            case 0x20, 0x09, 0x0A, 0x0D, 0x3A:
                continue
            default:
                if !countArrayElement() { return false }
            }
        }
        return containers.isEmpty && !insideString
    }

    private static func invalidSceneDiagnostic(_ data: Data,
                                              scenePath: String) -> PreflightDiagnostic? {
        guard sceneDiagnosticStructureIsWithinBounds(data) else { return nil }
        guard let source = try? JSONDecoder().decode(SceneDiagnosticProbe.self, from: data) else {
            return nil
        }
        guard !source.views.isEmpty else {
            return diagnostic(code: "scene.invalid_view_count",
                              message: "A scene must contain at least one render view.",
                              scene: scenePath,
                              sourceField: "views")
        }
        guard source.views.count <= SceneDocument.maximumViewCount else {
            return diagnostic(code: "scene.invalid_view_count",
                              message: "A scene contains more views than the \(SceneDocument.maximumViewCount)-view limit.",
                              scene: scenePath,
                              sourceField: "views[\(SceneDocument.maximumViewCount)]")
        }
        guard source.instances.count <= SceneDocument.maximumInstanceCount else {
            return diagnostic(code: "scene.invalid_instance_count",
                              message: "A scene contains more instances than the \(SceneDocument.maximumInstanceCount)-instance limit.",
                              scene: scenePath,
                              sourceField: "instances[\(SceneDocument.maximumInstanceCount)]")
        }

        var views: [ValidatedView] = []
        views.reserveCapacity(source.views.count)
        var seenViewIdentifiers = Set<UInt64>()
        for (index, record) in source.views.enumerated() {
            let viewIdentifier = record.identifier > 0 ? record.identifier : nil
            let identifierField = "views[\(index)].identifier"
            guard let identifier = SceneRenderIdentifier(rawValue: record.identifier) else {
                return diagnostic(code: "view.invalid",
                                  message: "View identifiers must be greater than zero.",
                                  scene: scenePath,
                                  sourceField: identifierField)
            }
            guard seenViewIdentifiers.insert(record.identifier).inserted else {
                return diagnostic(code: "view.duplicate_identifier",
                                  message: "The scene repeats this view identifier.",
                                  scene: scenePath,
                                  view: record.identifier,
                                  sourceField: identifierField)
            }

            let cameraPositionField = "views[\(index)].camera.positionMeters"
            guard let cameraPosition = worldPosition(record.camera.positionMeters) else {
                return diagnostic(code: "view.invalid",
                                  message: "The camera position must contain three finite world-space coordinates.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: cameraPositionField)
            }
            let cameraOrientationField = "views[\(index)].camera.orientationXYZW"
            guard let cameraOrientation = orientation(record.camera.orientationXYZW) else {
                return diagnostic(code: "view.invalid",
                                  message: "The camera orientation must be a nonzero finite quaternion.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: cameraOrientationField)
            }

            let projection = record.projection
            if !projection.verticalFieldOfViewRadians.isFinite
                || projection.verticalFieldOfViewRadians <= 0
                || projection.verticalFieldOfViewRadians >= Float.pi {
                return diagnostic(code: "view.invalid",
                                  message: "The vertical field of view must be finite and between zero and pi radians.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: "views[\(index)].projection.verticalFieldOfViewRadians")
            }
            if !projection.aspectRatio.isFinite || projection.aspectRatio <= 0 {
                return diagnostic(code: "view.invalid",
                                  message: "The aspect ratio must be a finite positive value.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: "views[\(index)].projection.aspectRatio")
            }
            if !projection.nearPlaneMeters.isFinite || projection.nearPlaneMeters <= 0 {
                return diagnostic(code: "view.invalid",
                                  message: "The near plane must be a finite positive distance.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: "views[\(index)].projection.nearPlaneMeters")
            }
            if !projection.farPlaneMeters.isFinite
                || projection.farPlaneMeters <= projection.nearPlaneMeters {
                return diagnostic(code: "view.invalid",
                                  message: "The far plane must be finite and farther than the near plane.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: "views[\(index)].projection.farPlaneMeters")
            }
            guard let decodedProjection = ScenePerspectiveProjection(
                verticalFieldOfViewRadians: projection.verticalFieldOfViewRadians,
                aspectRatio: projection.aspectRatio,
                nearPlaneMeters: projection.nearPlaneMeters,
                farPlaneMeters: projection.farPlaneMeters
            ) else { return nil }

            let originField = "views[\(index)].worldOriginMeters"
            guard let worldOrigin = worldPosition(record.worldOriginMeters) else {
                return diagnostic(code: "view.invalid",
                                  message: "The world origin must contain three finite coordinates.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: originField)
            }
            let maximumOffset = record.maximumAxisOffsetMeters
            guard maximumOffset.isFinite, maximumOffset > 0,
                  maximumOffset <= Double(Float.greatestFiniteMagnitude) else {
                return diagnostic(code: "view.invalid",
                                  message: "The maximum axis offset must be finite, positive, and representable as a local float.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: "views[\(index)].maximumAxisOffsetMeters")
            }
            guard cameraPosition.relative(to: worldOrigin,
                                          maximumAxisOffsetMeters: maximumOffset) != nil else {
                return diagnostic(code: "view.invalid",
                                  message: "The camera position lies outside this view's world-origin offset budget.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: cameraPositionField)
            }

            let directionalLight: SceneRenderDirectionalLight?
            if let recordLight = record.directionalLight {
                let lightBase = "views[\(index)].directionalLight"
                guard let direction = vector3(recordLight.directionTowardLight) else {
                    return diagnostic(code: "view.invalid",
                                      message: "The light direction must contain three finite coordinates.",
                                      scene: scenePath,
                                      view: viewIdentifier,
                                      sourceField: "\(lightBase).directionTowardLight")
                }
                guard max(abs(direction.x), max(abs(direction.y), abs(direction.z))) > 0 else {
                    return diagnostic(code: "view.invalid",
                                      message: "The light direction must be nonzero.",
                                      scene: scenePath,
                                      view: viewIdentifier,
                                      sourceField: "\(lightBase).directionTowardLight")
                }
                guard let color = vector3(recordLight.linearColor),
                      (0...1).contains(color.x), (0...1).contains(color.y), (0...1).contains(color.z) else {
                    return diagnostic(code: "view.invalid",
                                      message: "The light color must contain three finite linear RGB values from zero to one.",
                                      scene: scenePath,
                                      view: viewIdentifier,
                                      sourceField: "\(lightBase).linearColor")
                }
                guard recordLight.intensity.isFinite,
                      (0...SceneRenderDirectionalLight.maximumIntensity).contains(recordLight.intensity) else {
                    return diagnostic(code: "view.invalid",
                                      message: "The light intensity must be finite and within the supported range.",
                                      scene: scenePath,
                                      view: viewIdentifier,
                                      sourceField: "\(lightBase).intensity")
                }
                guard let light = SceneRenderDirectionalLight(
                    directionTowardLight: direction,
                    linearColor: color,
                    intensity: recordLight.intensity
                ) else { return nil }
                directionalLight = light
            } else {
                directionalLight = nil
            }

            let camera = SceneCameraPose(position: cameraPosition, orientation: cameraOrientation)
            guard let view = SceneRenderView(identifier: identifier,
                                             previousCameraPose: camera,
                                             currentCameraPose: camera,
                                             projection: decodedProjection,
                                             worldOrigin: worldOrigin,
                                             maximumAxisOffsetMeters: maximumOffset,
                                             visibilityMask: record.visibilityMask,
                                             directionalLight: directionalLight) else {
                return diagnostic(code: "view.invalid",
                                  message: "The view fields do not form a valid render view.",
                                  scene: scenePath,
                                  view: viewIdentifier,
                                  sourceField: "views[\(index)]")
            }
            views.append(ValidatedView(identifier: record.identifier,
                                       value: view))
        }

        var instances: [ValidatedInstance] = []
        instances.reserveCapacity(source.instances.count)
        var seenInstanceIdentifiers = Set<UInt64>()
        for (index, record) in source.instances.enumerated() {
            let instanceIdentifier = record.identifier > 0 ? record.identifier : nil
            let instanceField = "instances[\(index)].identifier"
            guard let identifier = SceneRenderIdentifier(rawValue: record.identifier) else {
                return diagnostic(code: "instance.invalid",
                                  message: "Instance identifiers must be greater than zero.",
                                  scene: scenePath,
                                  sourceField: instanceField)
            }
            guard seenInstanceIdentifiers.insert(record.identifier).inserted else {
                return diagnostic(code: "instance.duplicate_identifier",
                                  message: "The scene repeats this instance identifier.",
                                  scene: scenePath,
                                  instance: record.identifier,
                                  asset: record.meshIdentifier == 0 ? nil : record.meshIdentifier,
                                  sourceField: instanceField)
            }
            guard let entityIdentifier = SceneRenderIdentifier(rawValue: record.entityIdentifier) else {
                return diagnostic(code: "instance.invalid",
                                  message: "Entity identifiers must be greater than zero.",
                                  scene: scenePath,
                                  instance: instanceIdentifier,
                                  sourceField: "instances[\(index)].entityIdentifier")
            }
            guard let meshIdentifier = SceneRenderIdentifier(rawValue: record.meshIdentifier) else {
                return diagnostic(code: "instance.invalid",
                                  message: "Mesh identifiers must be greater than zero.",
                                  scene: scenePath,
                                  instance: instanceIdentifier,
                                  asset: record.meshIdentifier,
                                  sourceField: "instances[\(index)].meshIdentifier")
            }
            guard let position = worldPosition(record.positionMeters) else {
                return diagnostic(code: "instance.invalid",
                                  message: "The instance position must contain three finite world-space coordinates.",
                                  scene: scenePath,
                                  instance: instanceIdentifier,
                                  asset: meshIdentifier.rawValue,
                                  sourceField: "instances[\(index)].positionMeters")
            }
            guard let instanceOrientation = orientation(record.orientationXYZW) else {
                return diagnostic(code: "instance.invalid",
                                  message: "The instance orientation must be a nonzero finite quaternion.",
                                  scene: scenePath,
                                  instance: instanceIdentifier,
                                  asset: meshIdentifier.rawValue,
                                  sourceField: "instances[\(index)].orientationXYZW")
            }
            guard let scale = vector3(record.scale) else {
                return diagnostic(code: "instance.invalid",
                                  message: "The instance scale must contain three finite components.",
                                  scene: scenePath,
                                  instance: instanceIdentifier,
                                  asset: meshIdentifier.rawValue,
                                  sourceField: "instances[\(index)].scale")
            }
            guard let pose = SceneRenderPose(position: position,
                                             orientation: instanceOrientation,
                                             scale: scale) else {
                return diagnostic(code: "instance.invalid",
                                  message: "Each scale component must be nonzero and within the supported range.",
                                  scene: scenePath,
                                  instance: instanceIdentifier,
                                  asset: meshIdentifier.rawValue,
                                  sourceField: "instances[\(index)].scale")
            }
            let instance = SceneRenderInstance(identifier: identifier,
                                               entityIdentifier: entityIdentifier,
                                               meshIdentifier: meshIdentifier,
                                               previousPose: pose,
                                               currentPose: pose,
                                               visibilityMask: record.visibilityMask)
            instances.append(ValidatedInstance(index: index,
                                               identifier: record.identifier,
                                               value: instance))
        }

        for view in views {
            for instance in instances where instance.value.isVisible(in: view.value) {
                guard instance.value.localPosition(in: view.value, at: 0) != nil else {
                    return diagnostic(code: "instance.outside_view_budget",
                                      message: "The visible instance lies outside this view's world-origin offset budget.",
                                      scene: scenePath,
                                      view: view.identifier,
                                      instance: instance.identifier,
                                      asset: instance.value.meshIdentifier.rawValue,
                                      sourceField: "instances[\(instance.index)].positionMeters")
                }
            }
        }

        guard let snapshotBudget = SceneRenderSnapshotBudget(
            maximumViews: SceneDocument.maximumViewCount,
            maximumInstances: SceneDocument.maximumInstanceCount,
            maximumLogicalBytes: SceneDocument.maximumLogicalBytes
        ), RenderSceneSnapshot(frameIdentifier: 0,
                               interpolationAlpha: 0,
                               views: views.map(\.value),
                               instances: instances.map(\.value),
                               budget: snapshotBudget) != nil else {
            return diagnostic(code: "scene.invalid",
                              message: "The scene exceeds the bounded render snapshot budget.",
                              scene: scenePath,
                              sourceField: "$")
        }
        return nil
    }

    private static func worldPosition(_ values: [Double]) -> WorldPosition? {
        guard values.count == 3 else { return nil }
        return WorldPosition(meters: SIMD3<Double>(values[0], values[1], values[2]))
    }

    private static func orientation(_ values: [Float]) -> SceneRenderOrientation? {
        guard values.count == 4 else { return nil }
        return SceneRenderOrientation(xyzw: SIMD4<Float>(values[0], values[1], values[2], values[3]))
    }

    private static func vector3(_ values: [Float]) -> SIMD3<Float>? {
        guard values.count == 3,
              values.allSatisfy(\.isFinite) else { return nil }
        return SIMD3<Float>(values[0], values[1], values[2])
    }

    private static func assetCatalogDiagnostic(
        _ error: SceneMeshAssetCatalogError,
        options: PreflightOptions,
        resolvedEntries: [UInt64: ResolvedManifestEntry],
        references: [UInt64: (index: Int, identifier: UInt64, view: UInt64?)]
    ) -> PreflightDiagnostic {
        switch error {
        case let .tooManyMeshes(actual, limit):
            return diagnostic(code: "asset.too_many_meshes",
                              message: "The scene references \(actual) unique meshes; the catalog limit is \(limit).",
                              scene: options.scenePath,
                              sourceField: "instances[].meshIdentifier")
        case .missingAsset(let identifier):
            return missingAssetDiagnostic(identifier, scenePath: options.scenePath,
                                          references: references)
        case let .sourceBudgetExceeded(required, limit):
            return diagnostic(code: "asset.source_budget_exceeded",
                              message: "Referenced mesh sources need \(required) bytes; the catalog limit is \(limit) bytes.",
                              scene: options.scenePath,
                              sourceField: "assets")
        case let .logicalByteBudgetExceeded(required, limit):
            return diagnostic(code: "asset.logical_budget_exceeded",
                              message: "Decoded mesh payload needs \(required) bytes; the catalog limit is \(limit) bytes.",
                              scene: options.scenePath,
                              sourceField: "assets")
        case .sourceReadFailed(let identifier):
            return assetEntryDiagnostic(identifier, code: "asset.read_failed",
                                         message: "The referenced mesh file could not be read safely.",
                                         scenePath: options.scenePath,
                                         resolvedEntries: resolvedEntries,
                                         references: references)
        case .invalidPack(let identifier, let packError):
            let code: String
            let message: String
            switch packError {
            case .tooLarge:
                code = "asset.too_large"
                message = "The referenced mesh exceeds its bounded pack input limit."
            case .malformed:
                code = "asset.malformed"
                message = "The referenced mesh is not valid pack data."
            case .unsupportedVersion:
                code = "asset.unsupported_version"
                message = "The referenced mesh pack version is not supported."
            case .invalidMesh:
                code = "asset.invalid_mesh"
                message = "The referenced mesh data is invalid."
            }
            return assetEntryDiagnostic(identifier, code: code, message: message,
                                         scenePath: options.scenePath,
                                         resolvedEntries: resolvedEntries,
                                         references: references)
        }
    }

    private static func missingAssetDiagnostic(
        _ identifier: UInt64,
        scenePath: String,
        references: [UInt64: (index: Int, identifier: UInt64, view: UInt64?)]
    ) -> PreflightDiagnostic {
        let reference = references[identifier]
        return diagnostic(code: "asset.missing",
                          message: "The scene references mesh \(identifier), but the asset manifest has no mapping for it.",
                          scene: scenePath,
                          view: reference?.view,
                          instance: reference?.identifier,
                          asset: identifier,
                          sourceField: reference.map { "instances[\($0.index)].meshIdentifier" }
                              ?? "instances[].meshIdentifier")
    }

    private static func assetEntryDiagnostic(
        _ identifier: UInt64,
        code: String,
        message: String,
        scenePath: String,
        resolvedEntries: [UInt64: ResolvedManifestEntry],
        references: [UInt64: (index: Int, identifier: UInt64, view: UInt64?)]
    ) -> PreflightDiagnostic {
        let entry = resolvedEntries[identifier]
        let reference = references[identifier]
        return diagnostic(code: code,
                          message: message,
                          scene: scenePath,
                          view: reference?.view,
                          instance: reference?.identifier,
                          asset: identifier,
                          sourceField: entry.map { "assets[\($0.index)].path" }
                              ?? "assets")
    }

    private static func diagnostic(code: String,
                                   message: String,
                                   scene: String,
                                   view: UInt64? = nil,
                                   instance: UInt64? = nil,
                                   asset: UInt64? = nil,
                                   sourceField: String) -> PreflightDiagnostic {
        PreflightDiagnostic(severity: "error", code: code, message: message,
                            scene: scene, view: view, instance: instance,
                            asset: asset, sourceField: sourceField)
    }

    private static func decodingField(_ error: DecodingError) -> String {
        let path: [CodingKey]
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context),
             .dataCorrupted(let context):
            path = context.codingPath
        case .keyNotFound(let key, let context):
            path = context.codingPath + [key]
        @unknown default:
            path = []
        }
        guard !path.isEmpty else { return "$" }
        return path.reduce(into: "") { value, key in
            if let index = key.intValue {
                value += "[\(index)]"
            } else if value.isEmpty {
                value = key.stringValue
            } else {
                value += ".\(key.stringValue)"
            }
        }
    }
}
