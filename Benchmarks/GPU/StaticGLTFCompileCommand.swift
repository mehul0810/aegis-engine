import AegisAssets
import Darwin
import Foundation

enum StaticGLTFCompileCommand {
    // Writers preserve older versions when newer material fields are absent.
    // Both binary containers store the little-endian version after an eight-byte signature.
    private static func outputFormat(_ data: Data) throws -> String {
        for (signature, label) in [("AEGISMSH", "AEGIS mesh"), ("AEGMSHBN", "legacy binary")]
            where data.starts(with: signature.utf8) {
            guard data.count >= 10 else { throw FileError.output }
            let raw = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self) }
            return "\(label) v\(UInt16(littleEndian: raw))"
        }
        struct Header: Decodable { let version: Int }
        let header = try JSONDecoder().decode(Header.self, from: data)
        return "V\(header.version) JSON"
    }

    static func compileMask(sourcePath: String, destinationPath: String) throws {
        let output = try GLTFStaticMeshCompiler.compileMask(readBounded(path: sourcePath))
        let mask = try StaticMaskPack.decode(output)
        try writeNewFile(path: destinationPath, data: output)
        print("Compiled AEGISMK1 cutout with \(mask.mesh.indices.count / 3) triangles and \(output.count) bytes.")
    }

    static func convertJSONPack(sourcePath: String, destinationPath: String) throws {
        let input = try readBounded(path: sourcePath)
        let mesh = try StaticMeshPack.decode(input)
        let output = try StaticMeshBinaryPack.encode(mesh)
        let format = try outputFormat(output)
        try writeNewFile(path: destinationPath, data: output)
        print("Converted static mesh JSON: \(mesh.vertices.count) vertices, \(mesh.indices.count / 3) triangles, " +
              "\(mesh.materials.count) materials, \(mesh.submeshes.count) submeshes, " +
              "\(input.count) input bytes → \(output.count) \(format) bytes.")
    }

    static func run(sourcePath: String, destinationPath: String,
                    isGLB: Bool = false, binary: Bool = false, binaryOutput: Bool = false,
                    planarLOD: Bool = false) throws {
        guard !(binary && (binaryOutput || planarLOD)) else { throw FileError.output }
        let input = try readBounded(path: sourcePath)
        var output: Data
        if planarLOD {
            output = try GLTFStaticMeshCompiler.compilePlanarLOD(input, isGLB: isGLB, binaryOutput: binaryOutput)
        } else if binaryOutput, isGLB { output = try GLTFStaticMeshCompiler.compileGLBBinary(input) }
        else if binaryOutput { output = try GLTFStaticMeshCompiler.compileBinary(input) }
        else if isGLB { output = try GLTFStaticMeshCompiler.compileGLB(input) }
        else { output = try GLTFStaticMeshCompiler.compile(input) }
        let mesh = try StaticMeshPack.decode(output)
        if binary { output = try StaticMeshPack.encodeBinary(mesh) }
        let packFormat = try outputFormat(output)
        try writeNewFile(path: destinationPath, data: output)
        let format = isGLB ? "GLB" : "glTF"
        print("Compiled static \(format): \(mesh.vertices.count) vertices, \(mesh.indices.count / 3) triangles, " +
              "\(mesh.materials.count) materials, \(mesh.submeshes.count) submeshes, " +
              "\(input.count) input bytes → \(output.count) \(packFormat) bytes.")
    }

    static func readBounded(path: String) throws -> Data {
        let descriptor = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { throw FileError.input }
        defer { _ = close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              metadata.st_size > 0,
              metadata.st_size <= off_t(GLTFStaticMeshCompiler.maximumInputBytes) else { throw FileError.input }
        var result = Data()
        result.reserveCapacity(Int(metadata.st_size))
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while result.count <= GLTFStaticMeshCompiler.maximumInputBytes {
            let remaining = GLTFStaticMeshCompiler.maximumInputBytes + 1 - result.count
            let bytesRead = chunk.withUnsafeMutableBytes { raw in
                read(descriptor, raw.baseAddress, min(raw.count, remaining))
            }
            guard bytesRead >= 0 else { throw FileError.input }
            if bytesRead == 0 { break }
            result.append(contentsOf: chunk[0..<bytesRead])
        }
        guard result.count <= GLTFStaticMeshCompiler.maximumInputBytes else { throw FileError.input }
        return result
    }

    private static func writeNewFile(path: String, data: Data) throws {
        let descriptor = path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                                                 mode_t(S_IRUSR | S_IWUSR)) }
        guard descriptor >= 0 else { throw FileError.output }
        var keepPartial = false
        defer {
            _ = close(descriptor)
            if keepPartial { _ = path.withCString { unlink($0) } }
        }
        let written = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let count = write(descriptor, base.advanced(by: offset), raw.count - offset)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard written else {
            keepPartial = true
            throw FileError.output
        }
    }

    private enum FileError: Error, CustomStringConvertible {
        case input, output
        var description: String {
            switch self {
            case .input: "Could not read a bounded regular input file without following a symlink."
            case .output: "Could not create the compiled output without overwriting an existing file."
            }
        }
    }
}
