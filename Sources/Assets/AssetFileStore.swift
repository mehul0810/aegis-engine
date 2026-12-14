import AegisCore
import CryptoKit
import Compression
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
        case invalidManifest, invalidRoot, unknownAsset, inaccessible, sizeMismatch, integrityMismatch, invalidCompression, deadlineExceeded
    }

    public enum Encoding: Sendable {
        case raw
        case lzfse(storedSHA256: SHA256.Digest)
    }

    /// Offsets and lengths come from the caller-authenticated package index.
    public struct ArchiveRange: Sendable {
        public let offset: Int64
        public let storedByteCount: Int
        public let archiveByteCount: Int64
        public let encoding: Encoding

        public init(offset: Int64, storedByteCount: Int, archiveByteCount: Int64,
                    encoding: Encoding = .raw) {
            self.offset = offset
            self.storedByteCount = storedByteCount
            self.archiveByteCount = archiveByteCount
            self.encoding = encoding
        }
    }

    public struct Entry: Sendable {
        public let identifier: UInt64
        public let relativePath: String
        public let byteCount: Int
        /// Lowercase SHA-256 hex of the exact cooked bytes.
        public let sha256: String
        public let archiveRange: ArchiveRange?

        public init(identifier: UInt64, relativePath: String, byteCount: Int, sha256: String,
                    archiveRange: ArchiveRange? = nil) {
            self.identifier = identifier
            self.relativePath = relativePath
            self.byteCount = byteCount
            self.sha256 = sha256
            self.archiveRange = archiveRange
        }
    }

    private struct IndexedEntry: Sendable {
        let components: [String]
        let size: Int
        let digest: String
        let range: ArchiveRange?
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
            guard path.utf8.prefix(Self.maximumPathBytes + 1).count <= Self.maximumPathBytes else {
                throw Failure.invalidManifest
            }
            let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !path.utf8.contains(0),
                  !path.hasPrefix("/"), (1...32).contains(components.count),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }),
                  (0...Self.maximumAssetBytes).contains(entry.byteCount),
                  entry.sha256.utf8.count == 64,
                  entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  indexed[entry.identifier] == nil else { throw Failure.invalidManifest }
            if let range = entry.archiveRange {
                guard range.offset >= 0, range.archiveByteCount >= 0,
                      (0...Self.maximumAssetBytes).contains(range.storedByteCount),
                      range.offset <= range.archiveByteCount,
                      Int64(range.storedByteCount) <= range.archiveByteCount - range.offset else {
                    throw Failure.invalidManifest
                }
                switch range.encoding {
                case .raw:
                    guard range.storedByteCount == entry.byteCount else { throw Failure.invalidManifest }
                case .lzfse:
                    guard range.storedByteCount > 0 else { throw Failure.invalidManifest }
                }
            }
            indexed[entry.identifier] = IndexedEntry(components: components, size: entry.byteCount,
                                                     digest: entry.sha256, range: entry.archiveRange)
        }
        let descriptor = root.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw Failure.invalidRoot }
        self.root = descriptor
        self.entries = indexed
        self.jobs = jobs
    }

    deinit { close(root) }

    /// The job system bounds queued and executing work. QoS prioritizes dispatch
    /// only when the supplied scheduler enables prioritizesQoS.
    /// Cancellation and deadline are checked at dispatch and between 64 KiB
    /// reads and decode steps. A synchronous OS read cannot be interrupted.
    public func read(_ identifier: UInt64, qos: EngineJobQoS = .utility,
                     deadline: ContinuousClock.Instant? = nil) async throws -> Data {
        try Task.checkCancellation()
        try Self.checkDeadline(deadline)
        guard let entry = entries[identifier] else { throw Failure.unknownAsset }
        let job = try jobs.submit(qos: qos, estimatedMemoryBytes: entry.size + 2 * Self.chunkSize) { [self] in
            try read(entry, deadline: deadline)
        }
        // At most one timer per admitted timed job. Expiry removes queued work
        // even when every worker is blocked on a different operation.
        let timer = deadline.map { limit in
            Task {
                do { try await Task.sleep(until: limit, clock: .continuous) }
                catch { return }
                job.cancel()
            }
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            let data: Data
            do { data = try await job.value() }
            catch {
                try Task.checkCancellation()
                try Self.checkDeadline(deadline)
                throw error
            }
            try Task.checkCancellation()
            try Self.checkDeadline(deadline)
            return data
        } onCancel: {
            job.cancel()
        }
    }

    private static func checkDeadline(_ deadline: ContinuousClock.Instant?) throws {
        if let deadline, ContinuousClock.now >= deadline { throw Failure.deadlineExceeded }
    }

    private func read(_ entry: IndexedEntry, deadline: ContinuousClock.Instant?) throws -> Data {
        try Task.checkCancellation()
        try Self.checkDeadline(deadline)
        var current = fcntl(root, F_DUPFD_CLOEXEC, 0)
        guard current >= 0 else { throw Failure.inaccessible }
        defer { close(current) }
        for component in entry.components.dropLast() {
            try Task.checkCancellation()
            try Self.checkDeadline(deadline)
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
        let range = entry.range
        let offset = range?.offset ?? 0
        let storedSize = range?.storedByteCount ?? entry.size
        guard info.st_size == (range?.archiveByteCount ?? Int64(entry.size)) else { throw Failure.sizeMismatch }

        var data = Data()
        data.reserveCapacity(entry.size)
        var input = [UInt8](repeating: 0, count: Self.chunkSize)
        var output = [UInt8](repeating: 0, count: Self.chunkSize)
        var storedHash = SHA256()
        var hash = SHA256()
        var consumed = 0
        // The SDK imports both buffer pointers as nonoptional even before initialization.
        let empty = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { empty.deallocate() }
        var stream = compression_stream(dst_ptr: empty, dst_size: 0,
                                        src_ptr: UnsafePointer(empty), src_size: 0, state: nil)
        let compressed: Bool
        if let range, case .lzfse = range.encoding { compressed = true } else { compressed = false }
        if compressed && compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) != COMPRESSION_STATUS_OK {
            throw Failure.invalidCompression
        }
        defer { if compressed { compression_stream_destroy(&stream) } }
        var ended = false
        while consumed < storedSize {
            try Task.checkCancellation()
            try Self.checkDeadline(deadline)
            let requested = min(Self.chunkSize, storedSize - consumed)
            let count = input.withUnsafeMutableBytes {
                pread(file, $0.baseAddress!, requested, off_t(offset + Int64(consumed)))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.inaccessible
            }
            guard count > 0 else { throw Failure.sizeMismatch }
            consumed += count
            if !compressed {
                data.append(contentsOf: input.prefix(count))
                hash.update(data: input.prefix(count))
                continue
            }
            storedHash.update(data: input.prefix(count))
            try input.withUnsafeBufferPointer { src in
                stream.src_ptr = src.baseAddress!
                stream.src_size = count
                var moreOutput = false
                repeat {
                    try Task.checkCancellation()
                    try Self.checkDeadline(deadline)
                    let before = stream.src_size
                    let available = min(Self.chunkSize, entry.size - data.count + 1)
                    let result = output.withUnsafeMutableBufferPointer { dst -> (compression_status, Int) in
                        stream.dst_ptr = dst.baseAddress!
                        stream.dst_size = available
                        let flags = consumed == storedSize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                        let status = compression_stream_process(&stream, flags)
                        return (status, available - stream.dst_size)
                    }
                    guard result.1 <= entry.size - data.count else { throw Failure.sizeMismatch }
                    data.append(contentsOf: output.prefix(result.1))
                    hash.update(data: output.prefix(result.1))
                    if result.0 == COMPRESSION_STATUS_END {
                        guard stream.src_size == 0, consumed == storedSize else { throw Failure.invalidCompression }
                        ended = true
                        break
                    }
                    guard result.0 == COMPRESSION_STATUS_OK,
                          before != stream.src_size || result.1 > 0 else { throw Failure.invalidCompression }
                    moreOutput = result.1 == available
                } while stream.src_size > 0 || moreOutput
            }
            if ended { break }
        }
        guard !compressed || ended else { throw Failure.invalidCompression }
        if let range, case .lzfse(let expected) = range.encoding,
           storedHash.finalize() != expected { throw Failure.integrityMismatch }
        guard data.count == entry.size else { throw Failure.sizeMismatch }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == entry.digest else { throw Failure.integrityMismatch }
        try Task.checkCancellation()
        try Self.checkDeadline(deadline)
        return data
    }
}
