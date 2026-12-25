import AegisCore
import Darwin
import Foundation

public enum StaticMeshPackError: Error, Equatable {
    case tooLarge, malformed, unsupportedVersion(Int), invalidMesh
}

public enum StaticMeshPackDecodeBudgetError: Error, Equatable {
    case invalidEstimate
}

struct StaticMeshPackReadError: Error {
    let actualBytes: Int
}

/// Data-only mesh formats: JSON V1–V8 and bounded versioned binary runtime containers.
public enum StaticMeshPack {
    public static let maximumBytes = 768 * 1024
    /// Higher ceiling for production binary mesh packs (64 MiB).
    public static let productionMaximumBytes = 64 * 1024 * 1024
    public static let maximumInputBytes = StaticMeshBinaryPack.maximumBytes
    private static let maximumJSONTextureDimension = 256

    /// The caller supplies a trusted local file location, normally a bundle resource.
    public static func read(from url: URL) throws -> SceneMesh {
        do {
            return try decode(readData(from: url, maximumBytes: maximumInputBytes))
        } catch is StaticMeshPackReadError {
            throw StaticMeshPackError.tooLarge
        }
    }

    /// Reserve the caller's estimate for temporary read and decode work before opening the file.
    /// The estimate is not a measurement or a hard allocation limit. The caller must separately
    /// account for the returned mesh for as long as it remains resident.
    public static func read(from url: URL, decodeBudget: ResourceResidencyBudget,
                            estimatedDecodePeakBytes: Int) throws -> SceneMesh {
        let reservation = try reserveDecode(estimatedDecodePeakBytes, in: decodeBudget)
        defer { _ = decodeBudget.release(reservation) }
        return try read(from: url)
    }

    /// Keep this owner alive while using its CPU mesh. A detached value copy of `mesh`
    /// does not retain the charge. GPU resources and in-flight work need their own owners.
    public final class ResidentMesh: Sendable {
        public let mesh: SceneMesh
        private let reservation: ResourceResidencyLease

        fileprivate init(mesh: SceneMesh, reservation: ResourceResidencyLease) {
            self.mesh = mesh
            self.reservation = reservation
        }
    }

    /// Apply one owner's optional grant on the loader, before opening the file.
    /// Use the sample's monotonic clock domain. Supply a separate grant per
    /// concurrent load. Nil means deferred. Actual ledger and read errors throw.
    public static func readOptionalResident(from url: URL, budget: ResourceResidencyBudget,
                                            estimatedDecodePeakBytes: Int, estimatedResidentBytes: Int,
                                            pressure: ResourcePressurePolicy.Decision,
                                            atMonotonicTimeNanoseconds now: UInt64,
                                            maximumSampleAgeNanoseconds: UInt64) throws -> ResidentMesh? {
        guard estimatedResidentBytes > 0, estimatedResidentBytes <= estimatedDecodePeakBytes else {
            throw StaticMeshPackDecodeBudgetError.invalidEstimate
        }
        guard pressure.isFresh(at: now, maximumAgeNanoseconds: maximumSampleAgeNanoseconds),
              case let .allow(limit) = pressure.optionalAdmission,
              UInt64(estimatedDecodePeakBytes) <= limit else { return nil }
        return try readResident(from: url, budget: budget, estimatedDecodePeakBytes: estimatedDecodePeakBytes,
                                estimatedResidentBytes: estimatedResidentBytes)
    }

