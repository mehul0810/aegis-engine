import Dispatch

/// Opt-in feedback for one serial renderer. Keep output size fixed. A nil input
/// means render natively. Supply one completed GPU sample per submitted frame.
public struct AdaptiveResolution: Sendable {
    /// A lower bound on each axis. If no legal reduced extent meets it, stay native.
    public enum MinimumScale: Sendable { case half, threeQuarters }

    public enum Tier: Sendable {
        case quality, balanced
        public var size: SIMD2<Int> {
            self == .quality ? SIMD2(2560, 1440) : SIMD2(1920, 1080)
        }
    }

    public enum Profile: Sendable {
        case automatic(minimumScale: MinimumScale)
        /// Native-first output-relative ladder: 2/3 when exact, otherwise 3/4
        /// when exact, then half. Existing automatic profiles are unchanged.
        case adaptiveOutput
        case reconstructed4K(initial: Tier)
    }

    package static let minimumDwellSeconds = 5.0
    package static let maximumTransitions = 36
    public let profile: Profile
    private var entered: Double?
    private var transitions = 0
    private var suspendedLevel: Int?
    private var automaticRetryAfter: Double?
    private var adaptiveSizes: [SIMD2<Int>] = []
    private var lastAdaptiveUptime: Double?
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
        self.init(budgetMilliseconds: budgetMilliseconds, profile: .automatic(minimumScale: minimumScale))
    }

    public init?(budgetMilliseconds: Double, profile: Profile) {
        guard budgetMilliseconds.isFinite, budgetMilliseconds > 0 else { return nil }
        self.profile = profile
        switch profile {
        case .automatic(let floor): minimumScale = floor
        case .reconstructed4K, .adaptiveOutput: minimumScale = .half
        }
        self.budgetMilliseconds = budgetMilliseconds
    }

    /// Apply to the last committed tier after a replacement generation failed.
    /// Retain its switch count and require a fresh dwell and timing streak.
    package mutating func deferReplacement(
        uptime: Double = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
    ) {
        guard uptime.isFinite, uptime >= 0 else { return }
        switch profile {
        case .reconstructed4K:
            guard let entered else { return }
            let retryStart = max(entered, uptime, lastAdaptiveUptime ?? uptime)
            self.entered = retryStart
            lastAdaptiveUptime = retryStart
        case .automatic, .adaptiveOutput:
            // Keep the last admitted extent; avoid reallocation every
            // few over-budget frames when a replacement cannot fit.
            let retry = uptime + Self.minimumDwellSeconds
            guard retry.isFinite, retry > uptime else { return }
            automaticRetryAfter = max(automaticRetryAfter ?? retry, retry)
        }
        fast = 0
        slow = 0
    }

    /// Discard the failed scaler and hold native until resize or explicit reset.
    public mutating func rejectScaler() {
        suspendedLevel = nil
        automaticRetryAfter = nil
        rejected = true
        level = 0
        slow = 0
        fast = 0
    }

    public mutating func reset() {
        entered = nil
        transitions = 0
        suspendedLevel = nil
        automaticRetryAfter = nil
        adaptiveSizes = []
        lastAdaptiveUptime = nil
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
        input(width: width, height: height, spatialAvailable: spatialAvailable,
              previousGPUTimeMS: previousGPUTimeMS, allowIncrease: allowIncrease,
              uptime: Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
    }

    package mutating func input(width: Int, height: Int, spatialAvailable: Bool,
                                previousGPUTimeMS: Double?, allowIncrease: Bool = true,
                                uptime: @autoclosure () -> Double) -> SIMD2<Int>? {
        let size = SIMD2(width, height)
        if case .reconstructed4K(let initial) = profile {
            return reconstructed(size, initial, spatialAvailable, previousGPUTimeMS, allowIncrease, uptime())
        }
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
        if case .adaptiveOutput = profile {
            // Guard the caller's time source, and never consume a backwards
            // timestamp or time from another output generation.
            let now = uptime()
            guard now.isFinite, now >= 0, lastAdaptiveUptime.map({ now >= $0 }) ?? true else {
                slow = 0; fast = 0
                return level == 0 ? nil : adaptiveSizes[level]
            }
            lastAdaptiveUptime = now
            if adaptiveSizes.isEmpty { adaptiveSizes = adaptiveTiers(width: width, height: height) }
            let tiers = adaptiveSizes
            let higher = max(0, level - 1)
            let ratio = Double(tiers[level].x) / Double(tiers[higher].x)
            let retryReady = automaticRetryAfter.map { now >= $0 } ?? true
            if retryReady { automaticRetryAfter = nil }
            let canSwitch = retryReady && transitions < Self.maximumTransitions
                && (entered.map { now - $0 >= Self.minimumDwellSeconds } ?? true)
            let old = level
            update(previousGPUTimeMS, allowIncrease, higher: higher, ratio: ratio,
                   lower: min(tiers.count - 1, level + 1), canSwitch: canSwitch)
            if old != level { entered = now; transitions += 1; slow = 0; fast = 0 }
            return level == 0 ? nil : tiers[level]
        }
        let intermediate = width.isMultiple(of: 4) && height.isMultiple(of: 4)
        let higher = intermediate ? max(0, level - 1) : 0
        let ratio = Double(Self.quarters[level]) / Double(Self.quarters[higher])
        let lowest = minimumScale == .half ? 2 : 1
        var canSwitch = true
        if let retryAfter = automaticRetryAfter {
            let now = uptime()
            canSwitch = now.isFinite && now >= retryAfter
            if canSwitch { automaticRetryAfter = nil }
        }
        update(previousGPUTimeMS, allowIncrease, higher: higher, ratio: ratio,
               lower: intermediate ? min(lowest, level + 1) : (minimumScale == .half ? 2 : 0),
               canSwitch: canSwitch)
        guard level > 0 else { return nil }
        let quarter = Self.quarters[level]
        return SIMD2(width * quarter / 4, height * quarter / 4)
    }

    private func adaptiveTiers(width: Int, height: Int) -> [SIMD2<Int>] {
        var tiers = [SIMD2(width, height)]
        if width.isMultiple(of: 3) && height.isMultiple(of: 3) {
            tiers.append(SIMD2(width * 2 / 3, height * 2 / 3))
        } else if width.isMultiple(of: 4) && height.isMultiple(of: 4) {
            tiers.append(SIMD2(width * 3 / 4, height * 3 / 4))
        }
        tiers.append(SIMD2(width / 2, height / 2))
        return tiers
    }

    private mutating func reconstructed(_ size: SIMD2<Int>, _ initial: Tier, _ available: Bool,
                                        _ ms: Double?, _ allowIncrease: Bool, _ now: Double) -> SIMD2<Int>? {
        if size != output {
            reset()
            output = size
        }
        let current = now.isFinite && now >= 0 && (lastAdaptiveUptime.map { now >= $0 } ?? true)
        if current { lastAdaptiveUptime = now }
        guard size == SIMD2(3840, 2160), available, !rejected, now.isFinite, now >= 0 else {
            // Losing the scaler invalidates timing, not the last admitted tier.
            if entered != nil && !rejected { suspendedLevel = level }
            entered = nil
            slow = 0
            fast = 0
            return nil
        }
        // Several retired frames may share an observation time. Older observations
        // cannot complete a timing streak or resume a suspended scaler.
        guard current else {
            slow = 0
            fast = 0
            guard entered != nil else { return nil }
            return level == 0 ? Tier.quality.size : Tier.balanced.size
        }
        if let start = entered {
            let old = level
            update(ms, allowIncrease, higher: 0, ratio: 0.75, lower: 1,
                   canSwitch: transitions < Self.maximumTransitions && now - start >= Self.minimumDwellSeconds)
            if old != level {
                transitions += 1
                entered = now
            }
        } else {
            entered = now
            level = suspendedLevel ?? (initial == .quality ? 0 : 1)
            suspendedLevel = nil
        }
        return level == 0 ? Tier.quality.size : Tier.balanced.size
    }

    private mutating func update(_ ms: Double?, _ allowIncrease: Bool, higher: Int,
                                 ratio: Double, lower: Int, canSwitch: Bool) {
        guard let ms, ms.isFinite, ms > 0 else {
            slow = 0
            fast = 0
            return
        }
        slow = ms > budgetMilliseconds ? min(4, slow + 1) : 0
        fast = allowIncrease && level > 0 && ms < budgetMilliseconds * 0.8 * ratio * ratio
            ? min(30, fast + 1) : 0
        guard canSwitch else { return }
        if slow == 4 {
            level = lower
            slow = 0
        } else if fast == 30 {
            level = higher
            fast = 0
        }
    }
}
