import AegisAssets
import AegisCore
import Darwin
import Foundation
import simd

private enum SceneCommand: String {
    case inspect
    case validate
}

private enum OutputFormat: String {
    case human
    case json
}

private struct Invocation {
    let command: SceneCommand
    let sceneURL: URL
    let manifestURL: URL?
    let outputFormat: OutputFormat
}

private struct SceneViewSummary: Encodable {
    let index: Int
    let identifier: UInt64
}

private struct SceneInstanceSummary: Encodable {
    let index: Int
    let identifier: UInt64
    let entityIdentifier: UInt64
    let meshIdentifier: UInt64
    let viewIdentifiers: [UInt64]
}

private struct SceneAssetSummary: Encodable {
    let identifier: UInt64
    let path: String
}

private struct SceneDiagnostic: Encodable {
    let code: String
    let message: String
    let scene: String
    let viewIdentifiers: [UInt64]?
    let viewIndex: Int?
    let viewIdentifier: UInt64?
    let instanceIndex: Int?
    let instanceIdentifier: UInt64?
    let assetIdentifier: UInt64?
    let assetPath: String?
    let sourceField: String

    init(code: String, message: String, scene: String, sourceField: String,
         viewIdentifiers: [UInt64]? = nil, viewIndex: Int? = nil, viewIdentifier: UInt64? = nil,
         instanceIndex: Int? = nil,
         instanceIdentifier: UInt64? = nil, assetIdentifier: UInt64? = nil,
         assetPath: String? = nil) {
        self.code = code
        self.message = message
        self.scene = scene
        self.viewIdentifiers = viewIdentifiers
        self.viewIndex = viewIndex
        self.viewIdentifier = viewIdentifier
        self.instanceIndex = instanceIndex
        self.instanceIdentifier = instanceIdentifier
        self.assetIdentifier = assetIdentifier
        self.assetPath = assetPath
        self.sourceField = sourceField
    }
}

private struct SceneCommandReport: Encodable {
    let schemaVersion: Int
    let command: String
    let status: String
    let scene: String
    let viewCount: Int?
    let instanceCount: Int?
    let views: [SceneViewSummary]?
    let instances: [SceneInstanceSummary]?
    let assets: [SceneAssetSummary]?
    let sourceByteCount: Int?
    let logicalByteCount: Int?
    let diagnostics: [SceneDiagnostic]

    init(command: SceneCommand, status: String, scene: URL,
         views: [SceneViewSummary]? = nil, instances: [SceneInstanceSummary]? = nil,
         assets: [SceneAssetSummary]? = nil, sourceByteCount: Int? = nil,
         logicalByteCount: Int? = nil, diagnostics: [SceneDiagnostic] = []) {
        self.schemaVersion = 1
        self.command = command.rawValue
        self.status = status
        self.scene = scene.path
        self.viewCount = views?.count
        self.instanceCount = instances?.count
        self.views = views
        self.instances = instances
        self.assets = assets
        self.sourceByteCount = sourceByteCount
        self.logicalByteCount = logicalByteCount
        self.diagnostics = diagnostics
    }
}

private struct AssetManifestEntry: Decodable {
    let meshIdentifier: UInt64
    let path: String
}

private struct AssetManifest: Decodable {
    static let maximumEntries = SceneMeshAssetCatalogBudget.maximumUniqueMeshCount

    let schemaVersion: Int
    let assets: [AssetManifestEntry]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case assets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        var encodedAssets = try container.nestedUnkeyedContainer(forKey: .assets)
        if let count = encodedAssets.count, count > Self.maximumEntries {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: encodedAssets.codingPath,
                debugDescription: "The asset manifest exceeds its entry limit."
            ))
        }
        var decodedAssets: [AssetManifestEntry] = []
        decodedAssets.reserveCapacity(min(encodedAssets.count ?? 0, Self.maximumEntries))
        while !encodedAssets.isAtEnd {
            guard decodedAssets.count < Self.maximumEntries else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: encodedAssets.codingPath,
                    debugDescription: "The asset manifest exceeds its entry limit."
                ))
            }
            decodedAssets.append(try encodedAssets.decode(AssetManifestEntry.self))
        }
        assets = decodedAssets
    }
}

private struct ResolvedAssetMapping {
    let index: Int
    let entry: AssetManifestEntry
    let url: URL
}

private enum BoundedFileReadError: Error {
    case invalidFile
    case tooLarge(actualBytes: Int)
    case readFailed
}

private enum AssetPathOpenError: Error {
    case escapesRoot
    case missing
    case invalidFile
    case readFailed
}

private final class DirectoryHandle {
    let url: URL
    private let descriptor: Int32

    init(url: URL) throws {
        guard url.isFileURL, !url.path.utf8.contains(0) else {
            throw BoundedFileReadError.invalidFile
        }
        let opened = url.path.withCString { path in
            Darwin.open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        }
        guard opened >= 0 else { throw BoundedFileReadError.readFailed }
        var metadata = stat()
        guard Darwin.fstat(opened, &metadata) == 0,
              (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            _ = Darwin.close(opened)
            throw BoundedFileReadError.invalidFile
        }
        self.url = url.standardizedFileURL
        self.descriptor = opened
    }

    deinit {
        _ = Darwin.close(descriptor)
    }

