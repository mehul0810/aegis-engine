// Exact SDR checkpoints from trusted local consumer exports. No window or capture access.
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import zlib

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let args = CommandLine.arguments
guard (6...37).contains(args.count), let width = Int(args[1]), let height = Int(args[2]),
      (1...4096).contains(width), (1...4096).contains(height),
      width * height * (args.count - 5) <= 64 * 1024 * 1024 else {
    fail("usage: swift Scripts/compare-route-png.swift WIDTH HEIGHT FIRST SECOND FRAME.png [FRAME.png ...]")
}
let names = args.dropFirst(5)
guard Set(names).count == names.count, names.allSatisfy({
    $0.hasSuffix(".png") && $0.utf8.count <= 128 && !$0.hasPrefix(".") &&
        $0.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || [45, 46, 95].contains($0) }
}) else { fail("expected unique PNG basenames") }

// ImageIO can return a partial image even when the IDAT stream was cut short.
// Check the container before decoding, including each stored chunk checksum.
func completePNG(_ data: Data) -> Bool {
    guard data.starts(with: [137,80,78,71,13,10,26,10]) else { return false }
    return data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
        func word(_ offset: Int) -> UInt32 {
            UInt32(bigEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
        var offset = 8
        var sawPixels = false
        for _ in 0..<4096 {
            guard buffer.count - offset >= 12 else { return false }
            let size = Int(word(offset))
            guard size <= buffer.count - offset - 12 else { return false }
            let type = word(offset + 4)
            let bytes = buffer.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset + 4)
            guard crc32(0, bytes, UInt32(size + 4)) == word(offset + 8 + size) else { return false }
            offset += 12 + size
            switch type {
            case 0x6163544c: return false // acTL, animated PNG
            case 0x49444154: sawPixels = true // IDAT
            case 0x49454e44: return size == 0 && offset == buffer.count && sawPixels // IEND
            default: break
            }
        }
        return false
    }
}

var seen = Set<String>()
func pixels(_ directory: String, _ name: String) -> [UInt8] {
    let path = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name).path
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { fail("cannot open \(name)") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    let limit = 32 << 20
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size > 0, info.st_size <= limit,
          seen.insert("\(info.st_dev):\(info.st_ino)").inserted,
          let data = try? handle.read(upToCount: limit + 1), data.count == info.st_size,
          completePNG(data),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetCount(source) == 1,
          let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          meta[kCGImagePropertyPixelWidth] as? Int == width,
          meta[kCGImagePropertyPixelHeight] as? Int == height,
          (meta[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
          image.width == width, image.height == height, image.bitsPerComponent == 8,
          let space = CGColorSpace(name: CGColorSpace.sRGB) else {
        fail("invalid, oversized or reused checkpoint \(name)")
    }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { storage in
        guard let context = CGContext(data: storage.baseAddress, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 4 * width, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("no sRGB context") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

for name in names {
    autoreleasepool {
        let a = pixels(args[3], name), b = pixels(args[4], name)
        if a != b, let i = a.indices.first(where: { a[$0] != b[$0] }) {
            fail("\(name) changed at x=\(i / 4 % width) row=\(i / 4 / width) RGBA channel=\(i % 4)")
        }
    }
}
print("Matched \(names.count) sRGB checkpoints at \(width)x\(height)")
