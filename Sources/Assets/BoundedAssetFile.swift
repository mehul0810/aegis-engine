import Darwin
import Foundation

/// Bounded input from a caller-selected regular file.
package enum BoundedAssetFile {
    enum Rejection: Error, Equatable { case invalidFile, invalidLimit, tooLarge, unexpectedSize }

    package static func read(_ url: URL, maximumBytes: Int, exactBytes: Int? = nil) throws -> Data {
        try read(maximumBytes: maximumBytes, exactBytes: exactBytes) {
            guard url.isFileURL, !url.path.utf8.contains(0) else { throw Rejection.invalidFile }
            return open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
    }

    /// Takes ownership of the descriptor only after validating the byte limits.
    static func read(maximumBytes: Int, exactBytes: Int? = nil, opening: () throws -> Int32) throws -> Data {
        guard maximumBytes >= 0, maximumBytes < Int.max,
              exactBytes.map({ $0 >= 0 && $0 <= maximumBytes }) ?? true else {
            throw Rejection.invalidLimit
        }
        let descriptor = try opening()
        guard descriptor >= 0 else { throw Rejection.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        else { throw Rejection.invalidFile }
        if let exactBytes, metadata.st_size != exactBytes { throw Rejection.unexpectedSize }
        guard metadata.st_size <= maximumBytes else { throw Rejection.tooLarge }
        var data = Data()
        let readLimit = maximumBytes + 1
        while data.count < readLimit {
            let readSize = min(64 * 1024, readLimit - data.count)
            guard let part = try handle.read(upToCount: readSize), !part.isEmpty else { break }
            data.append(part)
        }
        guard data.count <= maximumBytes else { throw Rejection.tooLarge }
        if let exactBytes, data.count != exactBytes { throw Rejection.unexpectedSize }
        return data
    }
}