    func openInputFile(named name: String) throws -> Int32 {
        guard !name.isEmpty, !name.utf8.contains(0), !name.contains("/") else {
            throw BoundedFileReadError.invalidFile
        }
        let opened = name.withCString { path in
            Darwin.openat(descriptor, path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        }
        guard opened >= 0 else { throw BoundedFileReadError.readFailed }
        return opened
    }

    func openAssetFile(relativePath: String) throws -> Int32 {
        guard let components = manifestPathComponents(relativePath), let last = components.last else {
            throw AssetPathOpenError.escapesRoot
        }
        var currentDirectory = Darwin.dup(descriptor)
        guard currentDirectory >= 0 else { throw AssetPathOpenError.readFailed }
        defer { _ = Darwin.close(currentDirectory) }

        for component in components.dropLast() {
            let next = component.withCString { path in
                Darwin.openat(currentDirectory, path,
                              O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
            }
            guard next >= 0 else {
                let errorCode = errno
                if errorCode == ELOOP || isSymbolicLink(component, in: currentDirectory) {
                    throw AssetPathOpenError.escapesRoot
                }
                if errorCode == ENOENT { throw AssetPathOpenError.missing }
                throw AssetPathOpenError.readFailed
            }
            _ = Darwin.close(currentDirectory)
            currentDirectory = next
        }

        let opened = last.withCString { path in
            Darwin.openat(currentDirectory, path,
                          O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard opened >= 0 else {
            let errorCode = errno
            if errorCode == ELOOP || isSymbolicLink(last, in: currentDirectory) {
                throw AssetPathOpenError.escapesRoot
            }
            if errorCode == ENOENT { throw AssetPathOpenError.missing }
            throw AssetPathOpenError.readFailed
        }
        var metadata = stat()
        guard Darwin.fstat(opened, &metadata) == 0,
              (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            _ = Darwin.close(opened)
            throw AssetPathOpenError.invalidFile
        }
        return opened
    }

    private func isSymbolicLink(_ name: String, in directoryDescriptor: Int32) -> Bool {
        var metadata = stat()
        let result = name.withCString { path in
            Darwin.fstatat(directoryDescriptor, path, &metadata, AT_SYMLINK_NOFOLLOW)
        }
        return result == 0 && (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK)
    }
}

enum CLIUsageError: Error, CustomStringConvertible {
    case invalid(String)

    var description: String {
        switch self {
        case let .invalid(message): message
        }
    }
}

private let usage = """
Usage:
  aegis-scene preview-v1 SCENE --assets MANIFEST --view ID WIDTH HEIGHT  (PNG on stdout)
  aegis-scene compose-v1 TEMPLATE --into SCENE --assets MANIFEST --seed N [--parent CHILD PARENT]...
    (--copy ID JITTER_CM POSE [--mesh NODE MESH | --pose NODE POSE]...)...
  aegis-scene assemble-v1 SCENE --assets MANIFEST --revision N
    (--template ID REVISION PATH [--parent CHILD PARENT]...)...
    (--copy ID TEMPLATE POSE [--attach PARENT_COPY NODE] [--mesh NODE MESH | --pose NODE POSE]...)...
    POSE = X Y Z QX QY QZ QW UNIFORM_SCALE
  aegis-scene color-v1 <mesh.json> R G B
  aegis-scene edit-v1 <scene.json> --assets <manifest.json> [--set INSTANCE ENTITY MESH X Y Z | --undo]...
  aegis-scene inspect <scene.json> [--format human|json]
  aegis-scene validate <scene.json> --assets <manifest.json> [--format human|json]

The manifest format is version 1: {"schemaVersion":1,"assets":[{"meshIdentifier":9,"path":"Meshes/9.json"}]}.
Manifest asset paths are relative to the manifest and may not escape its directory.
"""

private func parseInvocation(_ arguments: [String]) throws -> Invocation {
    guard arguments.count >= 2,
          let command = SceneCommand(rawValue: arguments[0]) else {
        throw CLIUsageError.invalid(usage)
    }

    let sceneURL = URL(fileURLWithPath: arguments[1]).standardizedFileURL
    var manifestURL: URL?
    var outputFormat = OutputFormat.human
    var sawFormat = false
    var index = 2
    while index < arguments.count {
        switch arguments[index] {
        case "--assets":
            guard manifestURL == nil, index + 1 < arguments.count else {
                throw CLIUsageError.invalid("--assets requires one manifest path and may be used once.\n\(usage)")
            }
            manifestURL = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            index += 2
        case "--format":
            guard !sawFormat, index + 1 < arguments.count,
                  let parsedFormat = OutputFormat(rawValue: arguments[index + 1]) else {
                throw CLIUsageError.invalid("--format must be human or json and may be used once.\n\(usage)")
            }
            outputFormat = parsedFormat
            sawFormat = true
            index += 2
        default:
            throw CLIUsageError.invalid("Unexpected argument: \(arguments[index])\n\(usage)")
        }
    }

    if command == .validate, manifestURL == nil {
        throw CLIUsageError.invalid("validate requires --assets <manifest.json>.\n\(usage)")
    }
    if command == .inspect, manifestURL != nil {
        throw CLIUsageError.invalid("inspect does not accept --assets. Use validate to load assets.\n\(usage)")
    }
    return Invocation(command: command, sceneURL: sceneURL,
                      manifestURL: manifestURL, outputFormat: outputFormat)
}

private func readBoundedFile(at url: URL, maximumBytes: Int) throws -> Data {
    guard url.isFileURL, maximumBytes >= 0, maximumBytes < Int.max,
          !url.path.utf8.contains(0) else {
        throw BoundedFileReadError.invalidFile
    }
    let descriptor = url.path.withCString { path in
        Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    }
    guard descriptor >= 0 else { throw BoundedFileReadError.readFailed }
    return try readBoundedFile(descriptor: descriptor, maximumBytes: maximumBytes)
}

private func readBoundedFile(named name: String, in directory: DirectoryHandle,
                             maximumBytes: Int) throws -> Data {
    guard maximumBytes >= 0, maximumBytes < Int.max else { throw BoundedFileReadError.invalidFile }
    let descriptor = try directory.openInputFile(named: name)
    return try readBoundedFile(descriptor: descriptor, maximumBytes: maximumBytes)
}

private func readBoundedFile(descriptor: Int32, maximumBytes: Int) throws -> Data {
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }

    var metadata = stat()
    guard Darwin.fstat(descriptor, &metadata) == 0,
          (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
        throw BoundedFileReadError.invalidFile
    }
    guard let size = Int(exactly: metadata.st_size), size >= 0 else {
        throw BoundedFileReadError.invalidFile
    }
    guard size <= maximumBytes else { throw BoundedFileReadError.tooLarge(actualBytes: size) }

    var data = Data()
    let readLimit = maximumBytes + 1
    while data.count < readLimit {
        let requested = min(64 * 1_024, readLimit - data.count)
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: requested)
        } catch {
            throw BoundedFileReadError.readFailed
        }
        guard let chunk, !chunk.isEmpty else { break }
        data.append(chunk)
    }
    guard data.count <= maximumBytes else {
        throw BoundedFileReadError.tooLarge(actualBytes: data.count)
    }
    return data
}

private func readAssetData(relativePath: String, in directory: DirectoryHandle,
                           maximumBytes: Int) throws -> Data {
    let descriptor = try directory.openAssetFile(relativePath: relativePath)
    do {
        return try readBoundedFile(descriptor: descriptor, maximumBytes: maximumBytes)
    } catch let error as BoundedFileReadError {
        if case let .tooLarge(actualBytes) = error {
            throw SceneMeshAssetCatalogDataReadError.tooLarge(actualBytes: actualBytes)
        }
        throw error
    }
}

private func sceneSummaries(_ document: SceneDocument) -> ([SceneViewSummary], [SceneInstanceSummary]) {
    let views = document.views.enumerated().map {
        SceneViewSummary(index: $0.offset, identifier: $0.element.identifier.rawValue)
    }
    let instances = document.instances.enumerated().map { index, instance in
        SceneInstanceSummary(
            index: index,
            identifier: instance.identifier.rawValue,
            entityIdentifier: instance.entityIdentifier.rawValue,
            meshIdentifier: instance.meshIdentifier.rawValue,
            viewIdentifiers: document.views.filter(instance.isVisible(in:)).map { $0.identifier.rawValue }
        )
    }
    return (views, instances)
}

private func decodeSceneDiagnostic(_ issue: SceneDocumentDecodeIssue, scene: URL) -> SceneDiagnostic {
    SceneDiagnostic(code: issue.code, message: issue.message, scene: scene.path,
                    sourceField: issue.sourceField,
                    viewIdentifiers: issue.viewIdentifiers,
                    viewIndex: issue.viewIndex,
                    viewIdentifier: issue.viewIdentifier,
                    instanceIndex: issue.instanceIndex,
                    instanceIdentifier: issue.instanceIdentifier,
                    assetIdentifier: issue.meshIdentifier)
}

private func fileReadDiagnostic(_ error: BoundedFileReadError, label: String, scene: URL,
                        sourceField: String, maximumBytes: Int) -> SceneDiagnostic {
    switch error {
    case .tooLarge:
        return SceneDiagnostic(code: "\(label).too_large",
                               message: "The \(label) file exceeds its \(maximumBytes)-byte input limit.",
                               scene: scene.path, sourceField: sourceField)
    case .invalidFile:
        return SceneDiagnostic(code: "\(label).invalid_file",
                               message: "The \(label) input must be a regular local file.",
                               scene: scene.path, sourceField: sourceField)
    case .readFailed:
        return SceneDiagnostic(code: "\(label).read_failed",
                               message: "The \(label) file could not be read.",
                               scene: scene.path, sourceField: sourceField)
    }
}

private func decoderSourceField(_ error: Error) -> String {
    let path: [any CodingKey]
    switch error {
    case let DecodingError.keyNotFound(key, context):
        path = context.codingPath + [key]
    case let DecodingError.typeMismatch(_, context),
         let DecodingError.valueNotFound(_, context),
         let DecodingError.dataCorrupted(context):
        path = context.codingPath
    default:
        return "$manifest"
    }

    var result = ""
    for key in path {
        if let index = key.intValue {
            result += "[\(index)]"
        } else {
            result += result.isEmpty ? key.stringValue : ".\(key.stringValue)"
        }
    }
    return result.isEmpty ? "$manifest" : result
}

/// Split at filesystem separator bytes even when a combining scalar follows
/// a slash. The components validated here are the ones passed to openat.
private func manifestPathComponents(_ path: String) -> [String]? {
    guard !path.isEmpty, !path.utf8.contains(0), !path.utf8.contains(0x5c) else { return nil }
    let parts = path.utf8.split(separator: 0x2f, omittingEmptySubsequences: false)
    guard parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) })
    else { return nil }
    return parts.map { String(decoding: $0, as: UTF8.self) }
}

