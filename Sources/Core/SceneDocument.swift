import Foundation
import simd

/// Errors returned while reading the bounded, data-only scene source format.
public enum SceneDocumentError: Error, Equatable {
    case tooLarge
    case malformed
    case unsupportedVersion(Int)
    case invalidScene
}

/// A versioned, data-only static scene source that resolves into the renderer-neutral Core contract.
///
/// The document owns no mesh data or assets. Mesh identifiers remain game-owned and must be resolved
/// by the consuming game before submission. The format accepts no file paths, scripts, or URLs.
public struct SceneDocument: Equatable, Sendable {
    public static let schemaVersion = 1
    public static let maximumEncodedBytes = 4 * 1024 * 1024
    public static let maximumViewCount = 16
    public static let maximumInstanceCount = 4_096
    public static let maximumLogicalBytes = 16 * 1024 * 1024
    private static let maximumJSONDepth = 8
    private static let maximumJSONArrayWidth = maximumInstanceCount
    private static let maximumJSONObjectMemberCount = 32
    private static let maximumJSONStructureItems = 100_000

    public let views: [SceneRenderView]
    public let instances: [SceneRenderInstance]

    private init(views: [SceneRenderView], instances: [SceneRenderInstance]) {
        self.views = views
        self.instances = instances
    }

    /// Decodes one UTF-8 JSON scene document after enforcing its input budget.
    public static func decode(_ data: Data) throws -> SceneDocument {
        guard data.count <= maximumEncodedBytes else { throw SceneDocumentError.tooLarge }
        try preflightJSONStructure(data)

        let source: SourceFile
        do {
            source = try JSONDecoder().decode(SourceFile.self, from: data)
        } catch let error as SceneDocumentError {
            throw error
        } catch {
            throw SceneDocumentError.malformed
        }
        guard source.schemaVersion == schemaVersion else {
            throw SceneDocumentError.unsupportedVersion(source.schemaVersion)
        }
        guard (1...maximumViewCount).contains(source.views.count),
              source.instances.count <= maximumInstanceCount else {
            throw SceneDocumentError.invalidScene
        }

        let views = try source.views.map(makeView)
        let instances = try source.instances.map(makeInstance)
        let document = SceneDocument(views: views, instances: instances)
        guard let snapshot = document.makeSnapshot(frameIdentifier: 0),
              snapshot.views.allSatisfy({ view in
                  snapshot.instances.allSatisfy { instance in
                      !instance.isVisible(in: view)
                          || instance.localPosition(in: view, at: 0) != nil
                  }
              }) else {
            throw SceneDocumentError.invalidScene
        }
        return document
    }

    private enum JSONContainer {
        case object(memberCount: Int, expectingKey: Bool)
        case array(elementCount: Int, expectingElement: Bool)
    }

