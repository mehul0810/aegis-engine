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
let mode = ["--measure", "--replay", "--quality", "--sequence", "--inspect", "--inspect-bgra"].contains(args.dropFirst().first ?? "") ? args.remove(at: 1) : nil
let inspection = mode == "--inspect" || mode == "--inspect-bgra"
if inspection, args.count >= 5 { args.insert("",at:4) }
guard (6...37).contains(args.count), let width = Int(args[1]), let height = Int(args[2]),
      (1...4096).contains(width), (1...4096).contains(height),
      width * height * (args.count - 5) <= 64 * 1024 * 1024 else {
    fail("usage: swift Scripts/compare-route-png.swift [--measure|--replay|--quality|--sequence] WIDTH HEIGHT FIRST SECOND FRAME.png [FRAME.png ...] or --inspect|--inspect-bgra WIDTH HEIGHT DIRECTORY FRAME.png ...")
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

// Paired diagnostics on display-referred sRGB. Non-overlapping luma blocks
// use population moments and unit range. This is not a perceptual verdict.
func difference(_ a: [UInt8], _ b: [UInt8], previous: inout [Float]) -> [String: Double] {
    let count = width * height
    let sequence = mode == "--sequence"
    let continuing = !previous.isEmpty
    if sequence && !continuing { previous = Array(repeating: 0, count: count) }
    var error = 0.0, center = 0.0, structure = 0.0, delta = 0.0
    var centerCount = 0, blocks = 0
    let radius = max(1, height / 8)
    func luma(_ bytes: [UInt8], _ i: Int) -> Double {
        (0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i+1]) + 0.0722 * Double(bytes[i+2])) / 255
    }
    for row in stride(from: 0, to: height, by: 8) {
        for col in stride(from: 0, to: width, by: 8) {
            var x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0, n = 0.0
            for j in row..<min(height, row+8) {
                for k in col..<min(width, col+8) {
                    let p = j*width+k, i = 4*p
                    let u = luma(a,i), v = luma(b,i)
                    x += u; y += v; xx += u*u; yy += v*v; xy += u*v; n += 1
                    var rgb = 0
                    for c in 0..<3 { rgb += abs(Int(a[i+c])-Int(b[i+c])) }
                    error += Double(rgb)
                    if abs(j-height/2) < radius && abs(k-width/2) < radius {
                        center += Double(rgb)
                        centerCount += 1
                    }
                    if sequence {
                        let residual = Float(u-v)
                        if continuing { delta += Double(abs(residual-previous[p])) }
                        previous[p] = residual
                    }
                }
            }
            x /= n; y /= n
            let light = (2*x*y + 0.0001) / (x*x + y*y + 0.0001)
            let covariance = xy/n - x*y
            let variance = max(0, xx/n - x*x) + max(0, yy/n - y*y)
            structure += light * (2*covariance + 0.0009) / (variance + 0.0009)
            blocks += 1
        }
    }
    var result = ["rgbMAE": error / (765*Double(count)), "centerMAE": center / (765*Double(centerCount)),
                  "blockSSIM": max(-1, min(1, structure/Double(blocks)))]
    if continuing { result["temporalResidualMAE"] = delta/Double(count) }
    return result
}

var previous = [Float]()
var frames = [[String: Any]]()
var drift = false
for name in names {
    autoreleasepool {
        let (a, firstHash) = pixels(args[3], name)
        if inspection {
            var pixels = a
            if mode == "--inspect-bgra" {
                // RegionalDrive hashes opaque Metal bytes before the PNG conversion.
                for offset in stride(from: 0, to: pixels.count, by: 4) {
                    guard pixels[offset + 3] == 255 else { fail("expected opaque BGRA checkpoint") }
                    pixels.swapAt(offset, offset + 2)
                }
            }
            let key = mode == "--inspect-bgra" ? "bgra" : "rgba"
            frames.append(["name":name, key:SHA256.hash(data:pixels).map { String(format:"%02x",$0) }.joined()])
            return
        }
        let (b, secondHash) = pixels(args[4], name)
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
            if mode == "--quality" || mode == "--sequence" {
                frame["difference"] = difference(a,b,previous:&previous)
                frame["referenceRGBA"] = SHA256.hash(data: a).map { String(format:"%02x",$0) }.joined()
                frame["candidateRGBA"] = SHA256.hash(data: b).map { String(format:"%02x",$0) }.joined()
            }
            frames.append(frame)
        }
    }
}
if let mode {
    var report: [String: Any] = ["mode": String(mode.dropFirst(2)), "width": width, "height": height, "frames": frames]
    if !inspection { report["allPixelsMatched"] = !drift }
    let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([10]))
    if mode == "--replay" && drift { exit(1) }
} else {
    print("Matched \(names.count) sRGB checkpoints at \(width)x\(height)")
}
