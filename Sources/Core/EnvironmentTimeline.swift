/// A coherent immutable sample at one accepted simulation time. All consumers
/// share the state and total elapsed time; render cuts do not change either.
public struct EnvironmentFrame: Equatable, Sendable {
    public let elapsedMilliseconds: UInt64
    public let state: EnvironmentState

    init(elapsedMilliseconds: UInt64, state: EnvironmentState) {
        self.elapsedMilliseconds = elapsedMilliseconds
        self.state = state
    }

    /// SI world velocity, for physics interfaces such as VehicleAerodynamics.
    public var windMetersPerSecond: SIMD3<Float> {
        [Float(state.weather.windXCentimetersPerSecond) * 0.01, 0,
         Float(state.weather.windZCentimetersPerSecond) * 0.01]
    }

    public var rainFraction: Double { Double(state.weather.rainPermille) / 1000 }
    public var wetnessFraction: Double { Double(state.weather.wetnessPermille) / 1000 }

    /// Tide derivative uses the next accepted day millisecond, including at
    /// UInt64.max. No separate weather timeline or overflowing time increment.
    func nextTideOffsetMeters(amplitude: Double) -> Double? {
        let next = (state.millisecondOfDay + 1) % EnvironmentTransition.millisecondsPerDay
        return EnvironmentState(millisecondOfDay: next, weather: state.weather)
            .tideOffsetMeters(amplitude: amplitude)
    }
}

extension EnvironmentTransition {
    public func frame(elapsedMilliseconds: UInt64) -> EnvironmentFrame {
        EnvironmentFrame(elapsedMilliseconds: elapsedMilliseconds, state: sample(elapsedMilliseconds: elapsedMilliseconds))
    }
}

/// Bounded authored sequence. Weather transitions reuse EnvironmentTransition's
/// validated integer interpolation; the day clock always advances from total
/// accepted time, independently of repeated weather periods.
public struct EnvironmentTimeline: Sendable {
    public static let maximumLegs = 32
    public enum Ending: Equatable, Sendable { case hold, repeatWeather }

    public struct Leg: Sendable {
        public let durationMilliseconds: Int
        public let target: EnvironmentWeather
        public init?(durationMilliseconds: Int, target: EnvironmentWeather) {
            guard (1...EnvironmentTransition.millisecondsPerDay).contains(durationMilliseconds) else { return nil }
            self.durationMilliseconds = durationMilliseconds
            self.target = target
        }
    }

    private struct Segment: Sendable {
        let start: UInt64
        let end: UInt64
        let transition: EnvironmentTransition
    }

    public let revision: UInt64
    public let durationMilliseconds: UInt64
    public let ending: Ending
    private let dayStart: Int
    private let segments: [Segment]

    /// Revision is game-owned provenance for replay; same revision requires
    /// the same authored legs. Weather repeat must close its endpoint seam.
    public init?(revision: UInt64, startMillisecondOfDay: Int, initial: EnvironmentWeather,
                 legs: [Leg], ending: Ending) {
        let day = EnvironmentTransition.millisecondsPerDay
        guard revision != 0, (0..<day).contains(startMillisecondOfDay),
              (1...Self.maximumLegs).contains(legs.count),
              ending != .repeatWeather || legs.last?.target == initial else { return nil }
        var previous = initial
        var time: UInt64 = 0
        var staged = [Segment]()
        staged.reserveCapacity(legs.count)
        for leg in legs {
            let origin = (startMillisecondOfDay + Int(time % UInt64(day))) % day
            guard let transition = EnvironmentTransition(startMillisecondOfDay: origin,
                durationMilliseconds: leg.durationMilliseconds, from: previous, to: leg.target) else { return nil }
            let next = time + UInt64(leg.durationMilliseconds)
            staged.append(Segment(start: time, end: next, transition: transition))
            previous = leg.target
            time = next
        }
        self.revision = revision
        self.ending = ending
        durationMilliseconds = time
        dayStart = startMillisecondOfDay
        segments = staged
    }

    /// Stateless at any accepted time, including seeks and reloads. Only the
    /// weather loop wraps; a 16-second storm does not restart the solar clock.
    public func frame(elapsedMilliseconds: UInt64) -> EnvironmentFrame {
        let weatherTime = ending == .repeatWeather ? elapsedMilliseconds % durationMilliseconds : elapsedMilliseconds
        let segment = segments.first(where: { weatherTime < $0.end }) ?? segments[segments.count - 1]
        let sampled = segment.transition.sample(elapsedMilliseconds: weatherTime - segment.start)
        let day = EnvironmentTransition.millisecondsPerDay
        let time = (dayStart + Int(elapsedMilliseconds % UInt64(day))) % day
        return EnvironmentFrame(elapsedMilliseconds: elapsedMilliseconds,
            state: EnvironmentState(millisecondOfDay: time, weather: sampled.weather))
    }
}

extension SceneWeatherView {
    public mutating func advance(profile: SceneAtmosphereProfile, frame: EnvironmentFrame,
                                 outdoorExposure: Float, enclosed: Bool, elapsedSeconds: Double,
                                 grantedStreaks: Int, curtain: Curtain?, surface: SurfaceMoisture? = nil,
                                 presentation: Presentation = Presentation(), heightFallback: HeightFallback? = nil,
                                 cut: Bool = false) -> Sample? {
        advance(profile: profile, state: frame.state, outdoorExposure: outdoorExposure, enclosed: enclosed,
            elapsedSeconds: elapsedSeconds, elapsedMilliseconds: frame.elapsedMilliseconds,
            grantedStreaks: grantedStreaks, curtain: curtain, surface: surface,
            presentation: presentation, heightFallback: heightFallback, cut: cut)
    }
}

extension EnvironmentAmbience {
    public mutating func advance(frame: EnvironmentFrame, openExposure: Double, canopyExposure: Double,
                                 crowdDensity: Double, nearbyCrowdShare: Double,
                                 elapsedSeconds: Double, cut: Bool = false) -> Plan? {
        advance(state: frame.state, openExposure: openExposure, canopyExposure: canopyExposure,
            crowdDensity: crowdDensity, nearbyCrowdShare: nearbyCrowdShare,
            elapsedSeconds: elapsedSeconds, cut: cut)
    }
}

extension SurfaceMoisture {
    @discardableResult
    public mutating func advance(frame: EnvironmentFrame, exposure: Double, seconds: Double) -> Bool {
        advance(weather: frame.state.weather, exposure: exposure, seconds: seconds)
    }
}

extension FoliagePlacementPlan {
    public func select(viewer: WorldPosition, collisionObserver: WorldPosition?, policy: Policy,
                       frame: EnvironmentFrame) throws -> Selection {
        try select(viewer: viewer, collisionObserver: collisionObserver, policy: policy,
                   weather: frame.state.weather, elapsedMilliseconds: frame.elapsedMilliseconds)
    }
}