    private static func preflightJSONStructure(_ data: Data) throws {
        guard hasValidUTF8Encoding(data) else { throw SceneDocumentError.malformed }
        var containers: [JSONContainer] = []
        containers.reserveCapacity(maximumJSONDepth)
        var insideString = false
        var escaped = false
        var structureItems = 0
        for byte in data {
            if insideString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    insideString = false
                }
                continue
            }
            switch byte {
            case 0x22:
                if case .object(let count, true)? = containers.last {
                    guard count < maximumJSONObjectMemberCount else { throw SceneDocumentError.invalidScene }
                    try addStructureItem(&structureItems)
                    containers[containers.count - 1] = .object(memberCount: count + 1, expectingKey: false)
                } else {
                    try countArrayElement(in: &containers, structureItems: &structureItems)
                }
                insideString = true
            case 0x7B, 0x5B:
                try countArrayElement(in: &containers, structureItems: &structureItems)
                guard containers.count < maximumJSONDepth else { throw SceneDocumentError.malformed }
                if byte == 0x7B {
                    containers.append(.object(memberCount: 0, expectingKey: true))
                } else {
                    containers.append(.array(elementCount: 0, expectingElement: true))
                }
            case 0x7D, 0x5D:
                guard let container = containers.popLast() else { throw SceneDocumentError.malformed }
                if byte == 0x7D {
                    guard case .object = container else { throw SceneDocumentError.malformed }
                } else {
                    guard case .array = container else { throw SceneDocumentError.malformed }
                }
            case 0x2C:
                guard let last = containers.indices.last else { continue }
                switch containers[last] {
                case let .object(count, expectingKey):
                    if !expectingKey { containers[last] = .object(memberCount: count, expectingKey: true) }
                case let .array(count, expectingElement):
                    if !expectingElement {
                        containers[last] = .array(elementCount: count, expectingElement: true)
                    }
                }
            case 0x20, 0x09, 0x0A, 0x0D, 0x3A:
                continue
            default:
                try countArrayElement(in: &containers, structureItems: &structureItems)
            }
        }
        guard containers.isEmpty, !insideString else { throw SceneDocumentError.malformed }
    }

    private static func hasValidUTF8Encoding(_ data: Data) -> Bool {
        var continuationCount = 0
        var scalar: UInt32 = 0
        var minimumScalar: UInt32 = 0

        for byte in data {
            if byte == 0 { return false }
            if continuationCount == 0 {
                switch byte {
                case 0x00...0x7F:
                    continue
                case 0xC2...0xDF:
                    continuationCount = 1
                    scalar = UInt32(byte & 0x1F)
                    minimumScalar = 0x80
                case 0xE0...0xEF:
                    continuationCount = 2
                    scalar = UInt32(byte & 0x0F)
                    minimumScalar = 0x800
                case 0xF0...0xF4:
                    continuationCount = 3
                    scalar = UInt32(byte & 0x07)
                    minimumScalar = 0x1_0000
                default:
                    return false
                }
            } else {
                guard (0x80...0xBF).contains(byte) else { return false }
                scalar = (scalar << 6) | UInt32(byte & 0x3F)
                continuationCount -= 1
                if continuationCount == 0 {
                    guard scalar >= minimumScalar,
                          scalar <= 0x10_FFFF,
                          !(0xD800...0xDFFF).contains(scalar) else { return false }
                }
            }
        }
        return continuationCount == 0
    }

    private static func countArrayElement(in containers: inout [JSONContainer],
                                          structureItems: inout Int) throws {
        guard let index = containers.indices.last,
              case .array(let count, true) = containers[index] else { return }
        guard count < maximumJSONArrayWidth else { throw SceneDocumentError.invalidScene }
        try addStructureItem(&structureItems)
        containers[index] = .array(elementCount: count + 1, expectingElement: false)
    }

    private static func addStructureItem(_ count: inout Int) throws {
        guard count < maximumJSONStructureItems else { throw SceneDocumentError.invalidScene }
        count += 1
    }

    /// Creates one static frame. The game supplies the frame ID and interpolation alpha.
    public func makeSnapshot(frameIdentifier: UInt64,
                             interpolationAlpha: Float = 0) -> RenderSceneSnapshot? {
        guard let budget = SceneRenderSnapshotBudget(
            maximumViews: Self.maximumViewCount,
            maximumInstances: Self.maximumInstanceCount,
            maximumLogicalBytes: Self.maximumLogicalBytes
        ) else { return nil }
        return RenderSceneSnapshot(frameIdentifier: frameIdentifier,
                                   interpolationAlpha: interpolationAlpha,
                                   views: views,
                                   instances: instances,
                                   budget: budget)
    }

    private static func makeView(_ record: ViewRecord) throws -> SceneRenderView {
        guard let identifier = SceneRenderIdentifier(rawValue: record.identifier),
              let cameraPosition = worldPosition(record.camera.positionMeters.values),
              let cameraOrientation = orientation(record.camera.orientationXYZW.values),
              let origin = worldPosition(record.worldOriginMeters.values),
              let projection = ScenePerspectiveProjection(
                verticalFieldOfViewRadians: record.projection.verticalFieldOfViewRadians,
                aspectRatio: record.projection.aspectRatio,
                nearPlaneMeters: record.projection.nearPlaneMeters,
                farPlaneMeters: record.projection.farPlaneMeters
              ) else {
            throw SceneDocumentError.invalidScene
        }
        let camera = SceneCameraPose(position: cameraPosition, orientation: cameraOrientation)
        let light: SceneRenderDirectionalLight?
        if let recordLight = record.directionalLight {
            guard let direction = vector3(recordLight.directionTowardLight.values),
                  let color = vector3(recordLight.linearColor.values),
                  let decoded = SceneRenderDirectionalLight(directionTowardLight: direction,
                                                           linearColor: color,
                                                           intensity: recordLight.intensity) else {
                throw SceneDocumentError.invalidScene
            }
            light = decoded
        } else {
            light = nil
        }
        guard let view = SceneRenderView(identifier: identifier,
                                         previousCameraPose: camera,
                                         currentCameraPose: camera,
                                         projection: projection,
                                         worldOrigin: origin,
                                         maximumAxisOffsetMeters: record.maximumAxisOffsetMeters,
                                         visibilityMask: record.visibilityMask,
                                         directionalLight: light) else {
            throw SceneDocumentError.invalidScene
        }
        return view
    }

    private static func makeInstance(_ record: InstanceRecord) throws -> SceneRenderInstance {
        guard let identifier = SceneRenderIdentifier(rawValue: record.identifier),
              let entityIdentifier = SceneRenderIdentifier(rawValue: record.entityIdentifier),
              let meshIdentifier = SceneRenderIdentifier(rawValue: record.meshIdentifier),
              let position = worldPosition(record.positionMeters.values),
              let orientation = orientation(record.orientationXYZW.values),
              let scale = vector3(record.scale.values),
              let pose = SceneRenderPose(position: position, orientation: orientation, scale: scale) else {
            throw SceneDocumentError.invalidScene
        }
        return SceneRenderInstance(identifier: identifier,
                                   entityIdentifier: entityIdentifier,
                                   meshIdentifier: meshIdentifier,
                                   previousPose: pose,
                                   currentPose: pose,
                                   visibilityMask: record.visibilityMask)
    }

    private static func worldPosition(_ value: SIMD3<Double>) -> WorldPosition? {
        WorldPosition(meters: value)
    }

    private static func orientation(_ value: SIMD4<Float>) -> SceneRenderOrientation? {
        SceneRenderOrientation(xyzw: value)
    }

    private static func vector3(_ value: SIMD3<Float>) -> SIMD3<Float>? {
        guard value.x.isFinite, value.y.isFinite, value.z.isFinite else { return nil }
        return value
    }

    private struct SourceFile: Decodable {
        let schemaVersion: Int
        let views: [ViewRecord]
        let instances: [InstanceRecord]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, views, instances
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            views = try container.decode(ViewList.self, forKey: .views).values
            instances = try container.decode(InstanceList.self, forKey: .instances).values
        }
    }

    private struct ViewList: Decodable {
        let values: [ViewRecord]

        init(from decoder: Decoder) throws {
            values = try SceneDocument.decodeArray(from: decoder,
                                                   maximumCount: maximumViewCount,
                                                   minimumCount: 1)
        }
    }

    private struct InstanceList: Decodable {
        let values: [InstanceRecord]

        init(from decoder: Decoder) throws {
            values = try SceneDocument.decodeArray(from: decoder,
                                                   maximumCount: maximumInstanceCount)
        }
    }

    private struct ViewRecord: Decodable {
        let identifier: UInt64
        let camera: CameraRecord
        let projection: ProjectionRecord
        let worldOriginMeters: Double3
        let maximumAxisOffsetMeters: Double
        let visibilityMask: UInt64
        let directionalLight: DirectionalLightRecord?
    }

    private struct CameraRecord: Decodable {
        let positionMeters: Double3
        let orientationXYZW: Float4
    }

    private struct ProjectionRecord: Decodable {
        let verticalFieldOfViewRadians: Float
        let aspectRatio: Float
        let nearPlaneMeters: Float
        let farPlaneMeters: Float
    }

    private struct DirectionalLightRecord: Decodable {
        let directionTowardLight: Float3
        let linearColor: Float3
        let intensity: Float
    }

    private struct InstanceRecord: Decodable {
        let identifier: UInt64
        let entityIdentifier: UInt64
        let meshIdentifier: UInt64
        let positionMeters: Double3
        let orientationXYZW: Float4
        let scale: Float3
        let visibilityMask: UInt64
    }

    private struct Double3: Decodable {
        let values: SIMD3<Double>

        init(from decoder: Decoder) throws {
            let components: [Double] = try SceneDocument.decodeArray(from: decoder,
                                                                     maximumCount: 3, minimumCount: 3)
            values = SIMD3<Double>(components[0], components[1], components[2])
        }
    }

    private struct Float3: Decodable {
        let values: SIMD3<Float>

        init(from decoder: Decoder) throws {
            let components: [Float] = try SceneDocument.decodeArray(from: decoder,
                                                                    maximumCount: 3, minimumCount: 3)
            values = SIMD3<Float>(components[0], components[1], components[2])
        }
    }

    private struct Float4: Decodable {
        let values: SIMD4<Float>

        init(from decoder: Decoder) throws {
            let components: [Float] = try SceneDocument.decodeArray(from: decoder,
                                                                    maximumCount: 4, minimumCount: 4)
            values = SIMD4<Float>(components[0], components[1], components[2], components[3])
        }
    }

    private static func decodeArray<Element: Decodable>(
        from decoder: Decoder,
        maximumCount: Int,
        minimumCount: Int = 0
    ) throws -> [Element] {
        var container = try decoder.unkeyedContainer()
        if let count = container.count {
            guard (minimumCount...maximumCount).contains(count) else {
                throw SceneDocumentError.invalidScene
            }
        }

        var values: [Element] = []
        if let count = container.count {
            values.reserveCapacity(count)
        }
        while !container.isAtEnd {
            guard values.count < maximumCount else { throw SceneDocumentError.invalidScene }
            values.append(try container.decode(Element.self))
        }
        guard (minimumCount...maximumCount).contains(values.count) else {
            throw SceneDocumentError.invalidScene
        }
        return values
    }
}
