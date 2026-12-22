/// Opt-in feedback for one serial renderer. Keep output size fixed. A nil input
/// means render natively. Supply one completed GPU sample per submitted frame.
public struct AdaptiveResolution: Sendable {
    /// A lower bound on each axis. If no legal reduced extent meets it, stay native.
    public enum MinimumScale: Sendable { case half, threeQuarters }

    public let minimumScale: MinimumScale
    public let budgetMilliseconds: Double
    private var output = SIMD2<Int>(repeating: 0)
    private var level = 0
    private var slow = 0
    private var fast = 0
    private var rejected = false
    private static let quarters = [4, 3, 2]

    public init?(budgetMilliseconds: Double) {
        self.init(budgetMilliseconds: budgetMilliseconds, minimumScale: .half)
    }

    public init?(budgetMilliseconds: Double, minimumScale: MinimumScale) {
        guard budgetMilliseconds.isFinite, budgetMilliseconds > 0 else { return nil }
        self.minimumScale = minimumScale
        self.budgetMilliseconds = budgetMilliseconds
    }

    /// Discard the failed scaler and hold native until resize or explicit reset.
    public mutating func rejectScaler() {
        rejected = true
        level = 0
        slow = 0
        fast = 0
    }

    public mutating func reset() {
        output = .zero
        rejected = false
        level = 0
        slow = 0
        fast = 0
    }

    /// Exact-aspect HDR spatial pass, up to 64 MiB of logical RGBA16F output.
    /// Pressure can veto a quality increase. Missing timing breaks both streaks.
    public mutating func input(width: Int, height: Int, spatialAvailable: Bool,
                               previousGPUTimeMS: Double?, allowIncrease: Bool = true) -> SIMD2<Int>? {
        let size = SIMD2(width, height)
        if size != output {
            reset()
            output = size
            return nil
        }
        guard !rejected, spatialAvailable, (1...4096).contains(width),
              (1...4096).contains(height), width * height <= 8_388_608,
              width.isMultiple(of: 2), height.isMultiple(of: 2) else {
            level = 0
            slow = 0
            fast = 0
            return nil
        }
        let intermediate = width.isMultiple(of: 4) && height.isMultiple(of: 4)
        let higher = intermediate ? max(0, level - 1) : 0
        let ratio = Double(Self.quarters[level]) / Double(Self.quarters[higher])
        if let ms = previousGPUTimeMS, ms.isFinite, ms > 0 {
            slow = ms > budgetMilliseconds ? min(4, slow + 1) : 0
            fast = allowIncrease && level > 0 && ms < budgetMilliseconds * 0.8 * ratio * ratio
                ? fast + 1 : 0
            if slow == 4 {
                let lowest = minimumScale == .half ? 2 : 1
                level = intermediate ? min(lowest, level + 1) : (minimumScale == .half ? 2 : 0)
                slow = 0
            } else if fast == 30 {
                level = higher
                fast = 0
            }
        } else {
            slow = 0
            fast = 0
        }
        guard level > 0 else { return nil }
        let quarter = Self.quarters[level]
        return SIMD2(width * quarter / 4, height * quarter / 4)
    }
}
