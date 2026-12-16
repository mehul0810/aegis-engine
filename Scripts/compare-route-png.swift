// Exact SDR checkpoints from trusted local consumer exports. No window or capture access.
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var args = CommandLine.arguments
let mode = ["--measure", "--replay"].contains(args.dropFirst().first ?? "") ? args.remove(at: 1) : nil
guard (6...37).contains(args.count), let width = Int(args[1]), let height = Int(args[2]),
      (1...4096).contains(width), (1...4096).contains(height),
      width * height * (args.count - 5) <= 64 * 1024 * 1024 else {
    fail("usage: swift Scripts/compare-route-png.swift [--measure|--replay] WIDTH HEIGHT FIRST SECOND FRAME.png [FRAME.png ...]")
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
func pixels(_ directory: String, _ name: String) -> ([UInt8], String) {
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
    let hash = mode == nil ? "" : SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return (bytes, hash)
}

// Whole-frame diagnostics for matched cameras and lighting. Interpret premultiplied
// sRGB on black. Contrast is population standard deviation of relative luminance.
// Adjacent-pixel variation measures detail, including edges and aliasing.
let linear = (0...255).map { channel -> Double in
    let c = Double(channel) / 255
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
}

func measurements(_ bytes: [UInt8], sha: String) -> [String: Any] {
    var rgb = SIMD3<Double>.zero
    var sum = 0.0, squares = 0.0, edges = 0.0, bright = 0.0
    var row = [Double](repeating: 0, count: width)
    for y in 0..<height {
        for x in 0..<width {
            let i = (y * width + x) * 4
            let c = SIMD3(linear[Int(bytes[i])], linear[Int(bytes[i+1])], linear[Int(bytes[i+2])])
            rgb += c
            let luma = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            sum += luma
            squares += luma * luma
            if luma >= 0.9 { bright += 1 }
            if x > 0 { edges += abs(luma - row[x-1]) }
            if y > 0 { edges += abs(luma - row[x]) }
            row[x] = luma
        }
    }
    let count = Double(width * height), mean = sum / count
    let neighbors = (width - 1) * height + (height - 1) * width
    return ["pngSHA256": sha, "meanLinearRGB": [rgb.x/count, rgb.y/count, rgb.z/count],
            "meanLuminance": mean, "contrast": sqrt(max(0, squares/count - mean*mean)),
            "highlightFractionAt0_9": bright/count, "meanAdjacentLuminanceDelta": edges/Double(max(1, neighbors))]
}

var frames = [[String: Any]]()
var drift = false
for name in names {
    autoreleasepool {
        let (a, firstHash) = pixels(args[3], name), (b, secondHash) = pixels(args[4], name)
        var firstChange: [String: Int]?
        if a != b, let i = a.indices.first(where: { a[$0] != b[$0] }) {
            guard mode != nil else {
                fail("\(name) changed at x=\(i / 4 % width) row=\(i / 4 / width) RGBA channel=\(i % 4)")
            }
            firstChange = ["x": i / 4 % width, "row": i / 4 / width, "channel": i % 4]
            drift = true
        }
        if mode != nil {
            var frame: [String: Any] = ["name": name, "matched": firstChange == nil,
                "reference": measurements(a, sha: firstHash), "candidate": measurements(b, sha: secondHash)]
            if let firstChange { frame["firstChange"] = firstChange }
            frames.append(frame)
        }
    }
}
if let mode {
    let report: [String: Any] = ["mode": String(mode.dropFirst(2)), "width": width, "height": height,
                                 "allPixelsMatched": !drift, "frames": frames]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([10]))
    if mode == "--replay" && drift { exit(1) }
} else {
    print("Matched \(names.count) sRGB checkpoints at \(width)x\(height)")
}
