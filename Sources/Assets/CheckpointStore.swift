import CryptoKit
import Darwin
import Foundation

/// Two checksummed generations in an existing, private directory owned exclusively
/// by one caller. Serialize access and run off the frame loop. No concurrent writers.
public struct CheckpointStore: Sendable {
    public enum Failure: Error { case invalid, unavailable, exhausted }
    /// Storage limits during publication, separate from generation exhaustion.
    public enum WriteLimit: Error, Equatable { case outOfSpace, fileTooLarge }
    public static let maximumPayload = 64 * 1024
    private static let header = 8
    private static let checksum = 32
    private let directory: URL

    public init(directory: URL) throws {
        guard directory.isFileURL, !directory.path.utf8.contains(0),
              try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
              try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
        else { throw Failure.unavailable }
        self.directory = directory
    }

    private func file(_ index: Int) -> URL { directory.appendingPathComponent("checkpoint-\(index)") }

    private struct Record {
        let generation: UInt64
        let payload: Data
    }

    private func latest() throws -> Record? {
        var best: Record?
        var found = false
        for index in 0...1 {
            let url = file(index)
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw Failure.unavailable
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.unavailable }
            found = true
            let limit = Self.maximumPayload + Self.header + Self.checksum
            guard info.st_size <= limit else { continue }
            let bytes = try BoundedAssetFile.read(url, maximumBytes: limit)
            guard bytes.count > Self.header + Self.checksum else { continue }
            let body = bytes.dropLast(Self.checksum)
            guard SHA256.hash(data: body).elementsEqual(bytes.suffix(Self.checksum)) else { continue }
            let generation = body.prefix(Self.header).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard generation > 0, generation % 2 == UInt64(index) else { continue }
            if generation > (best?.generation ?? 0) {
                best = Record(generation: generation, payload: Data(body.dropFirst(Self.header)))
            }
        }
        if found && best == nil { throw Failure.invalid }
        return best
    }

    /// Nil only for a new directory. Schema decoding and migration belong to the caller.
    public func load() throws -> Data? { try latest()?.payload }

    /// Validate the previous payload with the caller's schema before replacing any slot.
    /// The cancellation check runs after synchronization, before atomic publication.
    public func save(_ payload: Data, validate: (Data) throws -> Void,
                     beforePublish: () throws -> Void = {}) throws {
        try save(payload, validate: validate, beforePublish: beforePublish, interruptWrite: nil)
    }

    private static func publicationError(_ code: Int32) -> Error {
        switch code {
        case ENOSPC, EDQUOT: return WriteLimit.outOfSpace
        case EFBIG: return WriteLimit.fileTooLarge
        default: return Failure.unavailable
        }
    }

    // FileHandle may wrap the POSIX cause. Do not retain userInfo, URLs or
    // driver messages in the error returned to a game.
    private static func publicationError(_ error: Error) -> Error {
        let outer = error as NSError
        let cause = (outer.userInfo[NSUnderlyingErrorKey] as? NSError) ?? outer
        if cause.domain == NSPOSIXErrorDomain, let code = Int32(exactly: cause.code),
           let limit = publicationError(code) as? WriteLimit { return limit }
        if outer.domain == NSCocoaErrorDomain && outer.code == CocoaError.fileWriteOutOfSpace.rawValue {
            return WriteLimit.outOfSpace
        }
        return Failure.unavailable
    }

    // A package test can fail after a prefix write. It cannot supply an
    // alternative successful writer or authorize publication of the prefix.
    package func save(_ payload: Data, validate: (Data) throws -> Void,
                      beforePublish: () throws -> Void,
                      interruptWrite: ((FileHandle, Data) throws -> Never)?) throws {
        guard (1...Self.maximumPayload).contains(payload.count) else { throw Failure.invalid }
        try validate(payload)
        let previous = try latest()
        if let previous { try validate(previous.payload) }
        guard previous?.generation != UInt64.max else { throw Failure.exhausted }
        let next = (previous?.generation ?? 0) + 1
        var data = withUnsafeBytes(of: next.bigEndian) { Data($0) }
        data.append(payload)
        data.append(contentsOf: SHA256.hash(data: data))
        let staging = directory.appendingPathComponent("checkpoint.pending")
        // A process may have exited between sync and rename. Only this reserved
        // staging name is disposable, never either committed generation.
        if unlink(staging.path) != 0 && errno != ENOENT { throw Self.publicationError(errno) }
        let fd = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.publicationError(errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer { if !published { _ = unlink(staging.path) } }
        do {
            if let interruptWrite { try interruptWrite(handle, data) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            throw Self.publicationError(error)
        }
        try beforePublish()
        guard rename(staging.path, file(Int(next % 2)).path) == 0 else { throw Self.publicationError(errno) }
        published = true
    }
}