private func manifestDiagnostic(_ error: Error, scene: URL) -> SceneDiagnostic {
    if let issue = error as? CLIUsageError {
        return SceneDiagnostic(code: "manifest.malformed", message: issue.description,
                               scene: scene.path, sourceField: "$manifest")
    }
    if let readError = error as? BoundedFileReadError {
        return fileReadDiagnostic(readError, label: "manifest", scene: scene,
                                  sourceField: "$manifest", maximumBytes: 64 * 1_024)
    }
    return SceneDiagnostic(code: "manifest.malformed",
                           message: "The asset manifest must be valid version 1 JSON with a bounded assets array.",
                           scene: scene.path, sourceField: decoderSourceField(error))
}

private func manifestMappings(_ manifest: AssetManifest, directory: DirectoryHandle,
                              scene: URL) -> (mappings: [UInt64: ResolvedAssetMapping], diagnostic: SceneDiagnostic?) {
    guard manifest.schemaVersion == 1 else {
        return ([:], SceneDiagnostic(code: "manifest.unsupported_version",
                                     message: "Asset manifest schema version \(manifest.schemaVersion) is not supported; expected version 1.",
                                     scene: scene.path, sourceField: "schemaVersion"))
    }
    var mappings: [UInt64: ResolvedAssetMapping] = [:]
    mappings.reserveCapacity(manifest.assets.count)
    for (index, entry) in manifest.assets.enumerated() {
        let field = "assets[\(index)].meshIdentifier"
        guard entry.meshIdentifier > 0 else {
            return ([:], SceneDiagnostic(code: "manifest.invalid_mesh_identifier",
                                         message: "Asset mesh identifiers must be greater than zero.",
                                         scene: scene.path, sourceField: field,
                                         assetIdentifier: entry.meshIdentifier))
        }
        guard manifestPathComponents(entry.path) != nil else {
            return ([:], SceneDiagnostic(code: "manifest.invalid_asset_path",
                                         message: "Asset paths must be non-empty relative paths without dot segments or backslashes.",
                                         scene: scene.path, sourceField: "assets[\(index)].path",
                                         assetIdentifier: entry.meshIdentifier, assetPath: entry.path))
        }
        guard mappings[entry.meshIdentifier] == nil else {
            return ([:], SceneDiagnostic(code: "manifest.duplicate_mesh_identifier",
                                         message: "The asset manifest maps mesh identifier \(entry.meshIdentifier) more than once.",
                                         scene: scene.path, sourceField: field,
                                         assetIdentifier: entry.meshIdentifier, assetPath: entry.path))
        }
        do {
            let descriptor = try directory.openAssetFile(relativePath: entry.path)
            _ = Darwin.close(descriptor)
        } catch AssetPathOpenError.escapesRoot {
            return ([:], SceneDiagnostic(code: "manifest.asset_path_escapes_root",
                                         message: "Asset paths may not traverse symlinks or escape the asset manifest directory.",
                                         scene: scene.path, sourceField: "assets[\(index)].path",
                                         assetIdentifier: entry.meshIdentifier, assetPath: entry.path))
        } catch AssetPathOpenError.missing {
            // Missing referenced files receive a scene instance diagnostic during catalog loading.
        } catch {
            // File type, permissions, and read errors are reported by the bounded catalog loader.
        }
        let url = directory.url.appendingPathComponent(entry.path, isDirectory: false).standardizedFileURL
        mappings[entry.meshIdentifier] = ResolvedAssetMapping(index: index, entry: entry, url: url)
    }
    return (mappings, nil)
}

