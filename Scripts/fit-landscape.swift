// Offline daylight fit for trusted, local SDR reference and render pairs.
import CoreGraphics
import Foundation
import ImageIO

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason+"\n").utf8))
    exit(1)
}

func sample(_ path: String) -> [Double] {
    let url = URL(fileURLWithPath:path)
    let limit = 16 << 20
    guard let meta = try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey]),
          meta.isRegularFile == true, let size = meta.fileSize, (1...limit).contains(size),
          let file = try? FileHandle(forReadingFrom:url) else { fail("Expected a local image up to 16 MiB") }
    defer { try? file.close() }
    guard let data = try? file.read(upToCount:limit+1), data.count == size,
          let src = CGImageSourceCreateWithData(data as CFData,nil),
          let type = CGImageSourceGetType(src) as String?, ["public.jpeg","public.png"].contains(type),
          CGImageSourceGetCount(src) == 1,
          let props = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int,
          (1...8192).contains(w), (1...8192).contains(h), w*h <= 16<<20,
          let image = CGImageSourceCreateImageAtIndex(src,0,nil),
          let space = CGColorSpace(name:CGColorSpace.sRGB),
          let ctx = CGContext(data:nil,width:256,height:144,bitsPerComponent:8,bytesPerRow:1024,
                              space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue |
                              CGBitmapInfo.byteOrder32Big.rawValue) else { fail("Expected a single bounded PNG or JPEG") }
    ctx.interpolationQuality = .high
    ctx.draw(image,in:CGRect(x:0,y:0,width:256,height:144))
    guard CGImageSourceGetStatusAtIndex(src,0) == .statusComplete, let raw = ctx.data else {
        fail("Incomplete image")
    }
    let rgb = raw.assumingMemoryBound(to:UInt8.self)
    let linear = (0...255).map { i -> Double in
        let x = Double(i)/255
        return x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055,2.4)
    }
    var stops = [Double]()
    for i in stride(from:0,to:256*144*4,by:4) {
        if rgb[i+3] != 255 { fail("Use opaque references") }
        let r = linear[Int(rgb[i])], g = linear[Int(rgb[i+1])], b = linear[Int(rgb[i+2])]
        stops.append(log2(max(0.002,0.2126*r+0.7152*g+0.0722*b)))
    }
    stops.sort()
    return [5,50,95].map { stops[stops.count*$0/100] }
}

func median(_ values: [Double]) -> Double {
    let a = values.sorted()
    return (a[(a.count-1)/2]+a[a.count/2])/2
}
let pairs = Array(CommandLine.arguments.dropFirst())
guard (2...32).contains(pairs.count), pairs.count.isMultiple(of:2) else {
    fail("Usage: swift Scripts/fit-landscape.swift REFERENCE RENDER [REFERENCE RENDER ...]")
}
var slopes = [Double](), targets = [Double](), sources = [Double]()
for i in stride(from:0,to:pairs.count,by:2) {
    let a = autoreleasepool { sample(pairs[i]) }
    let b = autoreleasepool { sample(pairs[i+1]) }
    guard min(a[2]-a[0],b[2]-b[0]) > 0.2 else { fail("Insufficient contrast") }
    slopes.append((a[2]-a[0])/(b[2]-b[0]))
    targets.append(a[1])
    sources.append(b[1])
}
let slope = min(1.52,max(0.8,median(slopes)))
let offset = min(0.45,max(-0.65,median(targets)-median(sources)))
let pivot = min(0.5,max(0.04,exp2(median(sources))))
let result = ["contrast":slope,"offsetEV":offset,"pivot":pivot]
FileHandle.standardOutput.write(try JSONEncoder.sorted.encode(result))
extension JSONEncoder {
    static var sorted: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }
}
