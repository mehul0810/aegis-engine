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
