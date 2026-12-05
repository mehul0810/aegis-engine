/// A game-assigned cell key. Its meaning and world extent belong to the consuming game.
struct EntityCellID: Hashable, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// Whether an entity participates in the active-cell query.
enum EntityActivation: Equatable, Sendable {
    case active
    case dormant
}

/// A point-in-time transform returned by an active-cell query.
struct EntityTransformSnapshot: Equatable, Sendable {
    let entity: EntityHandle
    let transform: SceneRenderPose
}

/// The number of cell members examined and active entities returned by one query.
struct EntityCellQueryResult: Equatable, Sendable {
    let candidatesExamined: Int
    let activeEntities: [EntityTransformSnapshot]
}
