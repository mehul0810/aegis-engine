// swift Scripts/cook-surface.swift input.png pigment|relief output.rgba
// Trusted, opaque, square tile art. This is a tonal relief estimate.
import CoreGraphics
import Foundation
import ImageIO

func reject(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 4, ["pigment", "relief"].contains(args[2]) else {
    reject("Usage: swift Scripts/cook-surface.swift input.png pigment|relief output.rgba")
}
let source = URL(fileURLWithPath: args[1]).standardizedFileURL
let target = URL(fileURLWithPath: args[3]).standardizedFileURL
let limit = 16 << 20
guard target.pathExtension == "rgba",
      source.resolvingSymlinksInPath() != target.resolvingSymlinksInPath(),
      let meta = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
      meta.isRegularFile == true, let size = meta.fileSize, (1...limit).contains(size),
      let file = try? FileHandle(forReadingFrom: source),
      let data = try? file.read(upToCount: limit + 1), data.count == size,
      let image = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(image) as String? == "public.png",
      CGImageSourceGetCount(image) == 1,
      let info = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
      let w = info[kCGImagePropertyPixelWidth] as? Int,
      let h = info[kCGImagePropertyPixelHeight] as? Int,
      w == h, (512...4096).contains(w), info[kCGImagePropertyDepth] as? Int == 8,
      (info[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else {
    reject("Expected a single upright 8-bit square PNG, 512–4096 px, up to 16 MiB, and a separate .rgba output.")
}
guard let decoded = CGImageSourceCreateImageAtIndex(image, 0,
        [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
      decoded.width == w, decoded.height == h,
      [.none, .noneSkipFirst, .noneSkipLast].contains(decoded.alphaInfo),
      CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete,
      let space = CGColorSpace(name: CGColorSpace.sRGB) else {
    reject("Expected a complete opaque PNG without an alpha channel.")
}

let edge = args[2] == "pigment" ? 1024 : 512
var pixels = [UInt8](repeating: 0, count: edge * edge * 4)
pixels.withUnsafeMutableBytes { bytes in
    guard let context = CGContext(data: bytes.baseAddress, width: edge, height: edge,
        bitsPerComponent: 8, bytesPerRow: edge * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        reject("Could not allocate bounded surface.")
    }
    context.interpolationQuality = .high
    context.draw(decoded, in: CGRect(x: 0, y: 0, width: edge, height: edge))
}
guard stride(from: 3, to: pixels.count, by: 4).allSatisfy({ pixels[$0] == 255 }) else {
    reject("Transparent surfaces require a separate cutout workflow.")
}

if args[2] == "relief" {
    // Encoded intensity approximates perceived contrast. Preserve the same
    // top-left orientation in both maps. Wrap neighbours across tile edges.
    var luma = [Float](repeating: 0, count: edge * edge)
    for i in luma.indices {
        let c = 4 * i
        let value = 54 * Int(pixels[c]) + 183 * Int(pixels[c+1]) + 19 * Int(pixels[c+2])
        luma[i] = Float(value) / (256 * 255)
    }
    func byte(_ t: Float) -> UInt8 { UInt8((max(0, min(1, t)) * 255).rounded()) }
    for y in 0..<edge {
        for x in 0..<edge {
            let index = y * edge + x
            let west = luma[y * edge + (x + edge - 1) % edge]
            let east = luma[y * edge + (x + 1) % edge]
            let north = luma[((y + edge - 1) % edge) * edge + x]
            let south = luma[((y + 1) % edge) * edge + x]
            let laplacian = (west + east + north + south) * 0.25 - luma[index]
            // Linear RG slopes average to a flat surface in the lower mips.
            // B estimates local cavity darkness. A is a matte roughness prior.
            pixels[4*index] = byte(0.5 + (west - east) * 0.94)
            pixels[4*index+1] = byte(0.5 + (north - south) * 0.94)
            pixels[4*index+2] = byte(1 - max(0, laplacian) * 2.6)
            pixels[4*index+3] = byte(0.64 + abs(laplacian) * 1.4 + 0.16 * (1 - luma[index]))
        }
    }
}
do {
    try Data(pixels).write(to: target, options: .atomic)
} catch {
    reject("Could not publish surface map.")
}
