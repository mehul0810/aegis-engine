import AegisCore
import CryptoKit
import Foundation

/// Authentication of a complete, immutable consumer asset index. The game
/// supplies its existing trusted Ed25519 public key and content domain.
/// This path neither signs nor downloads content.
public struct VerifiedContentManifest: Sendable {
    public enum Failure: Error, Equatable {
        case invalidBudget, invalidSignature, invalidManifest, wrongDomain
    }

    public static let maximumManifestBytes = 40 + AssetFileStore.maximumEntries *
        (8 + 4 + 2 + AssetFileStore.maximumPathBytes + 32)

    public let domain: UInt64
    public let baseRevision: UInt64
    public let revision: UInt64
    public let supportedSaveSchemas: ClosedRange<UInt16>
    public let entries: [AssetFileStore.Entry]
    public let totalAssetBytes: Int
    fileprivate let signer: Data

    /// Signed binary version 1, specified in Documentation/development/local-content-update.md.
    /// Check the complete byte count before signature verification or entry decoding.
    public init(payload: Data, signature: Data, trustedPublicKey: Data,
                expectedDomain: UInt64, maximumTotalAssetBytes: Int) throws {
        guard (0...AssetFileStore.maximumEntries * AssetFileStore.maximumAssetBytes)
            .contains(maximumTotalAssetBytes) else { throw Failure.invalidBudget }
        guard (40...Self.maximumManifestBytes).contains(payload.count),
              signature.count == 64, trustedPublicKey.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: trustedPublicKey),
              key.isValidSignature(signature, for: payload) else { throw Failure.invalidSignature }

        var cursor = Cursor(bytes: Array(payload))
        guard cursor.take(8) == Array("AEGCUPD1".utf8),
              cursor.integer(2) == 1,
              let domain = cursor.integer(8),
              let base = cursor.integer(8), let revision = cursor.integer(8),
              revision > base,
              let firstSave = cursor.integer(2), let lastSave = cursor.integer(2),
              firstSave <= lastSave,
              let count = cursor.integer(2), count > 0,
              count <= UInt64(AssetFileStore.maximumEntries) else { throw Failure.invalidManifest }
        guard domain == expectedDomain else { throw Failure.wrongDomain }

