import AegisCore
import Foundation

/// Reads a tightly packed, headerless raster with four bytes per pixel.
/// Width, height, row orientation and channel interpretation belong to the caller.
public enum RawRGBA8Raster {
    public enum Rejection: Error, Equatable {
        case invalidDimensions, invalidFile, invalidLength
    }

    public static let maximumDimension = SceneMesh.BaseColor.maximumDimension

    public static func read(from url: URL, width: Int, height: Int) throws -> Data {
        guard (1...maximumDimension).contains(width), (1...maximumDimension).contains(height)
        else { throw Rejection.invalidDimensions }
        let size = width * height * 4
        do {
            return try BoundedAssetFile.read(url, maximumBytes: size, exactBytes: size)
        } catch BoundedAssetFile.Rejection.invalidFile {
            throw Rejection.invalidFile
        } catch BoundedAssetFile.Rejection.tooLarge {
            throw Rejection.invalidLength
        } catch BoundedAssetFile.Rejection.unexpectedSize {
            throw Rejection.invalidLength
        }
    }
}

/// One external, square RGBA8 source. The budget covers logical texel payload
/// for all levels, excluding staging, alignment and driver allocations.
public struct MipmappedRGBA8Source: Sendable {
    public let edge: Int
    public let mipBytes: Int

    public init?(edge: Int, maximumMipBytes: Int) {
        guard (1...4096).contains(edge), edge.nonzeroBitCount == 1 else { return nil }
        var size = edge
        var total = 0
        while size > 0 {
            total += size * size * 4
            size /= 2
        }
        guard total <= maximumMipBytes else { return nil }
        self.edge = edge
        self.mipBytes = total
    }

    public func readBase(from url: URL) throws -> Data {
        let size = edge * edge * 4
        return try BoundedAssetFile.read(url, maximumBytes: size, exactBytes: size)
    }
}