    /// Transfer one decode reservation directly to CPU residency, without a release gap.
    /// Supply a peak that covers the decoded output and a resident estimate covering
    /// at least the mesh's logical payload. These are estimates, not allocation limits.
    public static func readResident(from url: URL, budget: ResourceResidencyBudget,
                                    estimatedDecodePeakBytes: Int, estimatedResidentBytes: Int) throws -> ResidentMesh {
        guard estimatedResidentBytes > 0, estimatedResidentBytes <= estimatedDecodePeakBytes else {
            throw StaticMeshPackDecodeBudgetError.invalidEstimate
        }
        let reservation = try reserveDecode(estimatedDecodePeakBytes, in: budget)
        let mesh = try read(from: url)
        let bytes = mesh.logicalByteCount
        guard bytes <= estimatedResidentBytes,
              let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: estimatedResidentBytes)
        else { throw StaticMeshPackDecodeBudgetError.invalidEstimate }
        guard try budget.transition(reservation, to: .resident, estimate: estimate) else {
            throw CancellationError()
        }
        return ResidentMesh(mesh: mesh, reservation: reservation)
    }

    private static func reserveDecode(_ bytes: Int, in budget: ResourceResidencyBudget) throws -> ResourceResidencyLease {
        guard let estimate = ResourceResidencyEstimate(logicalByteCount: 0, estimatedByteCount: bytes) else {
            throw StaticMeshPackDecodeBudgetError.invalidEstimate
        }
        return try budget.admit(estimate, to: .decodePeak)
    }

    package static func readData(from url: URL, maximumBytes: Int) throws -> Data {
        guard (1...maximumInputBytes).contains(maximumBytes) else { throw StaticMeshPackError.tooLarge }
        guard url.isFileURL else { throw StaticMeshPackError.malformed }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else {
            let code = errno
            if code == ELOOP { throw StaticMeshPackError.malformed }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { _ = Darwin.close(descriptor) }

        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw StaticMeshPackError.malformed
        }
        let fileSize = Int(exactly: metadata.st_size) ?? Int.max
        guard fileSize >= 0 else { throw StaticMeshPackError.malformed }

        var prefix = [UInt8](repeating: 0, count: 10)
        let prefixLength = min(prefix.count, fileSize)
        var prefixRead = 0
        while prefixRead < prefixLength {
            let requested = prefixLength - prefixRead
            let count = prefix.withUnsafeMutableBufferPointer { bytes in
                guard let baseAddress = bytes.baseAddress else { return -1 }
                return Darwin.pread(descriptor, baseAddress.advanced(by: prefixRead), requested,
                                    off_t(prefixRead))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard count > 0 else { break }
            prefixRead += count
        }

        let formatLimit: Int
        if prefixRead >= 8 && prefix.prefix(8).elementsEqual(StaticMeshBinaryPack.fileSignature) {
            if prefixRead >= 10 {
                let version = UInt16(prefix[8]) | (UInt16(prefix[9]) << 8)
                guard let binaryLimit = StaticMeshBinaryPack.maximumInputBytes(forVersion: version) else {
                    throw StaticMeshPackError.unsupportedVersion(Int(version))
                }
                formatLimit = binaryLimit
            } else {
                formatLimit = StaticMeshBinaryPack.maximumBytes
            }
        } else {
            formatLimit = Self.maximumBytes
        }
        let readLimit = min(maximumBytes, formatLimit)
        guard fileSize <= readLimit else {
            throw StaticMeshPackReadError(actualBytes: fileSize)
        }

        return try readPayload(descriptor, fileSize: fileSize, readLimit: readLimit)
    }

    // Allocate once after both limits pass. Repeatedly growing Data while loading
    // large meshes can leave substantial process footprint after eviction.
    static func readPayload(_ descriptor: Int32, fileSize: Int, readLimit: Int) throws -> Data {
        guard (0...maximumInputBytes).contains(readLimit), (0...readLimit).contains(fileSize)
        else { throw StaticMeshPackError.tooLarge }
        var data = Data(count: fileSize)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < fileSize {
                let count = Darwin.pread(descriptor, bytes.baseAddress?.advanced(by: offset),
                                         fileSize - offset, off_t(offset))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard count > 0 else { throw StaticMeshPackError.malformed }
                offset += count
            }
        }
        // Never accept a valid prefix if the file grew after fstat.
        var extra: UInt8 = 0
        while true {
            let count = Darwin.pread(descriptor, &extra, 1, off_t(fileSize))
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 { break }
            if fileSize == readLimit { throw StaticMeshPackReadError(actualBytes: fileSize + 1) }
            throw StaticMeshPackError.malformed
        }
        return data
    }

    /// Serialize a validated mesh in the versioned binary runtime format.
    public static func encodeBinary(_ mesh: SceneMesh) throws -> Data {
        try BinaryStaticMeshPack.encode(mesh)
    }

    public static func decode(_ data: Data) throws -> SceneMesh {
        try decode(data, trianglePolicy: .standard)
    }

    // Only the trusted skinned-pack caller can select fine-detail validation.
    // Keep the existing external static pack API and policy unchanged.
    static func decode(_ data: Data, trianglePolicy: SceneMesh.TrianglePolicy) throws -> SceneMesh {
        if StaticMeshBinaryPack.recognizes(data) {
            return try StaticMeshBinaryPack.decode(data)
        }
        guard data.count <= maximumBytes else { throw StaticMeshPackError.tooLarge }
        if data.starts(with: BinaryStaticMeshPack.signature) {
            return try BinaryStaticMeshPack.decode(data, trianglePolicy: trianglePolicy)
        }
        let raw: Pack
        do { try AssetJSONShape.validate(data) }
        catch { throw StaticMeshPackError.malformed }
        do { raw = try JSONDecoder().decode(Pack.self, from: data) }
        catch is AssetJSONArrayLimitError { throw StaticMeshPackError.invalidMesh }
        catch { throw StaticMeshPackError.malformed }
        guard (1...8).contains(raw.version) else { throw StaticMeshPackError.unsupportedVersion(raw.version) }
        if raw.version >= 5 { return try decodeMultiMaterial(raw, trianglePolicy: trianglePolicy) }
        guard let linearColor = raw.linearColor, raw.materials == nil, raw.submeshes == nil else {
            throw StaticMeshPackError.invalidMesh
        }
        guard raw.vertices.count <= SceneMesh.vertexLimit, raw.indices.count <= SceneMesh.indexLimit,
              linearColor.count == 3
        else { throw StaticMeshPackError.invalidMesh }
        // Versions 1 and 2 keep their legacy shading; newer versions require factors.
        let metallicRoughness: SceneMesh.MetallicRoughness?
        if raw.version >= 3 {
            guard let packed = raw.metallicRoughness,
                  let material = SceneMesh.MetallicRoughness(metallic: packed.metallic, roughness: packed.roughness)
            else { throw StaticMeshPackError.invalidMesh }
            metallicRoughness = material
        } else {
            guard raw.metallicRoughness == nil else { throw StaticMeshPackError.invalidMesh }
            metallicRoughness = nil
        }
        guard !(raw.version == 1 && raw.baseColor != nil), !(raw.version == 2 && raw.baseColor == nil)
        else { throw StaticMeshPackError.invalidMesh }
        let baseColor: SceneMesh.BaseColor?
        if let packed = raw.baseColor {
            let maximum = Self.maximumJSONTextureDimension
            guard (1...maximum).contains(packed.width), (1...maximum).contains(packed.height)
            else { throw StaticMeshPackError.invalidMesh }
            let expected = packed.width * packed.height * 4
            guard packed.srgbRGBA.utf8.count == ((expected + 2) / 3) * 4,
                  let data = Data(base64Encoded: packed.srgbRGBA), data.count == expected,
                  let image = SceneMesh.BaseColor(width: packed.width, height: packed.height, rgba: Array(data))
            else { throw StaticMeshPackError.invalidMesh }
            baseColor = image
        } else {
            baseColor = nil
        }
        if raw.version < 4 && (raw.metallicRoughnessMap != nil || raw.normalMap != nil) {
            throw StaticMeshPackError.invalidMesh
        }
        func linearTexture(_ packed: PackedLinearTexture?) throws -> SceneMesh.LinearTexture? {
            guard let packed else { return nil }
            let maximum = Self.maximumJSONTextureDimension
            guard (1...maximum).contains(packed.width), (1...maximum).contains(packed.height)
            else { throw StaticMeshPackError.invalidMesh }
            let expected = packed.width * packed.height * 4
            guard packed.linearRGBA.utf8.count == ((expected + 2) / 3) * 4,
                  let data = Data(base64Encoded: packed.linearRGBA), data.count == expected,
                  let image = SceneMesh.LinearTexture(width: packed.width, height: packed.height, rgba: Array(data))
            else { throw StaticMeshPackError.invalidMesh }
            return image
        }
        let metallicRoughnessMap = try linearTexture(raw.metallicRoughnessMap)
        let normalMap = try linearTexture(raw.normalMap)
        if raw.version == 4 && metallicRoughnessMap == nil && normalMap == nil {
            throw StaticMeshPackError.invalidMesh
        }
        let vertices = try raw.vertices.map { item -> SceneMesh.Vertex in
            let count = raw.version == 1 ? 6 : (normalMap == nil ? 8 : 12)
            guard item.count == count else { throw StaticMeshPackError.invalidMesh }
            let tangent: SIMD4<Float>? = normalMap == nil ? nil : [item[8], item[9], item[10], item[11]]
            return SceneMesh.Vertex(position: [item[0], item[1], item[2]], normal: [item[3], item[4], item[5]],
                                    uv: raw.version == 1 ? .zero : [item[6], item[7]], tangent: tangent)
        }
        guard let result = SceneMesh(vertices: vertices, indices: raw.indices.values,
                                     linearColor: [linearColor[0], linearColor[1], linearColor[2]],
                                     baseColor: baseColor, metallicRoughness: metallicRoughness,
                                     metallicRoughnessMap: metallicRoughnessMap, normalMap: normalMap)
        else { throw StaticMeshPackError.invalidMesh }
        return result
    }

    private static func decodeMultiMaterial(_ raw: Pack, trianglePolicy: SceneMesh.TrianglePolicy) throws -> SceneMesh {
        guard raw.linearColor == nil, raw.baseColor == nil, raw.metallicRoughness == nil,
              raw.metallicRoughnessMap == nil, raw.normalMap == nil,
              raw.vertices.count <= SceneMesh.vertexLimit, raw.indices.count <= SceneMesh.indexLimit,
              let packedMaterials = raw.materials, (1...SceneMesh.materialLimit).contains(packedMaterials.count),
              let packedSubmeshes = raw.submeshes, (1...SceneMesh.submeshLimit).contains(packedSubmeshes.count)
        else { throw StaticMeshPackError.invalidMesh }

        func image(_ packed: PackedColor?) throws -> SceneMesh.BaseColor? {
            guard let packed else { return nil }
            let maximum = Self.maximumJSONTextureDimension
            guard (1...maximum).contains(packed.width), (1...maximum).contains(packed.height) else {
                throw StaticMeshPackError.invalidMesh
            }
            let expected = packed.width * packed.height * 4
            guard packed.srgbRGBA.utf8.count == ((expected + 2) / 3) * 4,
                  let data = Data(base64Encoded: packed.srgbRGBA), data.count == expected,
                  let result = SceneMesh.BaseColor(width: packed.width, height: packed.height, rgba: Array(data))
            else { throw StaticMeshPackError.invalidMesh }
            return result
        }
        func dataImage(_ packed: PackedLinearTexture?) throws -> SceneMesh.LinearTexture? {
            guard let packed else { return nil }
            let maximum = Self.maximumJSONTextureDimension
            guard (1...maximum).contains(packed.width), (1...maximum).contains(packed.height) else {
                throw StaticMeshPackError.invalidMesh
            }
            let expected = packed.width * packed.height * 4
            guard packed.linearRGBA.utf8.count == ((expected + 2) / 3) * 4,
                  let data = Data(base64Encoded: packed.linearRGBA), data.count == expected,
                  let result = SceneMesh.LinearTexture(width: packed.width, height: packed.height, rgba: Array(data))
            else { throw StaticMeshPackError.invalidMesh }
            return result
        }

        let materials = try packedMaterials.map { packed -> SceneMesh.Material in
            guard (0...Int(UInt16.max)).contains(packed.id), packed.linearColor.count == 3 else {
                throw StaticMeshPackError.invalidMesh
            }
            let normalScale: Float
            if raw.version >= 6 {
                normalScale = packed.normalScale ?? 1
            } else {
                guard packed.normalScale == nil else { throw StaticMeshPackError.invalidMesh }
                normalScale = 1
            }
            let emissiveFactor: SIMD3<Float>
            if raw.version >= 7, let values = packed.emissiveFactor {
                guard values.count == 3 else { throw StaticMeshPackError.invalidMesh }
                emissiveFactor = [values[0], values[1], values[2]]
            } else {
                guard raw.version >= 7 || packed.emissiveFactor == nil else {
                    throw StaticMeshPackError.invalidMesh
                }
                emissiveFactor = .zero
            }
            let clearcoatFactor: Float
            let clearcoatRoughnessFactor: Float
            if raw.version == 8 {
                clearcoatFactor = packed.clearcoatFactor ?? 0
                clearcoatRoughnessFactor = packed.clearcoatRoughnessFactor ?? 0
            } else {
                guard packed.clearcoatFactor == nil, packed.clearcoatRoughnessFactor == nil else {
                    throw StaticMeshPackError.invalidMesh
                }
                clearcoatFactor = 0
                clearcoatRoughnessFactor = 0
            }
            let factors: SceneMesh.MetallicRoughness?
            if let rawFactors = packed.metallicRoughness {
                guard let result = SceneMesh.MetallicRoughness(metallic: rawFactors.metallic,
                                                               roughness: rawFactors.roughness) else {
                    throw StaticMeshPackError.invalidMesh
                }
                factors = result
            } else {
                factors = nil
            }
            guard let material = SceneMesh.Material(
                handle: .init(rawValue: UInt16(packed.id)),
                linearColor: [packed.linearColor[0], packed.linearColor[1], packed.linearColor[2]],
                baseColor: try image(packed.baseColor), metallicRoughness: factors,
                metallicRoughnessMap: try dataImage(packed.metallicRoughnessMap),
                normalMap: try dataImage(packed.normalMap), normalScale: normalScale,
                emissiveFactor: emissiveFactor, clearcoatFactor: clearcoatFactor,
                clearcoatRoughnessFactor: clearcoatRoughnessFactor)
            else { throw StaticMeshPackError.invalidMesh }
            return material
        }
        let requiresTangents = materials.contains { $0.normalMap != nil }
        let vertices = try raw.vertices.map { item -> SceneMesh.Vertex in
            let count = requiresTangents ? 12 : 8
            guard item.count == count else { throw StaticMeshPackError.invalidMesh }
            let tangent: SIMD4<Float>? = requiresTangents ? [item[8], item[9], item[10], item[11]] : nil
            return SceneMesh.Vertex(position: [item[0], item[1], item[2]], normal: [item[3], item[4], item[5]],
                                    uv: [item[6], item[7]], tangent: tangent)
        }
        let submeshes = try packedSubmeshes.map { packed -> SceneMesh.Submesh in
            guard packed.indexStart >= 0, packed.indexStart <= raw.indices.count,
                  packed.indexCount > 0, packed.indexCount <= raw.indices.count - packed.indexStart,
                  (0...Int(UInt16.max)).contains(packed.material) else { throw StaticMeshPackError.invalidMesh }
            let end = packed.indexStart + packed.indexCount
            guard let result = SceneMesh.Submesh(indexRange: packed.indexStart..<end,
                                                 material: .init(rawValue: UInt16(packed.material))) else {
                throw StaticMeshPackError.invalidMesh
            }
            return result
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: raw.indices.values,
                                   materials: materials, submeshes: submeshes,
                                   trianglePolicy: trianglePolicy) else {
            throw StaticMeshPackError.invalidMesh
        }
        return mesh
    }

    private struct PackedColor: Decodable {
        let width: Int
        let height: Int
        let srgbRGBA: String
    }

    private struct PackedLinearTexture: Decodable {
        let width: Int
        let height: Int
        let linearRGBA: String
    }

    private struct PackedMetallicRoughness: Decodable {
        let metallic: Float
        let roughness: Float
    }

    private struct PackedMaterial: Decodable {
        let id: Int
        let linearColor: BoundedJSONArray<Float, LinearColorLimit>
        let baseColor: PackedColor?
        let metallicRoughness: PackedMetallicRoughness?
        let metallicRoughnessMap: PackedLinearTexture?
        let normalMap: PackedLinearTexture?
        let normalScale: Float?
        let emissiveFactor: BoundedJSONArray<Float, LinearColorLimit>?
        let clearcoatFactor: Float?
        let clearcoatRoughnessFactor: Float?
    }

    private struct PackedSubmesh: Decodable {
        let indexStart: Int
        let indexCount: Int
        let material: Int
    }

    private struct Pack: Decodable {
        let version: Int
        let vertices: BoundedJSONArray<BoundedJSONArray<Float, VertexComponentLimit>, VertexCountLimit>
        let indices: BoundedJSONArray<UInt16, IndexCountLimit>
        let linearColor: BoundedJSONArray<Float, LinearColorLimit>?
        let baseColor: PackedColor?
        let metallicRoughness: PackedMetallicRoughness?
        let metallicRoughnessMap: PackedLinearTexture?
        let normalMap: PackedLinearTexture?
        let materials: BoundedJSONArray<PackedMaterial, MaterialCountLimit>?
        let submeshes: BoundedJSONArray<PackedSubmesh, SubmeshCountLimit>?
    }

    private enum VertexComponentLimit: AssetJSONArrayLimit {
        static let maximumCount = 12
    }

    private enum VertexCountLimit: AssetJSONArrayLimit {
        static let maximumCount = SceneMesh.vertexLimit
    }

    private enum IndexCountLimit: AssetJSONArrayLimit {
        static let maximumCount = SceneMesh.indexLimit
    }

    private enum LinearColorLimit: AssetJSONArrayLimit {
        static let maximumCount = 3
    }

    private enum MaterialCountLimit: AssetJSONArrayLimit {
        static let maximumCount = SceneMesh.materialLimit
    }

    private enum SubmeshCountLimit: AssetJSONArrayLimit {
        static let maximumCount = SceneMesh.submeshLimit
    }
}
