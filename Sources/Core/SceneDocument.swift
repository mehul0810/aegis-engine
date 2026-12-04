import Foundation
import simd

/// Errors returned while reading the bounded, data-only scene source format.
public enum SceneDocumentError: Error, Equatable {
    case tooLarge
    case malformed
    case unsupportedVersion(Int)
    case invalidScene
}

/// A source-located issue reported by the bounded scene decoder.
public struct SceneDocumentDecodeIssue: Error, Equatable, Sendable {
    public let code: String
    public let message: String
    public let sourceField: String
    public let viewIdentifiers: [UInt64]?
    public let viewIndex: Int?
    public let viewIdentifier: UInt64?
    public let instanceIndex: Int?
    public let instanceIdentifier: UInt64?
    public let meshIdentifier: UInt64?

    fileprivate let legacyError: SceneDocumentError

    fileprivate init(code: String, message: String, sourceField: String,
                     viewIdentifiers: [UInt64]? = nil, viewIndex: Int? = nil,
                     viewIdentifier: UInt64? = nil, instanceIndex: Int? = nil,
                     instanceIdentifier: UInt64? = nil, meshIdentifier: UInt64? = nil,
                     legacyError: SceneDocumentError) {
        self.code = code
        self.message = message
        self.sourceField = sourceField
        self.viewIdentifiers = viewIdentifiers
        self.viewIndex = viewIndex
        self.viewIdentifier = viewIdentifier
        self.instanceIndex = instanceIndex
        self.instanceIdentifier = instanceIdentifier
        self.meshIdentifier = meshIdentifier
        self.legacyError = legacyError
    }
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
        switch decodeWithDiagnostics(data) {
        case let .success(document):
            return document
        case let .failure(issue):
            throw issue.legacyError
        }
    }

    /// Decodes through the same bounded path as `decode(_:)`, returning stable source fields for authoring tools.
    public static func decodeWithDiagnostics(_ data: Data) -> Result<SceneDocument, SceneDocumentDecodeIssue> {
        do {
            return .success(try decodeValidated(data))
        } catch let failure as DiagnosticFailure {
            return .failure(failure.issue)
        } catch let error as SceneDocumentError {
            return .failure(issue(for: error, sourceField: "$document"))
        } catch {
            return .failure(issue(for: .malformed, sourceField: "$document"))
        }
    }

    private struct DiagnosticFailure: Error {
        let issue: SceneDocumentDecodeIssue
    }

    private static func decodeValidated(_ data: Data) throws -> SceneDocument {
        guard data.count <= maximumEncodedBytes else {
            throw DiagnosticFailure(issue: issue(for: .tooLarge, sourceField: "$scene"))
        }
        do {
            try preflightJSONStructure(data)
        } catch let error as SceneDocumentError {
            throw DiagnosticFailure(issue: issue(for: error, sourceField: "$document"))
        }

        let source: SourceFile
        do {
            source = try JSONDecoder().decode(SourceFile.self, from: data)
        } catch let failure as DiagnosticFailure {
            throw failure
        } catch let error as DecodingError {
            let field = sourceField(for: decodingPath(error))
            throw DiagnosticFailure(issue: SceneDocumentDecodeIssue(
                code: "scene.malformed",
                message: "The scene JSON value at \(field) is missing or has an invalid type.",
                sourceField: field,
                legacyError: .malformed
            ))
        } catch let error as SceneDocumentError {
            throw DiagnosticFailure(issue: issue(for: error, sourceField: "$document"))
        } catch {
            throw DiagnosticFailure(issue: issue(for: .malformed, sourceField: "$document"))
        }
        guard source.schemaVersion == schemaVersion else {
            throw DiagnosticFailure(issue: issue(for: .unsupportedVersion(source.schemaVersion),
                                                 sourceField: "schemaVersion"))
        }

        let views = try source.views.enumerated().map { index, record in
            try makeView(record, index: index)
        }
        let instances = try source.instances.enumerated().map { index, record in
            try makeInstance(record, index: index, sourceViews: source.views)
        }

        var viewIdentifiers = Set<UInt64>()
        for (index, view) in views.enumerated() where !viewIdentifiers.insert(view.identifier.rawValue).inserted {
            let record = source.views[index]
            throw invalidView(record, index: index, field: "identifier",
                              code: "scene.duplicate_view_identifier",
                              message: "View identifier \(view.identifier.rawValue) is duplicated.")
        }
        var instanceIdentifiers = Set<UInt64>()
        for (index, instance) in instances.enumerated()
            where !instanceIdentifiers.insert(instance.identifier.rawValue).inserted {
            let record = source.instances[index]
            throw invalidInstance(record, index: index, sourceViews: source.views,
                                  field: "identifier", code: "scene.duplicate_instance_identifier",
                                  message: "Instance identifier \(instance.identifier.rawValue) is duplicated.")
        }

        let document = SceneDocument(views: views, instances: instances)
        for (viewIndex, view) in views.enumerated() {
            for (instanceIndex, instance) in instances.enumerated() where instance.isVisible(in: view) {
                guard instance.localPosition(in: view, at: 0) != nil else {
                    let record = source.instances[instanceIndex]
                    let selectedViews = views.filter(instance.isVisible(in:)).map { $0.identifier.rawValue }
                    throw DiagnosticFailure(issue: SceneDocumentDecodeIssue(
                        code: "scene.local_offset_exceeded",
                        message: "Visible instance \(instance.identifier.rawValue) is outside view \(view.identifier.rawValue)'s configured local-axis offset budget.",
                        sourceField: "instances[\(instanceIndex)].positionMeters",
                        viewIdentifiers: selectedViews,
                        viewIndex: viewIndex,
                        viewIdentifier: view.identifier.rawValue,
                        instanceIndex: instanceIndex,
                        instanceIdentifier: instance.identifier.rawValue,
                        meshIdentifier: record.meshIdentifier,
                        legacyError: .invalidScene
                    ))
                }
            }
        }
        guard document.makeSnapshot(frameIdentifier: 0) != nil else {
            throw DiagnosticFailure(issue: issue(for: .invalidScene, sourceField: "$document"))
        }
        return document
    }

    private static func issue(for error: SceneDocumentError,
                              sourceField: String) -> SceneDocumentDecodeIssue {
        switch error {
        case .tooLarge:
            return SceneDocumentDecodeIssue(code: "scene.too_large",
                                             message: "The scene file exceeds the 4 MiB input limit.",
                                             sourceField: sourceField, legacyError: error)
        case .malformed:
            return SceneDocumentDecodeIssue(code: "scene.malformed",
                                             message: "The scene is not valid bounded UTF-8 JSON.",
                                             sourceField: sourceField, legacyError: error)
        case let .unsupportedVersion(version):
            return SceneDocumentDecodeIssue(code: "scene.unsupported_version",
                                             message: "Scene schema version \(version) is not supported; expected version 1.",
                                             sourceField: sourceField, legacyError: error)
        case .invalidScene:
            return SceneDocumentDecodeIssue(code: "scene.invalid_structure",
                                             message: "The scene exceeds a structural, count, or snapshot constraint.",
                                             sourceField: sourceField, legacyError: error)
        }
    }

    private static func decodingPath(_ error: DecodingError) -> [any CodingKey] {
        switch error {
        case let .keyNotFound(key, context):
            return context.codingPath + [key]
        case let .typeMismatch(_, context),
             let .valueNotFound(_, context), let .dataCorrupted(context):
            return context.codingPath
        @unknown default:
            return []
        }
    }

    private static func sourceField(for path: [any CodingKey]) -> String {
        var result = ""
        for key in path {
            if let index = key.intValue {
                result += "[\(index)]"
            } else {
                result += result.isEmpty ? key.stringValue : ".\(key.stringValue)"
            }
        }
        return result.isEmpty ? "$document" : result
    }

    private static func invalidView(_ record: ViewRecord, index: Int, field: String,
                                    code: String = "scene.invalid_view",
                                    message: String) -> DiagnosticFailure {
        DiagnosticFailure(issue: SceneDocumentDecodeIssue(
            code: code,
            message: message,
            sourceField: "views[\(index)].\(field)",
            viewIdentifiers: [record.identifier],
            viewIndex: index,
            viewIdentifier: record.identifier,
            legacyError: .invalidScene
        ))
    }

    private static func invalidInstance(_ record: InstanceRecord, index: Int,
                                        sourceViews: [ViewRecord], field: String,
                                        code: String = "scene.invalid_instance",
                                        message: String) -> DiagnosticFailure {
        let visibleViews = sourceViews.filter { $0.visibilityMask & record.visibilityMask != 0 }
            .map(\.identifier)
        return DiagnosticFailure(issue: SceneDocumentDecodeIssue(
            code: code,
            message: message,
            sourceField: "instances[\(index)].\(field)",
            viewIdentifiers: visibleViews,
            instanceIndex: index,
            instanceIdentifier: record.identifier,
            meshIdentifier: record.meshIdentifier,
            legacyError: .invalidScene
        ))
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

    private static func makeView(_ record: ViewRecord, index: Int) throws -> SceneRenderView {
        guard let identifier = SceneRenderIdentifier(rawValue: record.identifier) else {
            throw invalidView(record, index: index, field: "identifier",
                              message: "View identifiers must be greater than zero.")
        }
        guard let cameraPosition = worldPosition(record.camera.positionMeters.values) else {
            throw invalidView(record, index: index, field: "camera.positionMeters",
                              message: "The camera position must be a finite world position.")
        }
        guard let cameraOrientation = orientation(record.camera.orientationXYZW.values) else {
            throw invalidView(record, index: index, field: "camera.orientationXYZW",
                              message: "The camera orientation must be a finite nonzero quaternion.")
        }
        guard let origin = worldPosition(record.worldOriginMeters.values) else {
            throw invalidView(record, index: index, field: "worldOriginMeters",
                              message: "The view origin must be a finite world position.")
        }
        let offsetLimit = record.maximumAxisOffsetMeters
        guard offsetLimit.isFinite, offsetLimit > 0,
              offsetLimit <= Double(Float.greatestFiniteMagnitude) else {
            throw invalidView(record, index: index, field: "maximumAxisOffsetMeters",
                              message: "The maximum local-axis offset must be finite, positive, and representable as Float.")
        }
        guard cameraPosition.relative(to: origin, maximumAxisOffsetMeters: offsetLimit) != nil else {
            throw invalidView(record, index: index, field: "camera.positionMeters",
                              code: "scene.view_camera_out_of_range",
                              message: "The camera position exceeds the view's configured local-axis offset budget.")
        }

        let projectionRecord = record.projection
        guard projectionRecord.verticalFieldOfViewRadians.isFinite,
              projectionRecord.verticalFieldOfViewRadians > 0,
              projectionRecord.verticalFieldOfViewRadians < Float.pi else {
            throw invalidView(record, index: index,
                              field: "projection.verticalFieldOfViewRadians",
                              message: "The vertical field of view must be finite and between zero and pi radians.")
        }
        guard projectionRecord.aspectRatio.isFinite, projectionRecord.aspectRatio > 0 else {
            throw invalidView(record, index: index, field: "projection.aspectRatio",
                              message: "The projection aspect ratio must be finite and positive.")
        }
        guard projectionRecord.nearPlaneMeters.isFinite, projectionRecord.nearPlaneMeters > 0 else {
            throw invalidView(record, index: index, field: "projection.nearPlaneMeters",
                              message: "The projection near plane must be finite and positive.")
        }
        guard projectionRecord.farPlaneMeters.isFinite,
              projectionRecord.farPlaneMeters > projectionRecord.nearPlaneMeters else {
            throw invalidView(record, index: index, field: "projection.farPlaneMeters",
                              message: "The projection far plane must be finite and greater than its near plane.")
        }
        guard let projection = ScenePerspectiveProjection(
            verticalFieldOfViewRadians: projectionRecord.verticalFieldOfViewRadians,
            aspectRatio: projectionRecord.aspectRatio,
            nearPlaneMeters: projectionRecord.nearPlaneMeters,
            farPlaneMeters: projectionRecord.farPlaneMeters
        ) else {
            throw invalidView(record, index: index, field: "projection",
                              message: "The projection settings are invalid.")
        }
        let camera = SceneCameraPose(position: cameraPosition, orientation: cameraOrientation)
        let light: SceneRenderDirectionalLight?
        if let recordLight = record.directionalLight {
            guard let direction = vector3(recordLight.directionTowardLight.values),
                  SceneRenderDirectionalLight(directionTowardLight: direction,
                                              linearColor: SIMD3(repeating: 1), intensity: 1) != nil else {
                throw invalidView(record, index: index, field: "directionalLight.directionTowardLight",
                                  message: "The directional light direction must be finite and nonzero.")
            }
            guard let color = vector3(recordLight.linearColor.values),
                  SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                              linearColor: color, intensity: 1) != nil else {
                throw invalidView(record, index: index, field: "directionalLight.linearColor",
                                  message: "Directional light color channels must be finite values from zero to one.")
            }
            guard SceneRenderDirectionalLight(directionTowardLight: direction, linearColor: color,
                                              intensity: recordLight.intensity) != nil else {
                throw invalidView(record, index: index, field: "directionalLight.intensity",
                                  message: "Directional light intensity must be finite and from zero to 64.")
            }
            light = SceneRenderDirectionalLight(directionTowardLight: direction, linearColor: color,
                                                intensity: recordLight.intensity)
        } else {
            light = nil
        }
        guard let view = SceneRenderView(identifier: identifier,
                                         previousCameraPose: camera,
                                         currentCameraPose: camera,
                                         projection: projection,
                                         worldOrigin: origin,
                                         maximumAxisOffsetMeters: offsetLimit,
                                         visibilityMask: record.visibilityMask,
                                         directionalLight: light) else {
            throw invalidView(record, index: index, field: "views",
                              message: "The view cannot be represented by the scene snapshot contract.")
        }
        return view
    }

    private static func makeInstance(_ record: InstanceRecord, index: Int,
                                     sourceViews: [ViewRecord]) throws -> SceneRenderInstance {
        guard let identifier = SceneRenderIdentifier(rawValue: record.identifier) else {
            throw invalidInstance(record, index: index, sourceViews: sourceViews,
                                  field: "identifier", message: "Instance identifiers must be greater than zero.")
        }
        guard let entityIdentifier = SceneRenderIdentifier(rawValue: record.entityIdentifier) else {
            throw invalidInstance(record, index: index, sourceViews: sourceViews,
                                  field: "entityIdentifier", message: "Entity identifiers must be greater than zero.")
        }
        guard let meshIdentifier = SceneRenderIdentifier(rawValue: record.meshIdentifier) else {
            throw invalidInstance(record, index: index, sourceViews: sourceViews,
                                  field: "meshIdentifier", message: "Mesh identifiers must be greater than zero.")
        }
        guard let position = worldPosition(record.positionMeters.values) else {
            throw invalidInstance(record, index: index, sourceViews: sourceViews,
                                  field: "positionMeters", message: "Instance positions must be finite world positions.")
        }
        guard let orientation = orientation(record.orientationXYZW.values) else {
            throw invalidInstance(record, index: index, sourceViews: sourceViews,
                                  field: "orientationXYZW", message: "Instance orientations must be finite nonzero quaternions.")
        }
        guard let scale = vector3(record.scale.values),
              let pose = SceneRenderPose(position: position, orientation: orientation, scale: scale) else {
            throw invalidInstance(record, index: index, sourceViews: sourceViews,
                                  field: "scale", message: "Instance scale components must be finite and within the supported bounds.")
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
                throw DiagnosticFailure(issue: issue(for: .invalidScene,
                                                     sourceField: sourceField(for: container.codingPath)))
            }
        }

        var values: [Element] = []
        if let count = container.count {
            values.reserveCapacity(count)
        }
        while !container.isAtEnd {
            guard values.count < maximumCount else {
                throw DiagnosticFailure(issue: issue(for: .invalidScene,
                                                     sourceField: sourceField(for: container.codingPath)))
            }
            values.append(try container.decode(Element.self))
        }
        guard (minimumCount...maximumCount).contains(values.count) else {
            throw DiagnosticFailure(issue: issue(for: .invalidScene,
                                                 sourceField: sourceField(for: container.codingPath)))
        }
        return values
    }
}