private func missingAssetDiagnostics(document: SceneDocument, mappings: [UInt64: ResolvedAssetMapping],
                             scene: URL) -> [SceneDiagnostic] {
    document.instances.enumerated().compactMap { index, instance in
        let meshIdentifier = instance.meshIdentifier.rawValue
        guard mappings[meshIdentifier] == nil else { return nil }
        let visibleViews = document.views.filter(instance.isVisible(in:)).map { $0.identifier.rawValue }
        let viewText = visibleViews.isEmpty ? "no view" : "view identifiers \(visibleViews)"
        return SceneDiagnostic(
            code: "asset.missing_reference",
            message: "Scene instance \(instance.identifier.rawValue) references mesh asset \(meshIdentifier), which has no entry in the selected asset manifest (visible in \(viewText)).",
            scene: scene.path,
            sourceField: "instances[\(index)].meshIdentifier",
            viewIdentifiers: visibleViews,
            instanceIndex: index,
            instanceIdentifier: instance.identifier.rawValue,
            assetIdentifier: meshIdentifier
        )
    }
}

private func catalogDiagnostic(_ error: SceneMeshAssetCatalogError, document: SceneDocument,
                       mappings: [UInt64: ResolvedAssetMapping], scene: URL) -> SceneDiagnostic {
    switch error {
    case let .tooManyMeshes(actual, limit):
        return SceneDiagnostic(code: "asset.too_many_meshes",
                               message: "The scene references \(actual) unique meshes; the catalog limit is \(limit).",
                               scene: scene.path, sourceField: "instances[].meshIdentifier")
    case let .missingAsset(identifier):
        if let (index, instance) = document.instances.enumerated().first(where: {
            $0.element.meshIdentifier.rawValue == identifier
        }) {
            let views = document.views.filter(instance.isVisible(in:)).map { $0.identifier.rawValue }
            return SceneDiagnostic(code: "asset.missing_reference",
                                   message: "Scene instance \(instance.identifier.rawValue) references mesh asset \(identifier), which has no entry in the selected asset manifest.",
                                   scene: scene.path, sourceField: "instances[\(index)].meshIdentifier",
                                   viewIdentifiers: views, instanceIndex: index,
                                   instanceIdentifier: instance.identifier.rawValue,
                                   assetIdentifier: identifier)
        }
        return SceneDiagnostic(code: "asset.missing_reference",
                               message: "Mesh asset \(identifier) is not available in the selected asset manifest.",
                               scene: scene.path, sourceField: "instances[].meshIdentifier",
                               assetIdentifier: identifier)
    case let .sourceBudgetExceeded(required, limit):
        return SceneDiagnostic(code: "asset.source_budget_exceeded",
                               message: "Referenced mesh assets require \(required) source bytes; the catalog limit is \(limit).",
                               scene: scene.path, sourceField: "assets")
    case let .logicalByteBudgetExceeded(required, limit):
        return SceneDiagnostic(code: "asset.logical_budget_exceeded",
                               message: "Referenced mesh assets require \(required) logical bytes; the catalog limit is \(limit).",
                               scene: scene.path, sourceField: "assets")
    case let .sourceReadFailed(identifier):
        let mapping = mappings[identifier]
        return assetDiagnostic(code: "asset.read_failed",
                               message: "Mesh asset \(identifier) could not be read as a regular bounded file.",
                               identifier: identifier, mapping: mapping, document: document, scene: scene)
    case let .invalidPack(identifier, packError):
        let code: String
        let message: String
        switch packError {
        case .tooLarge:
            code = "asset.pack_too_large"
            message = "Mesh asset \(identifier) exceeds its supported pack size or format budget."
        case .malformed:
            code = "asset.pack_malformed"
            message = "Mesh asset \(identifier) is not a valid supported mesh pack."
        case let .unsupportedVersion(version):
            code = "asset.pack_unsupported_version"
            message = "Mesh asset \(identifier) uses unsupported pack version \(version)."
        case .invalidMesh:
            code = "asset.pack_invalid_mesh"
            message = "Mesh asset \(identifier) contains invalid mesh data."
        }
        return assetDiagnostic(code: code, message: message, identifier: identifier,
                               mapping: mappings[identifier], document: document, scene: scene)
    }
}

