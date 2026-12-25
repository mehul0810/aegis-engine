import Metal

/// Index width abstraction supporting both compact 16-bit meshes and high-detail
/// 32-bit production meshes (> 65,535 vertices) without breaking existing callers.
public enum SceneMeshIndexFormat: Equatable, Sendable {
    case uint16
    case uint32

    public static let maximumUInt16Vertices = Int(UInt16.max) + 1

    public var stride: Int {
        switch self {
        case .uint16: MemoryLayout<UInt16>.stride
        case .uint32: MemoryLayout<UInt32>.stride
        }
    }

    public var metalType: MTLIndexType {
        switch self {
        case .uint16: .uint16
        case .uint32: .uint32
        }
    }

    /// Chooses the smallest index width capable of addressing `vertexCount` vertices.
    public static func recommended(forVertexCount vertexCount: Int) -> SceneMeshIndexFormat? {
        guard vertexCount >= 0 else { return nil }
        return vertexCount <= maximumUInt16Vertices ? .uint16 : .uint32
    }

    /// Validates index count (non-empty triangle list) and byte budget before allocation.
    public func byteCount(indexCount: Int, maximumBytes: Int) -> Int? {
        guard indexCount > 0, indexCount.isMultiple(of: 3), maximumBytes > 0 else { return nil }
        let (bytes, overflow) = indexCount.multipliedReportingOverflow(by: stride)
        guard !overflow, bytes <= maximumBytes else { return nil }
        return bytes
    }

    /// Creates a validated Metal index buffer from 32-bit indices, automatically
    /// verifying every index is strictly below `vertexCount`.
    public static func makeUInt32Buffer(device: any MTLDevice, indices: [UInt32],
                                        vertexCount: Int, maximumBytes: Int,
                                        label: String? = nil) -> (any MTLBuffer)? {
        guard vertexCount > 0, vertexCount <= Int(UInt32.max),
              let bytes = SceneMeshIndexFormat.uint32.byteCount(indexCount: indices.count,
                                                                maximumBytes: maximumBytes) else {
            return nil
        }
        let limit = UInt32(vertexCount)
        guard indices.allSatisfy({ $0 < limit }) else { return nil }
        return indices.withUnsafeBytes { raw in
            guard let base = raw.baseAddress,
                  let buffer = device.makeBuffer(bytes: base, length: bytes, options: .storageModeShared) else {
                return nil
            }
            buffer.label = label
            return buffer
        }
    }
}
