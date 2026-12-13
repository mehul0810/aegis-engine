import AegisCore
import CryptoKit
import Darwin
import Foundation

/// A game-owned, immutable package index and descriptor-rooted file reader.
/// Calls may be concurrent. Returned data belongs to the caller and is no longer
/// charged to the scheduler after completion.
public final class AssetFileStore: @unchecked Sendable {
    public static let maximumEntries = 1_024
    public static let maximumAssetBytes = 16 * 1_024 * 1_024
    public static let maximumPathBytes = 1_024
    private static let chunkSize = 64 * 1_024

    public enum Failure: Error, Equatable, Sendable {
        case invalidManifest, invalidRoot, unknownAsset, inaccessible, sizeMismatch, integrityMismatch
    }

    public struct Entry: Sendable {
        public let identifier: UInt64
        public let relativePath: String
        public let byteCount: Int
        /// Lowercase SHA-256 hex of the exact cooked bytes.
        public let sha256: String

        public init(identifier: UInt64, relativePath: String, byteCount: Int, sha256: String) {
            self.identifier = identifier
            self.relativePath = relativePath
            self.byteCount = byteCount
            self.sha256 = sha256
        }
    }

    private struct IndexedEntry: Sendable {
        let components: [String]
        let size: Int
        let digest: String
    }
    private let root: Int32
    private let entries: [UInt64: IndexedEntry]
    private let jobs: EngineJobSystem

    /// The root is a caller-authorized local directory. Intermediate components
    /// and the final file are opened relative to its descriptor without following
    /// symlinks. The caller owns the index and must authenticate its hashes.
    public init(root: URL, entries: [Entry], jobs: EngineJobSystem) throws {
        guard root.isFileURL, !root.path.utf8.contains(0),
              entries.count <= Self.maximumEntries else { throw Failure.invalidManifest }
        var indexed: [UInt64: IndexedEntry] = [:]
        for entry in entries {
            let path = entry.relativePath
            let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard path.utf8.count <= Self.maximumPathBytes, !path.utf8.contains(0),
                  !path.hasPrefix("/"), (1...32).contains(components.count),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }),
                  (0...Self.maximumAssetBytes).contains(entry.byteCount),
                  entry.sha256.utf8.count == 64,
                  entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  indexed[entry.identifier] == nil else { throw Failure.invalidManifest }
            indexed[entry.identifier] = IndexedEntry(components: components, size: entry.byteCount, digest: entry.sha256)
        }
        let descriptor = root.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw Failure.invalidRoot }
        self.root = descriptor
        self.entries = indexed
        self.jobs = jobs
    }

    deinit { close(root) }

    /// The job system bounds queued and executing work. QoS is an execution
    /// hint and does not prioritize admission over earlier requests.
    /// Cancellation removes queued work and is checked between 64 KiB reads.
    /// A synchronous filesystem read in progress cannot be interrupted.
    public func read(_ identifier: UInt64, qos: EngineJobQoS = .utility) async throws -> Data {
        try Task.checkCancellation()
        guard let entry = entries[identifier] else { throw Failure.unknownAsset }
        let job = try jobs.submit(qos: qos, estimatedMemoryBytes: entry.size + Self.chunkSize) { [self] in
            try read(entry)
        }
        return try await withTaskCancellationHandler {
            let data = try await job.value()
            try Task.checkCancellation()
            return data
        } onCancel: {
            job.cancel()
        }
    }

    private func read(_ entry: IndexedEntry) throws -> Data {
        var current = fcntl(root, F_DUPFD_CLOEXEC, 0)
        guard current >= 0 else { throw Failure.inaccessible }
        defer { close(current) }
        for component in entry.components.dropLast() {
            try Task.checkCancellation()
            let next = component.withCString {
                openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else { throw Failure.inaccessible }
            close(current)
            current = next
        }
        let file = entry.components.last!.withCString {
            openat(current, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard file >= 0 else { throw Failure.inaccessible }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw Failure.inaccessible
        }
        guard info.st_size == entry.size else { throw Failure.sizeMismatch }
        var data = Data()
        data.reserveCapacity(entry.size)
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            let remaining = entry.size - data.count
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(file, $0.baseAddress!, min(Self.chunkSize, remaining + 1))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.inaccessible
            }
            if count == 0 { break }
            guard count <= remaining else { throw Failure.sizeMismatch }
            data.append(contentsOf: buffer.prefix(count))
            hash.update(data: buffer.prefix(count))
        }
        guard data.count == entry.size else { throw Failure.sizeMismatch }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == entry.digest else { throw Failure.integrityMismatch }
        try Task.checkCancellation()
        return data
    }
}