        var index = [AssetFileStore.Entry]()
        index.reserveCapacity(Int(count))
        var visitedPaths = Set<String>()
        var lastID: UInt64?
        var total = 0
        for _ in 0..<Int(count) {
            guard let id = cursor.integer(8), lastID.map({ id > $0 }) ?? true,
                  let size = cursor.integer(4), size <= UInt64(AssetFileStore.maximumAssetBytes),
                  Int(size) <= maximumTotalAssetBytes - total,
                  let length = cursor.integer(2), length > 0,
                  length <= UInt64(AssetFileStore.maximumPathBytes),
                  let pathBytes = cursor.take(Int(length)), let digest = cursor.take(32),
                  Self.validPath(pathBytes) else { throw Failure.invalidManifest }
            let path = String(decoding: pathBytes, as: UTF8.self)
            guard visitedPaths.insert(path).inserted else { throw Failure.invalidManifest }
            index.append(.init(identifier: id, relativePath: path, byteCount: Int(size),
                sha256: digest.map { String(format: "%02x", $0) }.joined()))
            total += Int(size)
            lastID = id
        }
        guard cursor.finished else { throw Failure.invalidManifest }
        self.domain = domain
        baseRevision = base
        self.revision = revision
        supportedSaveSchemas = UInt16(firstSave)...UInt16(lastSave)
        entries = index
        totalAssetBytes = total
        signer = Data(SHA256.hash(data: trustedPublicKey))
    }

    private static func validPath(_ bytes: [UInt8]) -> Bool {
        // Canonical lowercase ASCII avoids case/normalization aliases on a
        // consumer's filesystem; no traversal, implicit URL or archive paths.
        guard bytes.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) ||
                               [UInt8(47), 45, 46, 95].contains($0) }) else { return false }
        let components = String(decoding: bytes, as: UTF8.self)
            .split(separator: "/", omittingEmptySubsequences: false)
        return (1...32).contains(components.count) && components.allSatisfy {
            $0.utf8.count <= 255 && !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    private struct Cursor {
        let bytes: [UInt8]
        var offset = 0
        var finished: Bool { offset == bytes.count }

        mutating func take(_ count: Int) -> [UInt8]? {
            guard count >= 0, count <= bytes.count - offset else { return nil }
            defer { offset += count }
            return Array(bytes[offset..<offset + count])
        }

        mutating func integer(_ count: Int) -> UInt64? {
            guard let part = take(count) else { return nil }
            return part.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
    }
}

/// Holds an existing descriptor-rooted AssetFileStore for an authenticated
/// generation whose complete index was checked against its local prepared files.
/// The caller retains the immutable directory until all readers retire.
public struct PreparedContentGeneration: Sendable {
    public let manifest: VerifiedContentManifest
    public let store: AssetFileStore

    private init(manifest: VerifiedContentManifest, store: AssetFileStore) {
        self.manifest = manifest
        self.store = store
    }

    /// Check one bounded asset at a time using the existing scheduler, hash
    /// validation and no-symlink path reader. An interrupted or corrupt stage
    /// never produces a prepared generation. Reads continue to verify content
    /// after preparation; callers must still keep generation roots immutable.
    public static func verify(manifest: VerifiedContentManifest, root: URL,
                              jobs: EngineJobSystem,
                              deadline: ContinuousClock.Instant? = nil) async throws -> Self {
        try Task.checkCancellation()
        let store = try AssetFileStore(root: root, entries: manifest.entries, jobs: jobs)
        for entry in manifest.entries {
            try Task.checkCancellation()
            _ = try await store.read(entry.identifier, deadline: deadline)
        }
        try Task.checkCancellation()
        return Self(manifest: manifest, store: store)
    }
}

/// Single-owner in-memory activation at an idle generation boundary. The
/// owner separately coordinates live readers, persistent selection metadata
/// and save transactions. No files are renamed, overwritten or removed here.
public struct LocalContentUpdate: Sendable {
    public enum Failure: Error, Equatable {
        case wrongSignerOrDomain, incompatibleSave, staleRevision, stagingOccupied, noStage, noRollback
    }

    public private(set) var active: PreparedContentGeneration
    public private(set) var highestAcceptedRevision: UInt64
    public private(set) var staged: PreparedContentGeneration?
    public private(set) var rollbackGeneration: PreparedContentGeneration?

    /// Supply the durable high-water revision from the game's existing trusted
    /// selection record, including an explicitly approved earlier rollback.
    public init(active: PreparedContentGeneration, saveSchema: UInt16,
                highestAcceptedRevision: UInt64) throws {
        guard active.manifest.supportedSaveSchemas.contains(saveSchema) else { throw Failure.incompatibleSave }
        guard highestAcceptedRevision >= active.manifest.revision else { throw Failure.staleRevision }
        self.active = active
        self.highestAcceptedRevision = highestAcceptedRevision
    }

    public mutating func stage(_ generation: PreparedContentGeneration, saveSchema: UInt16) throws {
        guard staged == nil else { throw Failure.stagingOccupied }
        let next = generation.manifest
        guard next.domain == active.manifest.domain, next.signer == active.manifest.signer else {
            throw Failure.wrongSignerOrDomain
        }
        guard next.baseRevision == active.manifest.revision, next.revision > highestAcceptedRevision else {
            throw Failure.staleRevision
        }
        guard next.supportedSaveSchemas.contains(saveSchema) else { throw Failure.incompatibleSave }
        staged = generation
    }

    /// A staging refusal preserves current live generation and its rollback.
    /// Recheck save compatibility at commit, because it may have changed.
    public mutating func activate(saveSchema: UInt16) throws {
        guard let next = staged else { throw Failure.noStage }
        guard next.manifest.supportedSaveSchemas.contains(saveSchema) else { throw Failure.incompatibleSave }
        rollbackGeneration = active
        active = next
        highestAcceptedRevision = next.manifest.revision
        staged = nil
    }

    /// Stop using the candidate without touching any directory on disk.
    public mutating func abandonStage() { staged = nil }

    /// The owner explicitly decides rollback. It must remain compatible with
    /// the current save schema. Preserve the highest accepted revision so an
    /// old signed offer cannot be replayed as a forward update.
    public mutating func rollback(saveSchema: UInt16) throws {
        guard staged == nil else { throw Failure.stagingOccupied }
        guard let prior = rollbackGeneration else { throw Failure.noRollback }
        guard prior.manifest.supportedSaveSchemas.contains(saveSchema) else { throw Failure.incompatibleSave }
        active = prior
        rollbackGeneration = nil
    }
}
