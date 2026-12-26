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
    fileprivate let payloadDigest: Data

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
        payloadDigest = Data(SHA256.hash(data: payload))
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


/// Authenticated, fixed-size selection payload for the existing CheckpointStore.
/// The caller owns a private 256-bit-or-stronger key and a trusted anti-rollback
/// floor outside the checkpoint directory. A checksum-valid old checkpoint is
/// not sufficient to authorize a downgrade.
public struct ContentSelectionReceipt: Equatable, Sendable {
    public enum Failure: Error, Equatable {
        case invalidKey, malformed, authenticationFailed, wrongSelection, revisionRollback
    }

    public static let byteCount = 128
    public let domain: UInt64
    public let activeRevision: UInt64
    public let highestAcceptedRevision: UInt64
    private let signer: Data
    private let manifestDigest: Data

    public init(selection: LocalContentUpdate) {
        let manifest = selection.active.manifest
        domain = manifest.domain
        activeRevision = manifest.revision
        highestAcceptedRevision = selection.highestAcceptedRevision
        signer = manifest.signer
        manifestDigest = manifest.payloadDigest
    }

    /// The HMAC covers magic, domain, both revisions, signer and exact signed
    /// manifest bytes' digest, rather than trusting a matching revision alone.
    public func encoded(using key: SymmetricKey) throws -> Data {
        guard key.bitCount >= 256 else { throw Failure.invalidKey }
        var body = Data("AEGSEL01".utf8)
        for value in [domain, activeRevision, highestAcceptedRevision] {
            withUnsafeBytes(of: value.bigEndian) { body.append(contentsOf: $0) }
        }
        body.append(signer)
        body.append(manifestDigest)
        let tag = HMAC<SHA256>.authenticationCode(for: body, using: key)
        body.append(contentsOf: tag)
        return body
    }

    public init(authenticating payload: Data, using key: SymmetricKey) throws {
        guard key.bitCount >= 256 else { throw Failure.invalidKey }
        guard payload.count == Self.byteCount else { throw Failure.malformed }
        // Convert to zero-based storage before accessing fixed offsets.
        let bytes = Array(payload)
        let body = Data(bytes.prefix(96))
        guard HMAC<SHA256>.isValidAuthenticationCode(Data(bytes.suffix(32)),
                                                     authenticating: body, using: key)
        else { throw Failure.authenticationFailed }
        guard bytes.prefix(8).elementsEqual("AEGSEL01".utf8) else { throw Failure.malformed }
        func value(_ offset: Int) -> UInt64 {
            bytes[offset..<offset + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        domain = value(8)
        activeRevision = value(16)
        highestAcceptedRevision = value(24)
        signer = Data(bytes[32..<64])
        manifestDigest = Data(bytes[64..<96])
        guard activeRevision > 0, highestAcceptedRevision >= activeRevision else {
            throw Failure.malformed
        }
    }

    /// Restore only the exact previously selected, independently verified
    /// generation. A game must supply the independently trusted revision floor
    /// and must not infer it from potentially rolled-back local checkpoint bytes.
    public func restore(active: PreparedContentGeneration, saveSchema: UInt16,
                        minimumTrustedRevision: UInt64) throws -> LocalContentUpdate {
        let manifest = active.manifest
        guard domain == manifest.domain, activeRevision == manifest.revision,
              signer == manifest.signer, manifestDigest == manifest.payloadDigest else {
            throw Failure.wrongSelection
        }
        guard highestAcceptedRevision >= minimumTrustedRevision else { throw Failure.revisionRollback }
        return try LocalContentUpdate(active: active, saveSchema: saveSchema,
                                      highestAcceptedRevision: highestAcceptedRevision)
    }
}

extension LocalContentUpdate {
    /// Use one serialized owner and a dedicated CheckpointStore directory.
    /// Persist a prepared selection before replacing the in-memory owner.
    /// Recover from a process death between publication and assignment using
    /// ContentSelectionReceipt.restore, not the former in-memory generation.
    @discardableResult
    public mutating func activatePersistingSelection(saveSchema: UInt16, store: CheckpointStore,
        replacing expected: CheckpointStore.Snapshot, key: SymmetricKey,
        beforePublish: () throws -> Void = {}) throws -> CheckpointStore.Snapshot {
        var next = self
        try next.activate(saveSchema: saveSchema)
        let committed = try persist(next, in: store, replacing: expected, key: key,
                                    beforePublish: beforePublish)
        self = next
        return committed
    }

    @discardableResult
    public mutating func rollbackPersistingSelection(saveSchema: UInt16, store: CheckpointStore,
        replacing expected: CheckpointStore.Snapshot, key: SymmetricKey,
        beforePublish: () throws -> Void = {}) throws -> CheckpointStore.Snapshot {
        var next = self
        try next.rollback(saveSchema: saveSchema)
        let committed = try persist(next, in: store, replacing: expected, key: key,
                                    beforePublish: beforePublish)
        self = next
        return committed
    }

    private func persist(_ next: Self, in store: CheckpointStore,
        replacing expected: CheckpointStore.Snapshot, key: SymmetricKey,
        beforePublish: () throws -> Void) throws -> CheckpointStore.Snapshot {
        let prior = ContentSelectionReceipt(selection: self)
        let replacement = ContentSelectionReceipt(selection: next)
        return try store.replace(replacement.encoded(using: key), replacing: expected,
            validatePrevious: { payload in
                guard try ContentSelectionReceipt(authenticating: payload, using: key) == prior else {
                    throw ContentSelectionReceipt.Failure.wrongSelection
                }
            }, validateReplacement: { payload in
                guard try ContentSelectionReceipt(authenticating: payload, using: key) == replacement else {
                    throw ContentSelectionReceipt.Failure.wrongSelection
                }
            }, beforePublish: beforePublish)
    }
}
