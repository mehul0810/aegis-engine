import CryptoKit
import Darwin
import Foundation

/// Two checksummed generations in an existing, private directory owned exclusively
/// by one caller. Serialize access and run off the frame loop. No concurrent writers.
public struct CheckpointStore: Sendable {
    public enum Failure: Error { case invalid, unavailable, exhausted }
    /// The expected last-good generation, bytes or directory no longer match.
    public enum ReplacementFailure: Error, Equatable { case stale }

    /// Storage limits during publication, separate from generation exhaustion.
    public enum WriteLimit: Error, Equatable { case outOfSpace, fileTooLarge }
    public static let maximumPayload = 64 * 1024
    private static let header = 8
    private static let checksum = 32
    private let path: String
    private let directory: FileHandle
    fileprivate struct DirectoryIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }
    private let identity: DirectoryIdentity

    /// An exact last-good storage observation, obtained only from this API.
    /// It binds the generation and payload to the private directory identity.
    /// Reopen and reload after process restart; this is not a portable token.
    public struct Snapshot: Equatable, Sendable {
        public let generation: UInt64
        public let payload: Data
        fileprivate let directoryIdentity: DirectoryIdentity
    }

    private enum PriorExpectation {
        case unchecked
        case exact(Snapshot?)
    }

    /// Copies share one directory descriptor until the last store is released.
    public init(directory: URL) throws {
        let path = directory.path
        guard directory.isFileURL, !path.utf8.contains(0) else { throw Failure.unavailable }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw Failure.unavailable
        }
        identity = DirectoryIdentity(device: info.st_dev, inode: info.st_ino)
        self.path = path
        self.directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // A vanished slot must not look like a new game. Anchor every operation
    // to the descriptor even if the path changes after this identity check.
    private func checkDirectory() throws {
        var original = stat()
        var current = stat()
        guard fstat(directory.fileDescriptor, &original) == 0, lstat(path, &current) == 0,
              current.st_mode & S_IFMT == S_IFDIR,
              current.st_dev == original.st_dev, current.st_ino == original.st_ino
        else { throw Failure.unavailable }
    }

    private func file(_ index: Int) -> String { "checkpoint-\(index)" }

    private struct Record {
        let generation: UInt64
        let payload: Data
    }

    private func latest() throws -> Record? {
        defer { withExtendedLifetime(directory) {} }
        try checkDirectory()
        var best: Record?
        var found = false
        for index in 0...1 {
            let name = file(index)
            var info = stat()
            guard fstatat(directory.fileDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw Failure.unavailable
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.unavailable }
            found = true
            let limit = Self.maximumPayload + Self.header + Self.checksum
            guard info.st_size <= limit else { continue }
            let bytes: Data
            do {
                bytes = try BoundedAssetFile.read(maximumBytes: limit) {
                    openat(directory.fileDescriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                }
            } catch {
                throw Failure.unavailable
            }
            guard bytes.count > Self.header + Self.checksum else { continue }
            let body = bytes.dropLast(Self.checksum)
            guard SHA256.hash(data: body).elementsEqual(bytes.suffix(Self.checksum)) else { continue }
            let generation = body.prefix(Self.header).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard generation > 0, generation % 2 == UInt64(index) else { continue }
            if generation > (best?.generation ?? 0) {
                best = Record(generation: generation, payload: Data(body.dropFirst(Self.header)))
            }
        }
        try checkDirectory()
        if found && best == nil { throw Failure.invalid }
        return best
    }

    /// Nil only for a new directory. Schema decoding and migration belong to the caller.
    public func load() throws -> Data? { try latest()?.payload }

    /// Return the selected valid generation, or nil only for a new directory.
    /// A checksum-valid payload is not proof of schema validity.
    public func loadSnapshot() throws -> Snapshot? {
        try latest().map { snapshot($0) }
    }

    private func snapshot(_ record: Record) -> Snapshot {
        Snapshot(generation: record.generation, payload: record.payload, directoryIdentity: identity)
    }

    private func checkPrior(_ expectation: PriorExpectation, current: Record?) throws {
        guard case let .exact(expected) = expectation else { return }
        if let expected {
            guard expected.directoryIdentity == identity, let current,
                  expected.generation == current.generation, expected.payload == current.payload
            else { throw ReplacementFailure.stale }
        } else {
            guard current == nil else { throw ReplacementFailure.stale }
        }
    }

    /// Replace exactly the observed last-good generation. A nil expectation
    /// means the directory must still be empty. Separate old/new validators
    /// allow a caller-owned, versioned schema migration without weakening
    /// validation of either generation. Serialize all access as with save.
    @discardableResult
    public func replace(_ payload: Data, replacing expected: Snapshot?,
                        validatePrevious: (Data) throws -> Void,
                        validateReplacement: (Data) throws -> Void,
                        beforePublish: () throws -> Void = {}) throws -> Snapshot {
        let record = try publish(payload, expectation: .exact(expected),
                                 validatePrevious: validatePrevious, validateReplacement: validateReplacement,
                                 beforePublish: beforePublish, interruptWrite: nil)
        return snapshot(record)
    }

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
        _ = try publish(payload, expectation: .unchecked, validatePrevious: validate,
                        validateReplacement: validate, beforePublish: beforePublish,
                        interruptWrite: interruptWrite)
    }

    private func publish(_ payload: Data, expectation: PriorExpectation,
                         validatePrevious: (Data) throws -> Void,
                         validateReplacement: (Data) throws -> Void,
                         beforePublish: () throws -> Void,
                         interruptWrite: ((FileHandle, Data) throws -> Never)?) throws -> Record {
        guard (1...Self.maximumPayload).contains(payload.count) else { throw Failure.invalid }
        try validateReplacement(payload)
        let previous = try latest()
        try checkPrior(expectation, current: previous)
        if let previous { try validatePrevious(previous.payload) }
        guard previous?.generation != UInt64.max else { throw Failure.exhausted }
        let next = (previous?.generation ?? 0) + 1
        // Prepare the bounded receipt before publication. Do not allocate a
        // detachable snapshot after the committed rename has succeeded.
        let acknowledged: Data
        if case .exact = expectation { acknowledged = payload.withUnsafeBytes { Data($0) } }
        else { acknowledged = payload }
        var data = withUnsafeBytes(of: next.bigEndian) { Data($0) }
        data.append(payload)
        data.append(contentsOf: SHA256.hash(data: data))
        defer { withExtendedLifetime(directory) {} }
        try checkDirectory()
        let root = directory.fileDescriptor
        let staging = "checkpoint.pending"
        // A process may have exited between sync and rename. Only this reserved
        // staging name is disposable, never either committed generation.
        if unlinkat(root, staging, 0) != 0 && errno != ENOENT { throw Self.publicationError(errno) }
        let fd = openat(root, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.publicationError(errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer { if !published { _ = unlinkat(root, staging, 0) } }
        do {
            if let interruptWrite { try interruptWrite(handle, data) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            throw Self.publicationError(error)
        }
        try beforePublish()
        // Guard a changed last-good generation after the caller's
        // cancellation/checkpoint boundary, before overwriting a slot.
        // This is not an inter-process lock; exclusive serialized ownership
        // remains mandatory through the subsequent atomic rename.
        if case .exact = expectation { try checkPrior(expectation, current: latest()) }
        try checkDirectory()
        guard renameat(root, staging, root, file(Int(next % 2))) == 0 else {
            throw Self.publicationError(errno)
        }
        published = true
        return Record(generation: next, payload: acknowledged)
    }
}
