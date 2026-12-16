/// Adjust optional rendering work only after resolution stops changing.
/// One instance per serial view. Discard samples from older target generations.
public struct AdaptiveDetail: Sendable {
    public enum Tier: Int, Sendable { case full, balanced, constrained }
    public private(set) var tier = Tier.full
    private var misses = 0
    private var spare = 0
    public init() {}

    public mutating func observe(gpuMS: Double?, budgetMS: Double, atResolutionFloor: Bool,
                                 underPressure: Bool, allowRecovery: Bool) {
        if underPressure {
            tier = .constrained
            misses = 0
            spare = 0
            return
        }
        guard let gpuMS, gpuMS.isFinite, gpuMS > 0, budgetMS.isFinite, budgetMS > 0 else {
            misses = 0
            spare = 0
            return
        }
        misses = atResolutionFloor && gpuMS > budgetMS ? misses + 1 : 0
        spare = allowRecovery && gpuMS < budgetMS * 0.65 ? spare + 1 : 0
        if misses == 4 {
            tier = tier == .full ? .balanced : .constrained
            misses = 0
        } else if spare == 30 {
            tier = tier == .constrained ? .balanced : .full
            spare = 0
        }
    }
}
