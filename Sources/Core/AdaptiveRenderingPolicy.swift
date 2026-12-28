/// Composes existing route selection, dynamic resolution and optional detail
/// feedback for a serial custom renderer. No allocations or gameplay changes.
/// The renderer must apply each decision and retain its resources through the
/// submitted command; only fresh completed samples from that generation count.
public struct AdaptiveRenderingPolicy: Sendable {
    public struct Feedback: Sendable {
        public let generation: UInt64
        public let gpuMilliseconds: Double?
        public let bottleneck: OptionalWorkOrchestrator.Coordinator.Bottleneck?
        public init(generation: UInt64, gpuMilliseconds: Double?,
                    bottleneck: OptionalWorkOrchestrator.Coordinator.Bottleneck? = nil) {
            self.generation = generation
            self.gpuMilliseconds = gpuMilliseconds
            self.bottleneck = bottleneck
        }
    }

    public struct Decision: Equatable, Sendable {
        public let output: SIMD2<Int>
        public let internalSize: SIMD2<Int>
        public let route: GraphicsRoute
        public let detail: AdaptiveDetail.Tier
        public let generation: UInt64
    }

    public let targetFPS: Int
    public let reconstructionRoute: GraphicsRoute
    public let budgetMilliseconds: Double
    private var resolution: AdaptiveResolution
    private var detail = AdaptiveDetail()
    private var generation: UInt64 = 0
    private var last: Decision?
    private var rejected = false
    private var lastUptime: Double?

    /// Qualified techniques require exact scope-matched evidence as before.
    /// An explicit spatial trial can measure a supported, implemented spatial
    /// route before physical qualification. Temporal requires qualified evidence
    /// and the caller's ready motion, depth and reset path. No Metal 4 queue
    /// promotion is performed by this serial policy.
    public init?(environment: TechniqueCatalog.Environment, available: Set<GraphicsRoute>,
                 targetFPS: Int, measurements: [GraphicsRoute: TechniqueCatalog.Measurement] = [:],
                 allowSpatialTrial: Bool = false, gpuBudgetFraction: Double = 0.85) {
        guard (30...120).contains(targetFPS), (0.5...1).contains(gpuBudgetFraction),
              GraphicsRoute.native.supported(in: environment),
              let resolution = AdaptiveResolution(budgetMilliseconds: 1000 / Double(targetFPS) * gpuBudgetFraction,
                                                   profile: .adaptiveOutput) else { return nil }
        let implemented = available.intersection([.native, .spatial, .temporal])
        let selected = GraphicsRoute.select(environment: environment, available: implemented,
                                           measurements: measurements).route
        self.reconstructionRoute = selected == .native && allowSpatialTrial
            && implemented.contains(.spatial) && GraphicsRoute.spatial.supported(in: environment)
            ? .spatial : selected
        self.targetFPS = targetFPS
        self.budgetMilliseconds = resolution.budgetMilliseconds
        self.resolution = resolution
    }

    /// Cold start and resize keep the output native. Four consecutive GPU
    /// budget misses start a bounded scale reduction; recovery has a longer
    /// streak and dwell. CPU/storage-only samples cannot reduce image quality.
    /// Pressure is an owner's separate residency/thermal decision, never
    /// inferred from a device marketing name or nominal installed RAM.
    public mutating func select(width: Int, height: Int, feedback: Feedback?,
                                underPressure: Bool = false, allowRecovery: Bool = true,
                                currentBottleneck: OptionalWorkOrchestrator.Coordinator.Bottleneck? = nil,
                                atUptime now: Double) -> Decision? {
        guard (1...8192).contains(width), (1...8192).contains(height), now.isFinite, now >= 0,
              lastUptime.map({ now >= $0 }) ?? true else { return nil }
        lastUptime = now
        let output = SIMD2(width, height)
        if last?.output != output {
            resolution.reset(); detail = AdaptiveDetail(); rejected = false; last = nil
        }
        // The current owner decision is valid even when no predecessor has completed.
        // Do not apply a stale generation's bottleneck after resize or reset.
        let bottleneck = currentBottleneck ?? feedback.flatMap { sample in
            last?.generation == sample.generation ? sample.bottleneck : nil
        }
        let pressure = underPressure || bottleneck == .memory || bottleneck == .thermal
        let mayRecover = allowRecovery && !pressure && bottleneck != .telemetryUnavailable
            && bottleneck != .cpu && bottleneck != .storage
        let usable = feedback.flatMap { sample -> Double? in
            guard let last, sample.generation == last.generation,
                  bottleneck != .cpu, bottleneck != .storage,
                  bottleneck != .telemetryUnavailable else { return nil }
            guard let ms = sample.gpuMilliseconds, ms.isFinite, ms > 0 else { return nil }
            return ms
        }
        let scalable = reconstructionRoute != .native && !rejected
            && width <= 4096 && height <= 4096 && width * height <= 8_388_608
            && width.isMultiple(of: 2) && height.isMultiple(of: 2)
        let atFloor = !scalable || last?.internalSize == SIMD2(width / 2, height / 2)
        let measuredTier = detail.tier
        detail.observe(gpuMS: usable, budgetMS: budgetMilliseconds, atResolutionFloor: atFloor,
                       underPressure: pressure, allowRecovery: mayRecover)
        // The last measured frame belongs to the outgoing detail tier.
        // Start a fresh resolution streak without resetting the dwell clock.
        let resolutionTiming = measuredTier == detail.tier ? usable : nil
        let input = resolution.input(width: width, height: height, spatialAvailable: scalable,
                                     previousGPUTimeMS: resolutionTiming,
                                     allowIncrease: mayRecover && detail.tier == .full,
                                     uptime: now)
        let route: GraphicsRoute = input == nil ? .native : reconstructionRoute
        let size = input ?? output
        if last?.output != output || last?.internalSize != size || last?.route != route || last?.detail != detail.tier {
            generation &+= 1
        }
        let next = Decision(output: output, internalSize: size, route: route, detail: detail.tier,
                            generation: generation)
        last = next
        return next
    }

    /// Fall back to native after allocation or scaler failure. A viewport
    /// resize or owner reset permits another measured attempt.
    public mutating func rejectReconstruction(underPressure: Bool = false) {
        rejected = true
        resolution.rejectScaler()
        if underPressure {
            detail.observe(gpuMS: nil, budgetMS: budgetMilliseconds, atResolutionFloor: true,
                           underPressure: true, allowRecovery: false)
        }
    }

    public mutating func reset() {
        resolution.reset(); detail = AdaptiveDetail(); rejected = false; last = nil; lastUptime = nil
    }
}
