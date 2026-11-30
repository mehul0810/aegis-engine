import Metal

/// Counts registered mesh texture requests and actual uploads during renderer setup.
/// Logical bytes include mip levels and omit driver alignment and allocation overhead.
public struct SceneMeshTextureUploadStatistics: Equatable, Sendable {
    public internal(set) var requests = 0
    public internal(set) var uploads = 0
    public internal(set) var logicalUploadedBytes = 0
}

/// Setup-only storage. Uploaded textures are retained by the materials that use them.
struct SceneMeshTextureUploads {
    private struct Key: Hashable {
        let format: MTLPixelFormat
        let width: Int
        let height: Int
        let mipmapped: Bool
        let rgba: [UInt8]
    }

    let shareIdentical: Bool
    private var textures: [Key: any MTLTexture] = [:]
    private(set) var statistics = SceneMeshTextureUploadStatistics()

    init(shareIdentical: Bool) {
        self.shareIdentical = shareIdentical
    }

    mutating func texture(format: MTLPixelFormat, width: Int, height: Int, mipmapped: Bool, rgba: [UInt8],
                          upload: () throws -> any MTLTexture) rethrows -> any MTLTexture {
        statistics.requests += 1
        let key = shareIdentical ? Key(format: format, width: width, height: height, mipmapped: mipmapped, rgba: rgba) : nil
        if let key, let existing = textures[key] { return existing }
        let texture = try upload()
        if let key { textures[key] = texture }
        statistics.uploads += 1
        for level in 0..<texture.mipmapLevelCount {
            statistics.logicalUploadedBytes += max(1, width >> level) * max(1, height >> level) * 4
        }
        return texture
    }
}
