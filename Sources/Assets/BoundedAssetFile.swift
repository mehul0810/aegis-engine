import Darwin
import Foundation

/// Bounded input from a caller-selected regular file.
enum BoundedAssetFile {
    enum Rejection: Error { case invalidFile, tooLarge, unexpectedSize }

    static func read(_ url: URL, maximumBytes: Int, exactBytes: Int? = nil) throws -> Data {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw Rejection.invalidFile }
        let descriptor = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { throw Rejection.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        else { throw Rejection.invalidFile }
        if let exactBytes, metadata.st_size != exactBytes { throw Rejection.unexpectedSize }
        guard metadata.st_size <= maximumBytes else { throw Rejection.tooLarge }
        var data = Data()
        while data.count <= maximumBytes {
            let readSize = min(64 * 1024, maximumBytes + 1 - data.count)
            guard let part = try handle.read(upToCount: readSize), !part.isEmpty else { break }
            data.append(part)
        }
        guard data.count <= maximumBytes else { throw Rejection.tooLarge }
        if let exactBytes, data.count != exactBytes { throw Rejection.unexpectedSize }
        return data
    }
}
