import CryptoKit
import Foundation

/// A bounded vertex cache for small, fixed-topology performances.
/// AVP1 and AVP2 use little-endian integers. The trailing SHA-256 detects corruption,
/// not authorship. Consumers choose their own materials and clip semantics.
public struct VertexAnimationPack: Sendable {
    public enum Failure: Error { case integrity, layout, geometry }
    public struct Part: Sendable {
        public let vertexCount: Int
        /// UInt16 triangle indices local to this part.
        public let indices: Data
        /// Linear RGB and roughness, four normalized bytes per vertex.
        public let surface: Data
        /// AVP2 only. Two caller-defined linear weights per vertex, in bytes.
        /// The base layer receives the remainder of 255.
        public let layerWeights: Data?
        /// Clip-major, frame-major, vertex-major. Six signed 16-bit values
        /// per sample, XYZ millimetres followed by a normalized XYZ normal.
        public let poses: Data
    }
    public let parts: [Part]
    public let clips: Int
    public let framesPerClip: Int
    private static let limit = 32 << 20

    /// Sample one model-space point in metres with linear interpolation.
    /// A cycle spans the entire looping clip. Negative cycles wrap as well.
    public func samplePosition(part: Int, vertex: Int, clip: Int, cycle: Float) -> SIMD3<Float>? {
        guard parts.indices.contains(part), (0..<clips).contains(clip), cycle.isFinite else { return nil }
        let mesh = parts[part]
        guard (0..<mesh.vertexCount).contains(vertex) else { return nil }
        // Like Metal fract(), keep the fraction below one even when subtracting
        // floor from a very small negative number rounds up to one.
        let phase = min(Float(1).nextDown, cycle - cycle.rounded(.down)) * Float(framesPerClip)
        let frame = Int(phase)
        let fraction = phase - Float(frame)
        return mesh.poses.withUnsafeBytes { bytes in
            func point(_ sample: Int) -> SIMD3<Float> {
                let offset = ((clip * framesPerClip + sample) * mesh.vertexCount + vertex) * 12
                func coordinate(_ byte: Int) -> Float {
                    Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + byte, as: Int16.self)))
                }
                return [coordinate(0), coordinate(2), coordinate(4)]
            }
            let a = point(frame), b = point((frame + 1) % framesPerClip)
            return (a + (b - a) * fraction) * 0.001
        }
    }

    public init(file: URL) throws {
        try self.init(data: BoundedAssetFile.read(file, maximumBytes: Self.limit))
    }

    public init(data: Data) throws {
        guard (48...Self.limit).contains(data.count),
              SHA256.hash(data: data.dropLast(32)).elementsEqual(data.suffix(32))
        else { throw Failure.integrity }
        let bytes = data.dropLast(32)
        var offset = bytes.startIndex
        func take(_ count: Int) throws -> Data {
            guard count <= bytes.endIndex - offset else { throw Failure.layout }
            defer { offset += count }
            return bytes.subdata(in: offset..<(offset + count))
        }
        func number() throws -> Int {
            try take(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        }
        let version = try take(4)
        let layered = version == Data("AVP2".utf8)
        guard layered || version == Data("AVP1".utf8) else { throw Failure.layout }
        let count = try number(), clips = try number(), frames = try number()
        guard (1...32).contains(count), (1...8).contains(clips), (2...120).contains(frames)
        else { throw Failure.layout }
        var result = [Part]()
        var remaining = 100_000
        for _ in 0..<count {
            let vertices = try number(), indices = try number()
            guard (3...65535).contains(vertices), vertices <= remaining,
                  (3...393_216).contains(indices), indices.isMultiple(of: 3) else { throw Failure.layout }
            remaining -= vertices
            let triangles = try take(indices * 2)
            try triangles.withUnsafeBytes { raw in
                for i in stride(from: 0, to: raw.count, by: 2) {
                    guard Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt16.self))) < vertices
                    else { throw Failure.geometry }
                }
            }
            let surface = try take(vertices * 4)
            let weights = layered ? try take(vertices * 2) : nil
            if let weights {
                for i in stride(from: 0, to: weights.count, by: 2) {
                    guard Int(weights[i]) + Int(weights[i+1]) <= 255 else { throw Failure.layout }
                }
            }
            let poses = try take(vertices * clips * frames * 12)
            try poses.withUnsafeBytes { raw in
                for i in stride(from: 6, to: raw.count, by: 12) {
                    var lengthSquared = 0
                    for j in [i, i+2, i+4] {
                        let n = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: j, as: Int16.self)))
                        lengthSquared += n*n
                    }
                    guard (32764*32764...32770*32770).contains(lengthSquared) else { throw Failure.geometry }
                }
            }
            result.append(Part(vertexCount: vertices, indices: triangles, surface: surface, layerWeights: weights, poses: poses))
        }
        guard offset == bytes.endIndex else { throw Failure.layout }
        self.parts = result
        self.clips = clips
        self.framesPerClip = frames
    }
}
