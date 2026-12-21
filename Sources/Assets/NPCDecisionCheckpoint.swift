import AegisCore
import Foundation

/// Versioned navigation subrecord for a game-owned simulation payload.
/// Pair with the same tick's world-page knowledge. The caller owns content
/// identity, roster checks, integrity and the budget for route reconstruction.
public enum NPCDecisionCheckpoint {
    public enum Failure: Error { case invalid }
    private static let magic = Data("AEGNPC01".utf8)
    private static let header = 48
    private static let stride = 32
    public static let maximumBytes = header + 64 * stride

    private static func validate(_ route: NPCDecision.NavigationProgress) throws {
        let limit = WalkabilityTile.maximumCellCount
        let width = max(route.start.x, route.goal.x)
        let height = max(route.start.y, route.goal.y)
        guard min(route.start.x, route.goal.x) >= 0, min(route.start.y, route.goal.y) >= 0,
              width < limit, height < limit, width + 1 <= limit / (height + 1)
        else { throw Failure.invalid }
        if let count = route.pendingExpansions {
            guard count > 0, count < UInt(limit), route.start != route.goal else { throw Failure.invalid }
        }
    }

    public static func encode(_ progress: NPCDecisionBatch.Progress, contentID: UInt64) throws -> Data {
        guard progress.actors.count <= 64 else { throw Failure.invalid }
        var data = magic
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        put(contentID)
        put(progress.tick)
        put(UInt64(progress.actors.count))
        put(UInt64((progress.precheckReachability ? 1 : 0) | (progress.lastServed == nil ? 0 : 2)))
        put(progress.lastServed ?? 0)
        for actor in progress.actors {
            put(actor.id)
            guard let route = actor.navigation else {
                data.append(Data(count: stride - 8))
                continue
            }
            try validate(route)
            put(route.revision)
            for cell in [route.start, route.goal] {
                put(UInt16(cell.x))
                put(UInt16(cell.y))
            }
            // Zero means absent, one means a complete path.
            put(UInt64(route.pendingExpansions ?? 0) + 1)
        }
        return data
    }

    /// Checks framing and identity. Rebuild with NPCDecisionBatch(resuming:...)
    /// to validate reachability and remaining work against the original grids.
    public static func decode(_ data: Data, contentID: UInt64, tick: UInt64) throws -> NPCDecisionBatch.Progress {
        guard (header...maximumBytes).contains(data.count), data.starts(with: magic) else {
            throw Failure.invalid
        }
        return try data.withUnsafeBytes { bytes in
            var offset = magic.count
            func read<T: FixedWidthInteger>(_ type: T.Type) -> T {
                defer { offset += MemoryLayout<T>.size }
                return T(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: T.self))
            }
            guard read(UInt64.self) == contentID, read(UInt64.self) == tick else { throw Failure.invalid }
            let count = read(UInt64.self)
            let flags = read(UInt64.self)
            let cursor = read(UInt64.self)
            guard count <= 64, data.count == header + Int(count) * stride,
                  flags < 4, flags & 2 != 0 || cursor == 0 else { throw Failure.invalid }
            var actors = [NPCDecisionBatch.Progress.Actor]()
            for _ in 0..<count {
                let id = read(UInt64.self)
                let revision = read(UInt64.self)
                func cell() -> NPCDecision.Cell { [Int(read(UInt16.self)), Int(read(UInt16.self))] }
                let start = cell()
                let goal = cell()
                let state = read(UInt64.self)
                if state == 0 {
                    guard revision == 0, start == .zero, goal == .zero else { throw Failure.invalid }
                    actors.append(.init(id: id, navigation: nil))
                } else {
                    let route = NPCDecision.NavigationProgress(revision: revision, start: start, goal: goal,
                        pendingExpansions: state == 1 ? nil : UInt(state - 1))
                    try validate(route)
                    actors.append(.init(id: id, navigation: route))
                }
            }
            guard let progress = NPCDecisionBatch.Progress(tick: tick, lastServed: flags & 2 == 0 ? nil : cursor,
                precheckReachability: flags & 1 != 0, actors: actors) else { throw Failure.invalid }
            return progress
        }
    }
}
