import AegisCore
import Foundation

public enum SceneMeshAssetCatalogError: Error, Equatable {
    case tooManyMeshes(actual: Int, limit: Int)
    case missingAsset(UInt64)
    case sourceBudgetExceeded(required: Int, limit: Int)
    case logicalByteBudgetExceeded(required: Int, limit: Int)
    case sourceReadFailed(UInt64)
    case invalidPack(UInt64, StaticMeshPackError)
}

/// Game-selected limits for one load operation. These limits apply to this catalog, not total world size.
public struct SceneMeshAssetCatalogBudget: Equatable, Sendable {
    public static let maximumUniqueMeshCount = 1_024
    public static let maximumAggregateSourceBytes = 1_073_741_824
    public static let maximumAggregateLogicalBytes = 1_073_741_824

    public let maximumUniqueMeshes: Int
    public let maximumAggregateSourceBytes: Int
    public let maximumAggregateLogicalBytes: Int

    public static let standard = SceneMeshAssetCatalogBudget(
        maximumUniqueMeshes: 128,
        maximumAggregateSourceBytes: 64 * 1_024 * 1_024,
        maximumAggregateLogicalBytes: 128 * 1_024 * 1_024
    )!

    public init?(maximumUniqueMeshes: Int, maximumAggregateSourceBytes: Int,
                 maximumAggregateLogicalBytes: Int = Self.maximumAggregateLogicalBytes) {
        guard (0...Self.maximumUniqueMeshCount).contains(maximumUniqueMeshes),
              (0...Self.maximumAggregateSourceBytes).contains(maximumAggregateSourceBytes),
              (0...Self.maximumAggregateLogicalBytes).contains(maximumAggregateLogicalBytes) else { return nil }
        self.maximumUniqueMeshes = maximumUniqueMeshes
        self.maximumAggregateSourceBytes = maximumAggregateSourceBytes
        self.maximumAggregateLogicalBytes = maximumAggregateLogicalBytes
    }
}

public struct SceneMeshAsset: Equatable, Sendable {
    public let identifier: SceneRenderIdentifier
    public let mesh: SceneMesh

    public init(identifier: SceneRenderIdentifier, mesh: SceneMesh) {
        self.identifier = identifier
        self.mesh = mesh
    }
}

/// Loads only the unique mesh IDs referenced by one scene document.
///
/// The game maps opaque IDs to local URLs. Asset paths never come from the scene file; each URL is
/// checked as a regular non-symlink file and read through the bounded `StaticMeshPack` path.
public struct SceneMeshAssetCatalog: Equatable, Sendable {
    public let assets: [SceneMeshAsset]
    public let sourceByteCount: Int
    public let logicalByteCount: Int

    private init(assets: [SceneMeshAsset], sourceByteCount: Int, logicalByteCount: Int) {
        self.assets = assets
        self.sourceByteCount = sourceByteCount
        self.logicalByteCount = logicalByteCount
    }

    public static func load(
        for document: SceneDocument,
        budget: SceneMeshAssetCatalogBudget = .standard,
        resolveURL: (SceneRenderIdentifier) throws -> URL?
    ) throws -> SceneMeshAssetCatalog {
        let identifiers = Set(document.instances.map(\.meshIdentifier)).sorted {
            $0.rawValue < $1.rawValue
        }
        guard identifiers.count <= budget.maximumUniqueMeshes else {
            throw SceneMeshAssetCatalogError.tooManyMeshes(actual: identifiers.count,
                                                           limit: budget.maximumUniqueMeshes)
        }

        var assets: [SceneMeshAsset] = []
        assets.reserveCapacity(identifiers.count)
        var totalSourceBytes = 0
        var totalLogicalBytes = 0
        for identifier in identifiers {
            let remainingBudget = budget.maximumAggregateSourceBytes - totalSourceBytes
            guard remainingBudget > 0 else {
                throw SceneMeshAssetCatalogError.sourceBudgetExceeded(
                    required: budget.maximumAggregateSourceBytes + 1,
                    limit: budget.maximumAggregateSourceBytes
                )
            }
            guard let url = try resolveURL(identifier) else {
                throw SceneMeshAssetCatalogError.missingAsset(identifier.rawValue)
            }

            let maximumReadBytes = min(StaticMeshPack.maximumInputBytes, remainingBudget)
            let data: Data
            do {
                data = try StaticMeshPack.readData(from: url, maximumBytes: maximumReadBytes)
            } catch let error as StaticMeshPackReadError {
                guard maximumReadBytes < StaticMeshPack.maximumInputBytes else {
                    throw SceneMeshAssetCatalogError.invalidPack(identifier.rawValue, .tooLarge)
                }
                let (requiredBytes, overflow) = totalSourceBytes.addingReportingOverflow(error.actualBytes)
                throw SceneMeshAssetCatalogError.sourceBudgetExceeded(
                    required: overflow ? Int.max : requiredBytes,
                    limit: budget.maximumAggregateSourceBytes
                )
            } catch let error as StaticMeshPackError {
                throw SceneMeshAssetCatalogError.invalidPack(identifier.rawValue, error)
            } catch {
                throw SceneMeshAssetCatalogError.sourceReadFailed(identifier.rawValue)
            }

            let (requiredBytes, overflow) = totalSourceBytes.addingReportingOverflow(data.count)
            guard !overflow, requiredBytes <= budget.maximumAggregateSourceBytes else {
                throw SceneMeshAssetCatalogError.sourceBudgetExceeded(
                    required: overflow ? Int.max : requiredBytes,
                    limit: budget.maximumAggregateSourceBytes
                )
            }

            let mesh: SceneMesh
            do {
                mesh = try StaticMeshPack.decode(data)
            } catch let error as StaticMeshPackError {
                throw SceneMeshAssetCatalogError.invalidPack(identifier.rawValue, error)
            } catch {
                throw SceneMeshAssetCatalogError.invalidPack(identifier.rawValue, .malformed)
            }

            let (requiredLogicalBytes, logicalOverflow) =
                totalLogicalBytes.addingReportingOverflow(mesh.logicalByteCount)
            guard !logicalOverflow, requiredLogicalBytes <= budget.maximumAggregateLogicalBytes else {
                throw SceneMeshAssetCatalogError.logicalByteBudgetExceeded(
                    required: logicalOverflow ? Int.max : requiredLogicalBytes,
                    limit: budget.maximumAggregateLogicalBytes
                )
            }
            assets.append(SceneMeshAsset(identifier: identifier, mesh: mesh))
            totalSourceBytes = requiredBytes
            totalLogicalBytes = requiredLogicalBytes
        }
        return SceneMeshAssetCatalog(
            assets: assets,
            sourceByteCount: totalSourceBytes,
            logicalByteCount: totalLogicalBytes
        )
    }
}