private func assetDiagnostic(code: String, message: String, identifier: UInt64,
                     mapping: ResolvedAssetMapping?, document: SceneDocument,
                     scene: URL) -> SceneDiagnostic {
    if let (index, instance) = document.instances.enumerated().first(where: {
        $0.element.meshIdentifier.rawValue == identifier
    }) {
        let views = document.views.filter(instance.isVisible(in:)).map { $0.identifier.rawValue }
        return SceneDiagnostic(code: code, message: message, scene: scene.path,
                               sourceField: mapping.map { "assets[\($0.index)].path" } ?? "instances[\(index)].meshIdentifier",
                               viewIdentifiers: views, instanceIndex: index,
                               instanceIdentifier: instance.identifier.rawValue,
                               assetIdentifier: identifier, assetPath: mapping?.url.path)
    }
    return SceneDiagnostic(code: code, message: message, scene: scene.path,
                           sourceField: mapping.map { "assets[\($0.index)].path" } ?? "assets",
                           assetIdentifier: identifier, assetPath: mapping?.url.path)
}

private typealias ValidatedScene = (SceneDocument, SceneMeshAssetCatalog) -> Void

private func report(for invocation: Invocation, validated: ValidatedScene? = nil) -> SceneCommandReport {
    let scene = invocation.sceneURL
    let sceneData: Data
    do {
        sceneData = try readBoundedFile(at: scene, maximumBytes: SceneDocument.maximumEncodedBytes)
    } catch let error as BoundedFileReadError {
        let diagnostic = fileReadDiagnostic(error, label: "scene", scene: scene,
                                            sourceField: "$scene",
                                            maximumBytes: SceneDocument.maximumEncodedBytes)
        return SceneCommandReport(command: invocation.command, status: "invalid",
                                  scene: scene, diagnostics: [diagnostic])
    } catch {
        let diagnostic = SceneDiagnostic(code: "scene.read_failed",
                                         message: "The scene file could not be read.",
                                         scene: scene.path, sourceField: "$scene")
        return SceneCommandReport(command: invocation.command, status: "invalid",
                                  scene: scene, diagnostics: [diagnostic])
    }

    return report(for: invocation, sceneData: sceneData, validated: validated)
}

private func report(for invocation: Invocation, sceneData: Data, templateMeshes: Set<UInt64> = [],
                    validated: ValidatedScene? = nil) -> SceneCommandReport {
    let scene = invocation.sceneURL
    let document: SceneDocument
    switch SceneDocument.decodeWithDiagnostics(sceneData) {
    case let .success(decoded):
        document = decoded
    case let .failure(issue):
        return SceneCommandReport(command: invocation.command, status: "invalid",
                                  scene: scene, diagnostics: [decodeSceneDiagnostic(issue, scene: scene)])
    }

    let (views, instances) = sceneSummaries(document)
    guard invocation.command == .validate, let manifestURL = invocation.manifestURL else {
        return SceneCommandReport(command: .inspect, status: "inspected", scene: scene,
                                  views: views, instances: instances)
    }

    let manifestDirectory: DirectoryHandle
    do {
        manifestDirectory = try DirectoryHandle(url: manifestURL.deletingLastPathComponent())
    } catch let error as BoundedFileReadError {
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances,
                                  diagnostics: [manifestDiagnostic(error, scene: scene)])
    } catch {
        let diagnostic = SceneDiagnostic(code: "manifest.read_failed",
                                         message: "The asset manifest directory could not be opened.",
                                         scene: scene.path, sourceField: "$manifest")
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances,
                                  diagnostics: [diagnostic])
    }

    let manifestData: Data
    do {
        manifestData = try readBoundedFile(named: manifestURL.lastPathComponent,
                                           in: manifestDirectory, maximumBytes: 64 * 1_024)
    } catch let error as BoundedFileReadError {
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances,
                                  diagnostics: [manifestDiagnostic(error, scene: scene)])
    } catch {
        let diagnostic = SceneDiagnostic(code: "manifest.read_failed",
                                         message: "The asset manifest could not be read.",
                                         scene: scene.path, sourceField: "$manifest")
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances,
                                  diagnostics: [diagnostic])
    }

    let manifest: AssetManifest
    do {
        // The key-count scan reads UTF-8 bytes. Match the V1 scene encoding
        // before Foundation can auto-detect multibyte structural characters.
        guard !manifestData.contains(0), String(data: manifestData, encoding: .utf8) != nil else {
            throw CLIUsageError.invalid("Asset manifest must use UTF-8 JSON without raw NUL bytes.")
        }
        manifest = try JSONDecoder().decode(AssetManifest.self, from: manifestData)
        _ = try uniqueObject(manifestData, role: "Asset manifest")
    } catch {
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances,
                                  diagnostics: [manifestDiagnostic(error, scene: scene)])
    }
    let resolved = manifestMappings(manifest, directory: manifestDirectory, scene: scene)
    if let diagnostic = resolved.diagnostic {
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances, diagnostics: [diagnostic])
    }
    let mappings = resolved.mappings
    // A complete set of overrides cannot hide a missing template reference.
    if let id = templateMeshes.filter({ mappings[$0] == nil }).min() {
        let issue = assetDiagnostic(code: "asset.missing_reference",
            message: "Template mesh \(id) has no entry in the selected asset manifest.",
            identifier: id, mapping: nil, document: document, scene: scene)
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances, diagnostics: [issue])
    }
    let missing = missingAssetDiagnostics(document: document, mappings: mappings, scene: scene)
    guard missing.isEmpty else {
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances, diagnostics: missing)
    }

    do {
        let catalog = try SceneMeshAssetCatalog.load(for: document, resolveData: { identifier, maximumBytes in
            guard let mapping = mappings[identifier.rawValue] else { return nil }
            return try readAssetData(relativePath: mapping.entry.path,
                                     in: manifestDirectory,
                                     maximumBytes: maximumBytes)
        })
        validated?(document, catalog)
        let assets = catalog.assets.map { asset in
            SceneAssetSummary(identifier: asset.identifier.rawValue,
                              path: mappings[asset.identifier.rawValue]?.url.path ?? "")
        }
        return SceneCommandReport(command: .validate, status: "valid", scene: scene,
                                  views: views, instances: instances, assets: assets,
                                  sourceByteCount: catalog.sourceByteCount,
                                  logicalByteCount: catalog.logicalByteCount)
    } catch let error as SceneMeshAssetCatalogError {
        let diagnostic = catalogDiagnostic(error, document: document,
                                           mappings: mappings, scene: scene)
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances,
                                  diagnostics: [diagnostic])
    } catch {
        let diagnostic = SceneDiagnostic(code: "asset.validation_failed",
                                         message: "The referenced mesh assets could not be validated.",
                                         scene: scene.path, sourceField: "assets")
        return SceneCommandReport(command: .validate, status: "invalid", scene: scene,
                                  views: views, instances: instances,
                                  diagnostics: [diagnostic])
    }
}

