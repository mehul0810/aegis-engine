import AegisCore
import simd

/// The argument budget is enforced before either parser receives tokens.
/// Only explicit CLI arguments supply paths. Scene files cannot include other files.
private struct CompositionTokens {
    private var remaining: ArraySlice<String>
    private var copyIDs = Set<UInt32>()
    static let invalid = CLIUsageError.invalid("Invalid or repeated composition argument. See aegis-scene --help.")

    init(_ tokens: ArraySlice<String>) {
        remaining = tokens
    }

    var hasMore: Bool { !remaining.isEmpty }

    mutating func take(_ flag: String) -> Bool {
        guard remaining.first == flag else { return false }
        remaining.removeFirst()
        return true
    }

    mutating func path() throws -> String {
        guard let path = remaining.popFirst(), !path.isEmpty else { throw Self.invalid }
        return path
    }

    mutating func number<T: LosslessStringConvertible>() throws -> T {
        guard let token = remaining.popFirst(), token.utf8.count <= 64, let value = T(token) else {
            throw Self.invalid
        }
        return value
    }

    mutating func pose() throws -> SceneRenderPose {
        let xyz = try SIMD3<Double>(number(), number(), number())
        let xyzw = try SIMD4<Float>(number(), number(), number(), number())
        let scale: Float = try number()
        guard let position = WorldPosition(meters: xyz),
              let orientation = SceneRenderOrientation(xyzw: xyzw),
              let value = SceneRenderPose(position: position, orientation: orientation,
                                          scale: SIMD3(repeating: scale)) else { throw Self.invalid }
        return value
    }

    mutating func parents() throws -> [UInt64: UInt64] {
        var result = [UInt64: UInt64]()
        while take("--parent") {
            let child: UInt64 = try number()
            guard result.count < 64, result[child] == nil else { throw Self.invalid }
            result[child] = try number()
        }
        return result
    }

    mutating func copyID() throws -> UInt32 {
        guard take("--copy"), copyIDs.count < 256 else { throw Self.invalid }
        let copy: UInt32 = try number()
        guard copy != 0, copyIDs.insert(copy).inserted else {
            throw CLIUsageError.invalid("Copy IDs must be unique and nonzero.")
        }
        return copy
    }

    mutating func overrides() throws -> (meshes: [UInt64: UInt64], poses: [UInt64: SceneRenderPose]) {
        var meshes = [UInt64: UInt64]()
        var poses = [UInt64: SceneRenderPose]()
        while let option = remaining.first, option != "--copy" {
            remaining.removeFirst()
            let node: UInt64 = try number()
            switch option {
            case "--mesh" where meshes[node] == nil && meshes.count < 64:
                meshes[node] = try number()
            case "--pose" where poses[node] == nil && poses.count < 64:
                poses[node] = try pose()
            default: throw Self.invalid
            }
        }
        return (meshes, poses)
    }
}

struct Composition {
    let parents: [UInt64: UInt64]
    private(set) var placements = [SeededSceneV1.Placement]()
    private(set) var meshes = Set<UInt64>()

    init(_ arguments: ArraySlice<String>) throws {
        var tokens = CompositionTokens(arguments)
        parents = try tokens.parents()
        while tokens.hasMore {
            let copy = try tokens.copyID()
            let jitter: UInt16 = try tokens.number()
            let root = try tokens.pose()
            let changes = try tokens.overrides()
            meshes.formUnion(changes.meshes.values)
            placements.append(try .init(copy: copy, root: root, jitterCentimeters: jitter,
                                        meshOverrides: changes.meshes, poseOverrides: changes.poses))
        }
        guard !placements.isEmpty else { throw CompositionTokens.invalid }
    }
}

struct HierarchyComposition {
    struct Source {
        let id: UInt64
        let revision: UInt64
        let path: String
        let parents: [UInt64: UInt64]
    }

    private(set) var sources = [Source]()
    private(set) var placements = [ScenePrefabHierarchyV1.Placement]()
    private(set) var meshOverrides = [UInt64: Set<UInt64>]()

    init(_ arguments: ArraySlice<String>) throws {
        var tokens = CompositionTokens(arguments)
        var known = Set<UInt64>()
        while tokens.take("--template") {
            let id: UInt64 = try tokens.number()
            let revision: UInt64 = try tokens.number()
            guard sources.count < 64, id != 0, revision != 0, known.insert(id).inserted else {
                throw CLIUsageError.invalid("Use up to 64 distinct nonzero template IDs with nonzero revisions.")
            }
            sources.append(try Source(id: id, revision: revision, path: tokens.path(), parents: tokens.parents()))
        }
        while tokens.hasMore {
            let copy = try tokens.copyID()
            let template: UInt64 = try tokens.number()
            guard known.contains(template) else { throw ScenePrefabHierarchyV1.Failure.unknownTemplate(copy: copy) }
            let root = try tokens.pose()
            let attachment: ScenePrefabHierarchyV1.Attachment?
            if tokens.take("--attach") {
                attachment = try .init(parentCopy: tokens.number(), parentNode: tokens.number())
            } else {
                attachment = nil
            }
            let changes = try tokens.overrides()
            meshOverrides[template, default: []].formUnion(changes.meshes.values)
            placements.append(try .init(copy: copy, templateID: template, root: root, attachment: attachment,
                                        meshOverrides: changes.meshes, poseOverrides: changes.poses))
        }
        guard !placements.isEmpty, known == Set(placements.map(\.templateID)) else {
            throw CLIUsageError.invalid("Place at least one copy of every template.")
        }
    }
}
