/// Schedules optional secondary targets. Always advance the underlying
/// simulation, contact constraints and spring integration on every tick.
public struct SecondaryMotionCadence: Sendable {
    private let fullMetres: Float
    private let reducedMetres: Float
    private let stride: UInt8
    private var remaining: UInt8 = 0
    public private(set) var reduced = false

    public init?(fullMetres: Float, reducedMetres: Float, reducedStride: UInt8) {
        guard fullMetres >= 0, fullMetres < reducedMetres, reducedMetres.isFinite,
              reducedStride >= 2 else { return nil }
        self.fullMetres = fullMetres
        self.reducedMetres = reducedMetres
        stride = reducedStride
    }

    /// Call once per accepted tick. True refreshes the target, false holds
    /// it. Invalid distances return nil without consuming a tick. For a
    /// fractional render sample, advance a copy and discard it.
    public mutating func advance(distanceMetres: Float, cut: Bool = false) -> Bool? {
        guard distanceMetres.isFinite, distanceMetres >= 0 else { return nil }
        let wasReduced = reduced
        reduced = distanceMetres > (wasReduced && !cut ? fullMetres : reducedMetres)
        if !reduced || !wasReduced || cut || remaining == 0 {
            remaining = reduced ? stride - 1 : 0
            return true
        }
        remaining -= 1
        return false
    }
}