private func humanOutput(_ report: SceneCommandReport) -> String {
    if !report.diagnostics.isEmpty {
        return report.diagnostics.map { diagnostic in
            var context = ["scene: \(diagnostic.scene)"]
            if let viewIdentifiers = diagnostic.viewIdentifiers {
                context.append("views: \(viewIdentifiers)")
            }
            if let viewIndex = diagnostic.viewIndex {
                let identifier = diagnostic.viewIdentifier.map(String.init) ?? "unknown"
                context.append("view: index \(viewIndex), identifier \(identifier)")
            }
            if let instanceIndex = diagnostic.instanceIndex {
                let identifier = diagnostic.instanceIdentifier.map(String.init) ?? "unknown"
                context.append("instance: index \(instanceIndex), identifier \(identifier)")
            }
            if let assetIdentifier = diagnostic.assetIdentifier {
                context.append("asset: \(assetIdentifier)")
            }
            if let assetPath = diagnostic.assetPath {
                context.append("asset path: \(assetPath)")
            }
            return "ERROR [\(diagnostic.code)] \(diagnostic.message)\n  " +
                context.joined(separator: "; ") +
                "\n  sourceField: \(diagnostic.sourceField)"
        }.joined(separator: "\n")
    }
    if report.status == "valid" {
        let assetCount = report.assets?.count ?? 0
        return "Scene \(report.scene) is valid: \(report.viewCount ?? 0) views, " +
            "\(report.instanceCount ?? 0) instances, \(assetCount) mesh assets " +
            "(\(report.sourceByteCount ?? 0) source bytes, \(report.logicalByteCount ?? 0) logical bytes)."
    }
    var lines = ["Scene \(report.scene): \(report.viewCount ?? 0) views, \(report.instanceCount ?? 0) instances."]
    for view in report.views ?? [] {
        lines.append("  views[\(view.index)] identifier=\(view.identifier)")
    }
    for instance in report.instances ?? [] {
        lines.append("  instances[\(instance.index)] identifier=\(instance.identifier) " +
                     "entity=\(instance.entityIdentifier) mesh=\(instance.meshIdentifier) " +
                     "visibleViews=\(instance.viewIdentifiers)")
    }
    return lines.joined(separator: "\n")
}

