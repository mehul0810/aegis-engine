/// Predict first entry along a game-selected straight segment. Discovery, visibility,
/// required residents and the prediction horizon remain consumer-owned.
public enum SectorPrediction {
    public enum Failure: Error { case invalidBudget, duplicateIdentity, unrepresentable }
    public static let maximumCandidates = 256

    /// The returned order can be passed to WorldSectorStream.update as optional requests.
    /// The caller still applies the shared pressure grant and protects required residents.
    public static func ordered(_ candidates: [WorldSectorManifest], from start: WorldPosition,
                               to end: WorldPosition, maximumCount: Int, maximumBytes: Int) throws
        -> [WorldSectorManifest] {
        guard candidates.count <= maximumCandidates, (0...maximumCandidates).contains(maximumCount),
              maximumBytes >= 0 else { throw Failure.invalidBudget }
        var visited = Set<UInt64>()
        var hits: [(time: Double, sector: WorldSectorManifest)] = []
        let direction = end.meters - start.meters
        guard (0..<3).allSatisfy({ direction[$0].isFinite }) else { throw Failure.unrepresentable }
        sectorLoop: for sector in candidates {
            guard visited.insert(sector.sectorID).inserted else { throw Failure.duplicateIdentity }
            let startLocal = start.meters - sector.origin.meters
            var enter = 0.0
            var leave = 1.0
            for axis in 0..<3 {
                let low = sector.localBounds.minimum[axis] - startLocal[axis]
                let high = sector.localBounds.maximum[axis] - startLocal[axis]
                guard low.isFinite, high.isFinite else { throw Failure.unrepresentable }
                if direction[axis] == 0 {
                    if low > 0 || high < 0 { continue sectorLoop }
                } else {
                    let a = low / direction[axis]
                    let b = high / direction[axis]
                    enter = max(enter, min(a, b))
                    leave = min(leave, max(a, b))
                    if enter > leave { continue sectorLoop }
                }
            }
            hits.append((enter, sector))
        }
        hits.sort { ($0.time, $0.sector.sectorID) < ($1.time, $1.sector.sectorID) }
        var remaining = maximumBytes
        var result: [WorldSectorManifest] = []
        for hit in hits where hit.sector.residentBytes <= remaining {
            guard result.count < maximumCount else { break }
            result.append(hit.sector)
            remaining -= hit.sector.residentBytes
        }
        return result
    }
}