private func emit(_ report: SceneCommandReport, format: OutputFormat) -> Never {
    switch format {
    case .human:
        print(humanOutput(report))
    case .json:
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        } catch {
            FileHandle.standardError.write(Data("Could not encode the command report.\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
    exit(report.status == "invalid" ? EXIT_FAILURE : EXIT_SUCCESS)
}

private func editColor(_ args: [String]) throws -> Data {
    guard args.count == 5 else { throw CLIUsageError.invalid(usage) }
    let rgb = args.dropFirst(2).compactMap { Double($0) }
    guard rgb.count == 3, rgb.allSatisfy({ (0...1).contains($0) }) else {
        throw CLIUsageError.invalid("Expected three finite linear channels in [0,1].")
    }
    let input = try readBoundedFile(at: URL(fileURLWithPath: args[1]), maximumBytes: StaticMeshPack.maximumBytes)
    _ = try StaticMeshPack.decode(input)
    guard var pack = try JSONSerialization.jsonObject(with: input) as? [String: Any],
          pack["version"] as? Int == 1 else {
        throw CLIUsageError.invalid("Expected a V1 JSON mesh.")
    }
    pack["linearColor"] = rgb
    let output = try JSONSerialization.data(withJSONObject: pack, options: [.sortedKeys])
    _ = try StaticMeshPack.decode(output)
    return output
}

private func editScene(_ args: [String]) throws -> Data {
    guard (5...60).contains(args.count), args[2] == "--assets" else { throw CLIUsageError.invalid(usage) }
    let invocation = try parseInvocation(["validate", args[1], "--assets", args[3]])
    var current = try readBoundedFile(at: invocation.sceneURL, maximumBytes: SceneDocument.maximumEncodedBytes)
    var history = [Data]()
    var cursor = 4
    for step in 0...8 {
        let checked = try autoreleasepool {
            let result = report(for: invocation, sceneData: current)
            guard result.status == "valid", let instances = result.instances else {
                throw CLIUsageError.invalid("Step \(step): " + humanOutput(result))
            }
            return instances
        }
        if cursor == args.count { return current }
        guard step < 8 else { break }
        if args[cursor] == "--undo" {
            guard let prior = history.popLast() else { throw CLIUsageError.invalid("Nothing to undo.") }
            current = prior
            cursor += 1
            continue
        }
        guard args[cursor] == "--set", cursor + 6 < args.count,
              let id = UInt64(args[cursor + 1]), let entity = UInt64(args[cursor + 2]),
              let mesh = UInt64(args[cursor + 3]),
              let index = checked.firstIndex(where: { $0.identifier == id }) else {
            throw CLIUsageError.invalid("Expected a known instance and valid edit.\n" + usage)
        }
        let position = args[(cursor + 4)...(cursor + 6)].compactMap { Double($0) }
        guard position.count == 3, position.allSatisfy({ $0.isFinite }) else {
            throw CLIUsageError.invalid("Expected three finite coordinates.")
        }
        let candidate = try autoreleasepool {
            guard var root = try JSONSerialization.jsonObject(with: current) as? [String: Any],
                  var rows = root["instances"] as? [[String: Any]], rows.indices.contains(index),
                  rows[index]["identifier"] as? UInt64 == id else {
                throw CLIUsageError.invalid("Ambiguous instance identifier.")
            }
            rows[index]["entityIdentifier"] = entity
            rows[index]["meshIdentifier"] = mesh
            rows[index]["positionMeters"] = position
            root["instances"] = rows
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }
        history.append(current)
        current = candidate
        cursor += 7
    }
    throw CLIUsageError.invalid("At most eight edits are supported.")
}

private func sceneRow(_ instance: SceneRenderInstance) -> [String: Any] {
    let pose = instance.currentPose
    let p = pose.position.meters
    let q = pose.orientation.xyzw
    return ["identifier": instance.identifier.rawValue, "entityIdentifier": instance.entityIdentifier.rawValue,
            "meshIdentifier": instance.meshIdentifier.rawValue, "positionMeters": [p.x, p.y, p.z],
            "orientationXYZW": [q.x, q.y, q.z, q.w], "scale": [pose.scale.x, pose.scale.y, pose.scale.z],
            "visibilityMask": instance.visibilityMask]
}

// A dictionary decoder may silently collapse repeated keys, including escaped
// spellings. On already validated, depth-bounded JSON, every colon outside a
// string is one member. Compare that count with the materialized object.
private func memberCount(_ data: Data) -> Int {
    var count = 0, quoted = false, escaped = false
    for byte in data {
        if escaped { escaped = false }
        else if quoted && byte == 0x5c { escaped = true }
        else if byte == 0x22 { quoted.toggle() }
        else if !quoted && byte == 0x3a { count += 1 }
    }
    return count
}

private func uniqueObject(_ data: Data, role: String) throws -> [String: Any] {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          memberCount(data) == (try memberCount(JSONSerialization.data(withJSONObject: root))) else {
        throw CLIUsageError.invalid("\(role) contains ambiguous JSON object keys.")
    }
    return root
}

private func compositionInput(_ data: Data, role: String) throws -> (SceneDocument, [String: Any]) {
    switch SceneDocument.decodeWithDiagnostics(data) {
    case let .success(document):
        return (document, try uniqueObject(data, role: role))
    case let .failure(issue):
        throw CLIUsageError.invalid("\(role) \(issue.code) at \(issue.sourceField): \(issue.message)")
    }
}

private func composeScene(_ args: [String]) throws -> Data {
    guard (9...4096).contains(args.count), args[2] == "--into", args[4] == "--assets",
          args[6] == "--seed", args[7].utf8.count <= 64, let seed = UInt64(args[7]) else { throw CLIUsageError.invalid(usage) }
    let recipe = try Composition(args.dropFirst(8))
    let invocation = try parseInvocation(["validate", args[3], "--assets", args[5]])
    let local = try readBoundedFile(at: URL(fileURLWithPath: args[1]), maximumBytes: SceneDocument.maximumEncodedBytes)
    let (template, _) = try compositionInput(local, role: "Template")
    let prefab = try ScenePrefabV1(document: template, parents: recipe.parents,
        meshes: recipe.meshes.union(template.instances.map { $0.meshIdentifier.rawValue }))
    let data = try readBoundedFile(at: invocation.sceneURL, maximumBytes: SceneDocument.maximumEncodedBytes)
    let (base, destination) = try compositionInput(data, role: "Destination")
    // One-shot expansion has no previous result or persisted recipe digest.
    let result = try SeededSceneV1(prefab: prefab, sourceRevision: 1, seed: seed, placements: recipe.placements,
                                   maximumInstances: SceneDocument.maximumInstanceCount - base.instances.count)
    return try publish(result.instances, into: base, destination: destination, invocation: invocation)
}

private func assembleScene(_ args: [String]) throws -> Data {
    guard (7...4096).contains(args.count), args[2] == "--assets", args[4] == "--revision",
          args[5].utf8.count <= 64, let revision = UInt64(args[5]), revision > 0 else {
        throw CLIUsageError.invalid(usage)
    }
    let recipe = try HierarchyComposition(args.dropFirst(6))
    let invocation = try parseInvocation(["validate", args[1], "--assets", args[3]])
    let data = try readBoundedFile(at: invocation.sceneURL, maximumBytes: SceneDocument.maximumEncodedBytes)
    let (base, destination) = try compositionInput(data, role: "Destination")
    var remaining = SceneDocument.maximumEncodedBytes
    var templates = [ScenePrefabHierarchyV1.Template]()
    var required = Set<UInt64>()
    for source in recipe.sources {
        let bytes: Data
        do {
            bytes = try readBoundedFile(at: URL(fileURLWithPath: source.path), maximumBytes: remaining)
        } catch {
            throw CLIUsageError.invalid("Template \(source.id) must be readable and fit the remaining \(remaining) bytes.")
        }
        remaining -= bytes.count
        let (document, _) = try compositionInput(bytes, role: "Template \(source.id)")
        let original = Set(document.instances.map { $0.meshIdentifier.rawValue })
        let prefab = try ScenePrefabV1(document: document, parents: source.parents,
            meshes: original.union(recipe.meshOverrides[source.id] ?? []))
        required.formUnion(original)
        templates.append(.init(id: source.id, revision: source.revision, prefab: prefab))
    }
    let result = try ScenePrefabHierarchyV1(schemaVersion: 1, sourceRevision: revision, templates: templates,
        placements: recipe.placements, maximumInstances: SceneDocument.maximumInstanceCount - base.instances.count,
        maximumDepth: 64)
    let output = try publish(result.instances, into: base, destination: destination,
                             invocation: invocation, templateMeshes: required)
    let digest = result.sha256.map { String(format: "%02x", $0) }.joined()
    let summary = "Hierarchy V1 revision=\(revision) copies=\(result.rebuiltCopies) "
        + "instances=\(result.instances.count) logicalBytes=\(result.logicalInstanceBytes) sha256=\(digest)\n"
    try FileHandle.standardError.write(contentsOf: Data(summary.utf8))
    return output
}

/// Both authoring commands validate the complete candidate before writing stdout.
private func publish(_ generated: [SceneRenderInstance], into base: SceneDocument, destination: [String: Any],
                     invocation: Invocation, templateMeshes: Set<UInt64> = []) throws -> Data {
    let existing = Set(base.instances.map { $0.entityIdentifier })
    guard generated.allSatisfy({ !existing.contains($0.entityIdentifier) }) else {
        throw CLIUsageError.invalid("Generated entity collides with the destination. Choose other copy IDs.")
    }
    var root = destination
    guard var rows = root["instances"] as? [[String: Any]] else { throw CLIUsageError.invalid("Invalid destination.") }
    rows.append(contentsOf: generated.map(sceneRow))
    root["instances"] = rows
    let output = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    let checked = report(for: invocation, sceneData: output, templateMeshes: templateMeshes)
    guard checked.status == "valid" else { throw CLIUsageError.invalid(humanOutput(checked)) }
    let combined = try SceneDocument.decode(output)
    let appended = combined.instances.dropFirst(base.instances.count)
    guard combined.views == base.views, combined.instances.starts(with: base.instances),
          appended.count == generated.count,
          zip(appended, generated).allSatisfy({ actual, expected in
              actual.identifier == expected.identifier && actual.entityIdentifier == expected.entityIdentifier
                  && actual.meshIdentifier == expected.meshIdentifier && actual.visibilityMask == expected.visibilityMask
                  && actual.currentPose.position == expected.currentPose.position
                  && actual.currentPose.scale == expected.currentPose.scale
                  // V1 normalizes each quaternion again when decoding.
                  && simd_distance(actual.currentPose.orientation.xyzw, expected.currentPose.orientation.xyzw) <= 1e-6
          }) else {
        throw CLIUsageError.invalid("Destination did not round-trip unchanged.")
    }
    return output
}

private func previewScene(_ args: [String]) throws -> Data {
    guard args.count == 8, args[2] == "--assets", args[4] == "--view",
          args[5...].allSatisfy({ $0.utf8.count <= 20 }),
          let id = UInt64(args[5]), id != 0, let width = Int(args[6]), let height = Int(args[7]),
          (64...3840).contains(width), (64...3840).contains(height), width * height <= 3840 * 2160 else {
        throw CLIUsageError.invalid(usage)
    }
    let invocation = try parseInvocation(["validate", args[1], "--assets", args[3]])
    // Render the exact inputs admitted by validate. Never reopen a manifest or asset.
    var inputs: (SceneDocument, SceneMeshAssetCatalog)?
    let checked = report(for: invocation) { inputs = ($0, $1) }
    guard checked.status == "valid", let (document, catalog) = inputs else {
        throw CLIUsageError.invalid(humanOutput(checked))
    }
    return try ScenePreview.png(document, catalog: catalog, viewID: id, width: width, height: height)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] || arguments == ["help"] {
    print(usage)
    exit(EXIT_SUCCESS)
}
do {
    if arguments.first == "preview-v1" {
        try FileHandle.standardOutput.write(contentsOf: previewScene(arguments))
        exit(EXIT_SUCCESS)
    }
    if arguments.first == "assemble-v1" {
        try FileHandle.standardOutput.write(contentsOf: assembleScene(arguments))
        exit(EXIT_SUCCESS)
    }
    if arguments.first == "compose-v1" {
        try FileHandle.standardOutput.write(contentsOf: composeScene(arguments))
        exit(EXIT_SUCCESS)
    }
    if arguments.first == "color-v1" {
        try FileHandle.standardOutput.write(contentsOf: editColor(arguments))
        exit(EXIT_SUCCESS)
    }
    if arguments.first == "edit-v1" {
        try FileHandle.standardOutput.write(contentsOf: editScene(arguments))
        exit(EXIT_SUCCESS)
    }
    let invocation = try parseInvocation(arguments)
    emit(report(for: invocation), format: invocation.outputFormat)
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(2)
}
