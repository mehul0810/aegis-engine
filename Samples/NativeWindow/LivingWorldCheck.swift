import AegisAssets
import AegisCore
import Darwin
import Foundation

/// An engine-owned headless crossing. One grid step takes a second.
enum LivingWorldCheck {
    private typealias Grid = SectorWalkability
    private typealias Generation = WorldSectorGeneration<Int, Int, Grid>
    private typealias Window = WorldSectorWindow<UInt64, Generation>
    private enum Failure: Error { case setup, route, conflict, state, storage, operation }
    private static let base = WorldPosition(meters: [1e12, 0, -1e12])!

    private typealias Crossing = (UInt64, UInt64, UInt64) throws -> Void

    private static func path(continuing page: WorldStatePage? = nil,
                             onEntry: Crossing = { _, _, _ in }) throws -> [UInt64] {
        guard let bounds = WorldSectorLocalBounds(minimum: .zero, maximum: [2, 1, 2]),
              var window = Window(maximumSectors: 3, maximumSectorBytes: 512, maximumResidentBytes: 1536),
              let destination = base.offset(by: [5.5, 0, 0]) else { throw Failure.setup }
        let manifests = try (1...4).map { index -> WorldSectorManifest in
            let id = UInt64(index)
            guard let origin = base.offset(by: [Double(index - 1) * 2, 0, 0]) else { throw Failure.setup }
            var seams = [WorldSectorSeam]()
            if index > 1 { seams.append(.init(id: id - 1, neighborSectorID: id - 1)) }
            if index < 4 { seams.append(.init(id: id, neighborSectorID: id + 1)) }
            return try .init(sectorID: id, generationID: 1, origin: origin, localBounds: bounds,
                             residentBytes: 512, seams: seams)
        }
        let predicted = try SectorPrediction.ordered([manifests[2], manifests[1]], from: base,
                                                     to: destination, maximumCount: 2, maximumBytes: 1024)
        guard predicted.map(\.sectorID) == [2, 3] else { throw Failure.route }
        let requests = ([manifests[0]] + predicted).map {
            Window.Request(id: $0.sectorID, origin: $0.origin, residentBytes: $0.residentBytes,
                           generationID: $0.generationID)
        }
        func generation(_ manifest: WorldSectorManifest, walls: [Bounds]) throws -> Generation {
            let portals = Dictionary(uniqueKeysWithValues: manifest.seams.map { seam in
                let west = seam.neighborSectorID < manifest.sectorID
                return (seam, (cell: Grid.Cell(west ? 0 : 1, 0), side: west ? Grid.Side.lowX : .highX))
            })
            guard let local = NPCNavigationGrid(revision: manifest.generationID, width: 2, height: 1,
                origin: [0.5, 0.5], spacing: 1, clearance: 0.25, obstacles: walls, blockers: []),
                  let grid = Grid(grid: local, boundaryPortals: portals) else { throw Failure.setup }
            return try Generation(manifest: manifest, render: .init(manifest: manifest, payload: 0),
                collision: .init(manifest: manifest, payload: 0), walkability: .init(manifest: manifest, payload: grid))
        }
        func load(_ request: Window.Request) throws -> Generation {
            let manifest = manifests[Int(request.id) - 1]
            return try generation(manifest, walls: [])
        }
        // Simulate cooking one summary at a time before the active window exists.
        let summaries = try manifests.dropFirst().map { manifest -> Grid.Summary in
            let request = Window.Request(id: manifest.sectorID, origin: manifest.origin,
                residentBytes: manifest.residentBytes, generationID: manifest.generationID)
            guard let summary = Grid.Summary(try load(request), endpoints: [[1, 0]]) else { throw Failure.setup }
            return summary
        }
        // A thin barrier on sector 2's west face leaves both centres clear.
        let middle = manifests[1]
        let closed = try WorldSectorManifest(sectorID: 2, generationID: 2, origin: middle.origin,
            localBounds: bounds, residentBytes: middle.residentBytes, seams: middle.seams)
        let blocked = Window.Request(id: 2, origin: middle.origin, residentBytes: middle.residentBytes, generationID: 2)
        try window.reconcile([requests[0], blocked], validate: Generation.matches) { request in
            if request.id == 2 { return try generation(closed, walls: [Bounds([0, 0], [0.125, 1])]) }
            return try load(request)
        }
        guard Grid.discover(in: window, from: .init(id: 1, generationID: 1), cell: [1, 0],
            to: .init(id: 2, generationID: 2), cell: .zero, maximumRegions: 2, maximumExpansions: 1) == .unreachable
        else { throw Failure.route }
        try window.reconcile(requests, validate: Generation.matches, load: load)
        let route = Grid.discover(in: window, from: .init(id: 1, generationID: 1), cell: .zero,
                                  to: .init(id: 3, generationID: 1), cell: [1, 0],
                                  maximumRegions: 3, maximumExpansions: 5)
        guard case let .path(segments, 5) = route else { throw Failure.route }
        let cells = segments.flatMap { segment in segment.cells.map { _ in segment.sector.id } }
        guard cells == [1, 1, 2, 2, 3, 3] else { throw Failure.route }
        if let page {
            let east = manifests[3]
            let shifted = Array(requests.dropFirst()) + [Window.Request(id: east.sectorID, origin: east.origin,
                residentBytes: east.residentBytes, generationID: east.generationID)]
            var loads = [UInt64]()
            func reload(_ request: Window.Request) throws -> Generation {
                loads.append(request.id)
                return try load(request)
            }
            try roundTrip(page, in: &window, summaries: summaries, onEntry: onEntry) { current, progress in
                if current.payload(for: 4) != nil {
                    // Evict the destination after reaching the departure cell.
                    // A cached crossing cannot authorize the region transfer.
                    try current.reconcile(Array(shifted.prefix(2)), validate: Generation.matches, load: reload)
                    guard progress.index == 1, progress.cell == [1, 0],
                          try progress.advance(in: current, from: progress.sector, cell: progress.cell,
                              maximumExpansions: 0, confirming: { _, _ in throw Failure.route }) == .unavailable,
                          progress.index == 1, progress.cell == [1, 0] else { throw Failure.route }
                    try current.reconcile(shifted, validate: Generation.matches, load: reload)
                    guard loads == [4, 4], current.residentBytes == 1536 else { throw Failure.route }
                    return
                }
                do {
                    // A stale loader returns the adjacent sector. The walker must wait.
                    try current.reconcile(shifted, validate: Generation.matches) { _ in try load(requests[2]) }
                    throw Failure.route
                } catch Window.Rejection.payloadDoesNotMatchRequest {
                    guard current.residentCount == 2, current.residentBytes == 1024,
                          current.payload(for: 2) != nil, current.payload(for: 3) != nil,
                          current.payload(for: 4) == nil,
                          try progress.advance(in: current, from: progress.sector, cell: .zero,
                              maximumExpansions: 2, confirming: { _, _ in throw Failure.route }) == .unavailable
                    else { throw Failure.route }
                }
                try current.reconcile(shifted, validate: Generation.matches, load: reload)
                guard loads == [4], current.residentBytes == 1536 else { throw Failure.route }
            }
            try window.reconcile(requests, validate: Generation.matches, load: reload)
            guard loads == [4, 4, 1], window.residentBytes == 1536, window.payload(for: 4) == nil,
                  case .path(_, 5) = Grid.discover(in: window, from: .init(id: 3, generationID: 1), cell: [1, 0],
                    to: .init(id: 1, generationID: 1), cell: .zero, maximumRegions: 3, maximumExpansions: 5)
            else { throw Failure.route }
        }
        return cells
    }

    /// Sector 3 is the shared conflict zone. The walker leaves it before the lane opens.
    private static func roundTrip(_ page: WorldStatePage, in window: inout Window, summaries: [Grid.Summary],
                                  onEntry: Crossing, shift: (inout Window, inout Grid.Corridor.Traversal) throws -> Void) throws {
        guard let walker = page.deltas[1], walker == .init(cell: 2, value: 3),
              let drive = PlanarVehicleMotion.Configuration(forwardSpeedLimit: 1, reverseSpeedLimit: 1,
                forwardAcceleration: 2, reverseAcceleration: 2, brakingAcceleration: 2,
                rollingResistance: 0, linearDrag: 0, quadraticDrag: 0, directionChangeDelay: 0, poweredTaper: 0),
              var vehicle = PlanarVehicleMotion.State() else { throw Failure.setup }
        func itinerary(from: UInt64, to: UInt64) throws -> Grid.Corridor {
            guard case let .corridor(plan) = Grid.plan(in: summaries,
                from: .init(id: from, generationID: 1), cell: [1, 0],
                to: .init(id: to, generationID: 1), cell: [1, 0], maximumRegions: 3),
                plan.sectors.count == 3 else { throw Failure.route }
            return plan
        }
        let plan = try itinerary(from: walker.cell, to: 4)
        var progress = Grid.Corridor.Traversal(plan)
        var out = [progress.sector.id]
        guard window.payload(for: 4) == nil else { throw Failure.route }
        var roster = try PopulationRoster(capacity: 2, maximumPerCell: 2, maximumChanges: 2)
        try roster.apply(tick: page.tick, spawning: [.init(id: 1, cell: walker.cell), .init(id: 2, cell: 2)])
        var gate = try IntersectionControl(movements: [.init(id: 1, kind: .crossing, zones: 1, priority: 1),
            .init(id: 2, kind: .lane, zones: 1), .init(id: 3, kind: .crossing, zones: 1)], capacity: 2, maximumWaitTicks: 4)
        var active = [IntersectionControl.Permit]()
        let parked: Float = 2.9 // Rear stays in sector 2 when sector 1 unloads.
        var x = parked
        func samples() throws -> [IntersectionControl.ExitSample] {
            try active.map { permit in
                let cart = permit.agent == 2
                let west = permit.movement == 3
                let direction: SIMD2<Double> = west ? [-1, 0] : [1, 0]
                guard let plane = IntersectionControl.ExitPlane(movement: permit.movement,
                    point: [west ? 4 : 6, 0], outward: direction) else { throw Failure.setup }
                let pedestrianX = Double(progress.sector.id - 1) * 2 + Double(progress.cell.x) + 0.5
                let center: SIMD2<Double> = [cart ? Double(x) : pedestrianX, cart ? 1.25 : 0.5]
                guard let sector = roster.cell(of: permit.agent), let generation = window.payload(for: sector),
                      let position = base.offset(by: [center.x, 0, center.y]),
                      generation.manifest.contains(position) else { throw Failure.route }
                return try .init(permit: permit, exit: plane, center: center,
                                 forward: direction, halfLength: cart ? 0.8 : 0.25, halfWidth: cart ? 0.35 : 0.25)
            }
        }
        var tick = page.tick
        for second in 1...7 {
            if second == 2 || second == 3 {
                guard roster.cell(of: 1) == 3 else { throw Failure.route }
                try shift(&window, &progress)
            }
            tick += 1
            let arrivals: [IntersectionControl.Request] = second == 1
                ? [.init(agent: 2, movement: 2), .init(agent: 1, movement: 1)] : []
            let result = try gate.advance(tick: tick, green: [1, 2], arrivals: arrivals, checking: samples())
            active = result.active
            let driving = active.first?.agent == 2
            guard active.count == 1, driving == (second >= 4), result.waiting == (driving ? [] : [2]),
                  result.overdue.isEmpty else { throw Failure.conflict }
            for step in 0..<10 {
                let moving = driving && (second != 4 || step >= 4)
                guard let next = PlanarVehicleMotion.advance(vehicle, throttle: moving ? 1 : 0,
                    seconds: 0.1, configuration: drive) else { throw Failure.state }
                vehicle = next
                x += next.speed * 0.1
            }
            let lane = UInt64(x / 2) + 1
            guard driving || x == parked, window.payload(for: lane) != nil,
                  roster.cell(of: 1) == progress.sector.id else { throw Failure.conflict }
            let prior = progress.sector.id
            let resultStep = try progress.advance(in: window, from: progress.sector, cell: progress.cell,
                                                  maximumExpansions: second == 3 ? 0 : 2) { target, _ in
                guard lane != 3 || target.id != 3 else { throw Failure.conflict }
                var staged = roster
                let moves: [PopulationRoster.Member] = [.init(id: 1, cell: target.id), .init(id: 2, cell: lane)]
                try staged.apply(tick: tick, moving: moves.filter { roster.cell(of: $0.id) != $0.cell })
                if target.id == 4 && prior != 4 { try onEntry(tick, prior, target.id) }
                roster = staged
                return true
            }
            if case .moved = resultStep {
                out.append(progress.sector.id)
            } else {
                guard resultStep == .arrived, progress.sector.id == 4 else { throw Failure.route }
                try roster.apply(tick: tick, moving: roster.cell(of: 2) == lane ? [] : [.init(id: 2, cell: lane)])
            }
        }
        guard out == [2, 3, 3, 4, 4], progress.isAtGoal, roster.cell(of: 2) == 4,
              abs(x - 6.3) < 0.001 else { throw Failure.state }
        // The center has entered sector 4 but the cart still occupies sector 3.
        tick += 1
        let held = try gate.advance(tick: tick, green: [3], arrivals: [.init(agent: 1, movement: 3)],
                                    checking: samples())
        guard held.active == active, held.waiting == [1], held.admitted.isEmpty else { throw Failure.conflict }
        for step in 0..<10 {
            guard let next = PlanarVehicleMotion.advance(vehicle, throttle: step < 5 ? 1 : -1,
                seconds: 0.1, configuration: drive) else { throw Failure.state }
            vehicle = next
            x += next.speed * 0.1
        }
        guard abs(x - 7) < 0.001, abs(vehicle.speed) < 0.001 else { throw Failure.state }
        let returning = try itinerary(from: 4, to: walker.cell)
        progress = Grid.Corridor.Traversal(returning)
        var back = [progress.sector.id]
        for index in 0..<4 {
            tick += 1
            let result = try gate.advance(tick: tick, green: [3], checking: samples())
            guard result.active.count == 1, result.active.first?.agent == 1, result.waiting.isEmpty,
                  result.admitted.count == (index == 0 ? 1 : 0) else { throw Failure.conflict }
            active = result.active
            if index == 0 { try roster.apply(tick: tick, despawning: [2]) }
            let prior = progress.sector.id
            guard roster.cell(of: 1) == prior else { throw Failure.state }
            let step = try progress.advance(in: window, from: progress.sector, cell: progress.cell,
                                            maximumExpansions: 2) { target, _ in
                var staged = roster
                if target.id != prior { try staged.apply(tick: tick, moving: [.init(id: 1, cell: target.id)]) }
                if prior == 4 && target.id != 4 { try onEntry(tick, prior, target.id) }
                roster = staged
                return true
            }
            guard case .moved = step else { throw Failure.route }
            back.append(progress.sector.id)
        }
        guard back == [4, 4, 3, 3, 2], progress.isAtGoal,
              try gate.advance(tick: tick + 1, green: [], checking: samples()).active.isEmpty else { throw Failure.route }
        guard roster.members == [.init(id: 1, cell: walker.cell)] else { throw Failure.state }
    }

    /// Two 1.6 m carts share one 2 m storage lane. A blocked second junction
    /// must leave room for the first cart without closing the walking route.
    private static func linkedCrossings(reverse: Bool) throws -> [UInt64] {
        typealias Gate = IntersectionControl
        func gate() throws -> Gate {
            try Gate(movements: [.init(id: 1, kind: .lane, zones: 1),
                                 .init(id: 2, kind: .crossing, zones: 1)], capacity: 3, maximumWaitTicks: 2)
        }
        var link = try Gate.Link(upstream: gate(), departure: 1, downstream: gate(), receiving: 1)
        func samples(_ permits: [Gate.Permit], exit: Double, center: Double) throws -> [Gate.ExitSample] {
            try permits.map { permit in
                let walking = permit.movement == 2
                guard let plane = Gate.ExitPlane(movement: permit.movement, point: [exit, 0], outward: [1, 0])
                else { throw Failure.setup }
                return try .init(permit: permit, exit: plane, center: [center, walking ? 0.5 : 1.25],
                                 forward: [1, 0], halfLength: walking ? 0.25 : 0.8, halfWidth: walking ? 0.25 : 0.35)
            }
        }
        let cars = [Gate.Request(agent: 1, movement: 1), Gate.Request(agent: 2, movement: 1)]
        var first = [Gate.Permit]()
        var last = [Gate.Permit]()
        var transfers = [UInt64]()
        for tick: UInt64 in 1...10 {
            var arrivals = [Gate.Request]()
            if tick == 1 { arrivals = reverse ? cars.reversed() : cars }
            if tick == 3 { arrivals = [.init(agent: 3, movement: 2)] }
            let report = try link.advance(tick: tick,
                upstream: .init(green: [1, 2], arrivals: arrivals, checking: samples(first, exit: 4, center: 5)),
                downstream: .init(green: [1], obstructedZones: tick <= 4 ? 1 : 0,
                                  checking: samples(last, exit: 6, center: tick == 6 ? 6.3 : 7)))
            first = report.upstream.active
            last = report.downstream.active
            if let id = report.transferred { transfers.append(id) }
            if reverse && tick == 3 {
                let bytes = try link.checkpoint(linkID: 1, tick: tick)
                var fresh = try Gate.Link(upstream: gate(), departure: 1, downstream: gate(), receiving: 1)
                let resumed = try fresh.restoreCheckpoint(bytes, linkID: 1, tick: tick,
                    upstream: .init(occupied: [.init(agent: 3, movement: 2)], waiting: [cars[1]]),
                    downstream: .init(waiting: [cars[0]]))
                guard resumed.reservedBy == 1, resumed.transferred == nil,
                      resumed.upstream.admitted.isEmpty, resumed.downstream.admitted.isEmpty,
                      resumed.upstream.overdue == [2], resumed.downstream.overdue.isEmpty,
                      try fresh.checkpoint(linkID: 1, tick: tick) == bytes else { throw Failure.conflict }
                link = fresh
                first = resumed.upstream.active
                last = resumed.downstream.active
            }
            let expected: UInt64? = tick <= 6 ? 1 : ((8...9).contains(tick) ? 2 : nil)
            guard report.reservedBy == expected,
                  report.upstream.waiting == (tick < 8 ? [2] : []),
                  report.upstream.overdue == ((3...7).contains(tick) ? [2] : []),
                  report.downstream.waiting == ((2...4).contains(tick) ? [1] : []),
                  report.downstream.overdue == (tick == 4 ? [1] : []),
                  first.map(\.agent) == ([1: [1], 3: [3], 8: [2]][tick] ?? []),
                  last.map(\.agent) == ([5: [1], 6: [1], 9: [2]][tick] ?? []) else { throw Failure.conflict }
        }
        return transfers
    }

    private static func simulate(reverse: Bool, trackActivity: Bool = true) throws -> ([ReplayStateCheckpoint], WorldStatePage, NPCDecision) {
        let cells = try path()
        guard let initial = NPCDecision(memoryCapacity: 2, memoryTicks: 10, sightRadius: 6, cosHalfFOV: 0),
              let grid = NPCNavigationGrid(revision: 1, width: 6, height: 1,
                                           walkable: Array(repeating: true, count: 6), blockers: [])
        else { throw Failure.setup }
        var roster = try PopulationRoster(capacity: 2, maximumPerCell: 2, maximumChanges: 2)
        let people: [PopulationRoster.Member] = [.init(id: 1, cell: 1), .init(id: 2, cell: 2)]
        try roster.apply(tick: 0, spawning: reverse ? people.reversed() : people)
        var actors = Dictionary(uniqueKeysWithValues: people.map { ($0.id, initial) })
        var batch = NPCDecisionBatch()
        var driverPage = WorldStatePage(region: 2, tick: 2)
        try driverPage.set(entity: 2, cell: 2, value: 0)
        var vehicleCleared = false
        let routine = try PopulationRoutine(period: 24, entries: [.init(start: 0, action: 1),
                                                                 .init(start: 6, action: 2)])
        guard let dry = EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                           rainPermille: 0, wetnessPermille: 0),
              let storm = EnvironmentWeather(windXCentimetersPerSecond: 30, windZCentimetersPerSecond: 0,
                                             rainPermille: 1000, wetnessPermille: 1000),
              let weather = EnvironmentTransition(startMillisecondOfDay: 0, durationMilliseconds: 4000,
                                                   from: dry, to: storm) else { throw Failure.setup }
        func makeJunction() throws -> IntersectionControl {
            try IntersectionControl(movements: [.init(id: 1, kind: .crossing, zones: 1),
                                                .init(id: 2, kind: .lane, zones: 1)],
                                    capacity: 2, maximumWaitTicks: 3)
        }
        var junction = try makeJunction()
        var held = [IntersectionControl.Permit]()
        var progress = 0
        var track = SurfaceTrack(seed: 1)
        guard let rates = SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 1,
                wettingRatePerSecond: 2, dryingRatePerSecond: 0.25),
              var street = SurfaceMoisture(configuration: rates, initialWetness: 0),
              var floor = SurfaceMoisture(configuration: rates, initialWetness: 0) else { throw Failure.setup }
        guard let contacts = PhaseEvents<SurfaceStep.Cue>(maximumEvents: 1, maximumReceivers: 2)
        else { throw Failure.setup }
        let pulse = try AudioCueMixer.Clip(monoSamples: [0, 1, 0], sampleRate: 48_000)
        var mixer = try AudioCueMixer(maximumVoices: 1)
        var confirmed = [UInt64]()
        var sounded = [UInt64]()
        // Subscribe out of phase order to catch accidental insertion-order delivery.
        _ = try contacts.subscribe(.presentation) { cue in
            guard confirmed.last == cue.id,
                  let sound = cue.spatial(height: 0, listener: .zero, listenerRight: [1, 0, 0]),
                  mixer.play(pulse, spatial: sound, priority: 1) == .started else { return }
            sounded.append(cue.id)
        }
        _ = try contacts.subscribe(.gameplay) { confirmed.append($0.id) }
        var page = WorldStatePage(region: 1, tick: 1)
        try page.set(entity: 1, cell: cells[0], value: 0)
        var observations = [ReplayStateCheckpoint]()
        for tick: UInt64 in 1...8 {
            // A call for help precedes the storm. A stronger occluded stimulus
            // must not displace it, even when the spawn order is reversed.
            let calls: [NPCDecision.Stimulus] = [
                .init(id: 4, cell: [3, 0], visible: false, hearingRadius: 4, strength: 0.75),
                .init(id: 5, cell: [1, 0], visible: true, hearingRadius: 0, strength: 1)]
            if tick == 3 {
                guard vehicleCleared else { throw Failure.route }
                try roster.apply(tick: tick, despawning: [2])
                try driverPage.exchangeDecisions(at: tick - 1, in: page.region, actors: &actors,
                                                 suspending: [2], resuming: [])
            }
            let report = try batch.advance(tick: tick, actors: &actors,
                maximumSearches: 1, maximumExpansions: 1, input: { actor in
                    guard roster.cell(of: actor) != nil else { throw Failure.state }
                    if actor == 2 {
                        let exit = NPCDecision.Stimulus(id: 6, cell: [3, 0], visible: true,
                                                        hearingRadius: 0, strength: 1)
                        return .init(observer: [2, 0], facing: [1, 0],
                                     stimuli: tick == 1 ? [exit] : [], grid: grid)
                    }
                    // Suspend the walker's investigation during the shelter trip.
                    return .init(observer: [progress, 0], facing: [1, 0],
                                 stimuli: tick == 1 ? (reverse ? Array(calls.reversed()) : calls) : [],
                                 grid: tick <= 2 ? grid : nil)
                }, hasLineOfSight: { actor, _, _ in actor == 2 },
                utility: { _, memory, _ in memory.strength })
            guard let perception = report.decisions[1], perception.attention?.id == 4,
                  perception.attention?.observedAt == 1,
                  report.searches == (tick <= 2 ? 1 : 0), report.expansions == (tick <= 2 ? 1 : 0),
                  perception.route == (tick <= 2 ? .deferred : .unavailable)
            else { throw Failure.state }
            if tick == 1 {
                if trackActivity, let call = perception.attention {
                    let task = try page.beginActivity(for: 1, id: tick, goal: Response.resolved, target: call.id)
                    try page.advanceActivity(task)
                }
                guard report.decisions[2]?.route == .deferred else { throw Failure.route }
            } else if tick == 2 {
                vehicleCleared = report.decisions[2]?.route == .path([[2, 0], [3, 0]])
            } else if report.decisions[2] != nil { throw Failure.state }
            let sample = weather.sample(elapsedMilliseconds: tick * 1000).weather
            guard street.advance(weather: sample, exposure: 1, seconds: 1),
                  floor.advance(weather: sample, exposure: 0, seconds: 1),
                  street.wetness > 0, floor.wetness == 0 else { throw Failure.state }
            let shelter = sample.rainPermille >= 500 && progress < cells.count - 1
            let action = try routine.action(at: tick, interruptions: shelter ?
                [.init(action: 3, priority: 1, start: tick, end: tick + 1)] : [])
            let requests: [IntersectionControl.Request] = tick == 1 ? [.init(agent: 2, movement: 2)] :
                (tick == 2 && action == 3 ? [.init(agent: 1, movement: 1)] : [])
            let result = try junction.advance(tick: tick, green: [1, 2], arrivals: requests,
                                              cleared: tick == 3 || tick == 7 ? held : [])
            held = result.active
            guard held.count <= 1 else { throw Failure.conflict }
            if tick == 2 {
                guard result.waiting == [1], held.first?.agent == 2 else { throw Failure.conflict }
                if reverse {
                    let bytes = try junction.checkpoint(junctionID: 1, tick: tick)
                    var resumed = try makeJunction()
                    let replacement = try resumed.restoreCheckpoint(bytes, junctionID: 1, tick: tick,
                        occupied: [.init(agent: 2, movement: 2)], waiting: requests)
                    do {
                        _ = try resumed.advance(tick: tick + 1, green: [1, 2], cleared: held)
                        throw Failure.conflict
                    } catch IntersectionControl.Failure.invalidRelease {}
                    held = replacement
                    junction = resumed
                }
                let avoidance = try NPCLocalAvoidance.choose(position: .zero, preferred: [1, 0], radius: 0.3,
                    maxSpeed: 1, horizon: 1, neighbors: [.init(id: 2, position: [1, 0], velocity: .zero, radius: 0.6)])
                guard case let .velocity(v) = avoidance, v != [1, 0] else { throw Failure.conflict }
            }
            guard track.advance(seconds: 1) else { throw Failure.state }
            if action == 3 && (held.first?.agent == 1 || progress >= 4) {
                progress += 1
                let cell = cells[progress]
                if roster.cell(of: 1) != cell { try roster.apply(tick: tick, moving: [.init(id: 1, cell: cell)]) }
                guard let position = base.offset(by: [Double(progress), 0, 0]),
                      let cue = track.contact(id: tick, grounded: true, at: position, sector: cell, origin: base,
                                    maximumAxisOffsetMeters: 8, heading: 0, material: .stone,
                                    localWetness: Float(cell == 3 ? floor.wetness : street.wetness), force: 1,
                                    footwear: .soft, action: .walk)
                else { throw Failure.state }
                try contacts.enqueue([cue])
                try contacts.flush()
                let samples = try mixer.render(frames: 4)
                guard mixer.activeVoices == 0, samples.allSatisfy({ $0.x == 0 }), samples[1].y > 0
                else { throw Failure.state }
            }
            observations.append(.init(tick: UInt32(tick), subsystem: "action", value: Int64(action)))
            observations.append(.init(tick: UInt32(tick), subsystem: "crossing", value: Int64(held.first?.agent ?? 0)))
            observations.append(.init(tick: UInt32(tick), subsystem: "position", value: Int64(progress)))
        }
        try contacts.close()
        guard confirmed == [3, 4, 5, 6, 7], sounded == confirmed,
              progress == 5, roster.cell(of: 1) == 3, roster.members.count == 1, held.isEmpty,
              observations.suffix(3).first?.value == 2,
              track.marks(relativeTo: base, maximumAxisOffsetMeters: 8)?.map(\.contactID) == [6, 7]
        else { throw Failure.state }
        try page.advance(to: 8, maximumEvents: 1) { _, _ in throw Failure.state }
        try page.set(entity: 1, cell: cells[progress], value: Int64(progress))
        try page.set(entity: 3, cell: 3, value: 1)
        try page.enqueue(id: 1, tick: 10, entity: 3, value: 0)
        try page.enqueue(id: 2, tick: 10, entity: 1, value: 4)
        guard let mind = actors[1], actors.count == 1 else { throw Failure.state }
        // The driver returns to sensing after six ticks away. Replan on the
        // current grid from the old cue, without replaying a physical crossing.
        try driverPage.advance(to: 8, maximumEvents: 1) { _, _ in throw Failure.state }
        try driverPage.exchangeDecisions(at: 8, in: page.region, actors: &actors, suspending: [],
            resuming: [.init(id: 2, sightRadius: 6, cosHalfFOV: 0)])
        guard var driver = actors[2] else { throw Failure.state }
        let resumed = try driver.advance(tick: 9, observer: [2, 0], facing: [1, 0], stimuli: [],
            grid: grid, routeExpansionBudget: 1, hasLineOfSight: { _, _ in false }, utility: { _, _ in 1 })
        guard resumed.attention?.id == 6, resumed.attention?.observedAt == 1,
              resumed.route == .path([[2, 0], [3, 0]]), roster.cell(of: 2) == nil else { throw Failure.state }
        return (observations, page, mind)
    }

    // The caller can be investigated on hearsay. Only direct contact
    // permits a reply. Never feed predicted contact into the next decision.
    private enum Response {
        static let heard: UInt64 = 1, arrived: UInt64 = 2, present: UInt64 = 4
        static let checked: UInt64 = 8, absent: UInt64 = 16, resolved: UInt64 = 32
        static let approach: UInt64 = 1, inspect: UInt64 = 2, reply: UInt64 = 3, dismiss: UInt64 = 4
        static let planner = NPCActionPlanner(actions: [
            .init(id: reply, requires: checked | present, adds: resolved),
            .init(id: dismiss, requires: checked | absent, adds: resolved, removes: heard),
            .init(id: inspect, requires: heard | arrived, adds: checked),
            .init(id: approach, requires: heard, adds: arrived)
        ], maximumStates: 8)!
    }

    /// Replan from the actual shelter location. The contact directory and
    /// meaning of an acknowledgement belong to this sample.
    private static func rendezvous(_ mind: inout NPCDecision, page: inout WorldStatePage) throws {
        guard let start = page.deltas[1]?.value, let x = Int(exactly: start),
              let grid = NPCNavigationGrid(revision: 2, width: 6, height: 1,
                                           walkable: Array(repeating: true, count: 6), blockers: [])
        else { throw Failure.setup }
        let task = page.actorStates[1]?.activity
        guard page.actorStates[1] == nil || task != nil else { return }
        if let task {
            guard task.goal == Response.resolved, task.step == 1 else { throw Failure.state }
        }
        let requestedID = task?.target ?? 4
        func decide(_ agent: inout NPCDecision, available: Bool) throws -> NPCDecision.Result {
            try agent.advance(tick: 9, observer: [x, 0], facing: [-1, 0], stimuli: [], grid: grid,
                routeExpansionBudget: 6, hasLineOfSight: { _, _ in false },
                utility: { memory, age in
                    available && memory.id == requestedID ? memory.strength / Double(age + 1) : 0
                })
        }
        var cancelled = mind
        guard try decide(&cancelled, available: false).route == .idle else { throw Failure.state }
        let choice = try decide(&mind, available: true)
        guard let target = choice.attention, target.id == 4, target.sense == .hearing,
              case let .path(steps) = choice.route, steps == [[5, 0], [4, 0], [3, 0]],
              page.pending.last?.value == Int64(steps[1].x) else { throw Failure.route }
        guard case let .plan(actions) = Response.planner.plan(known: Response.heard, goal: Response.checked),
              actions.first == Response.approach else { throw Failure.state }
        var staged = page
        if let task { try staged.advanceActivity(task) }
        try staged.enqueue(id: 3, tick: 11, entity: 1, value: Int64(steps[2].x))
        page = staged
    }

    /// Recheck the contact at arrival. The original call alone is insufficient.
    private static func acknowledge(_ page: inout WorldStatePage) throws {
        guard page.tick == 11, page.pending.isEmpty, let walker = page.deltas[1],
              let request = page.knowledge[1]?.observations.first,
              walker.value == Int64(request.cell.x) else { return }
        let task = page.actorStates[1]?.activity
        guard page.actorStates[1] == nil || task != nil else { return }
        if let task {
            guard task.goal == Response.resolved, task.target == request.id, task.step == 2 else { throw Failure.state }
        }
        var facts = Response.heard | Response.arrived
        guard Response.planner.plan(known: facts, goal: Response.checked) == .plan([Response.inspect])
        else { throw Failure.state }
        facts |= Response.checked
        guard let contact = page.deltas[request.id], contact.value == 0 else { return }
        if contact.cell == walker.cell {
            facts |= Response.present
        } else {
            facts |= Response.absent
        }
        switch Response.planner.plan(known: facts, goal: Response.resolved) {
        case .plan([Response.reply]): break
        case .plan([Response.dismiss]):
            // This fixture has a single remembered call. Drop only its actor's record.
            guard page.knowledge[1]?.observations.count == 1 else { throw Failure.state }
            if let task { try page.finishActivity(task) }
            try page.setKnowledge(nil, for: 1)
            return
        default: throw Failure.state
        }
        // Publish the promise to reply and its social consequence together.
        var staged = page
        try staged.enqueue(id: 4, tick: 12, entity: request.id, value: 1)
        if let task { try staged.finishActivity(task, relationship: 1) }
        page = staged
    }

    /// A later decision receives two new calls. Prior cooperation influences
    /// priority but does not create evidence of a new call.
    private static func nextContact(_ page: WorldStatePage) throws -> UInt64? {
        guard let known = page.knowledge[1],
              var mind = NPCDecision(resuming: known, in: page.region, through: page.tick,
                                     sightRadius: 6, cosHalfFOV: 0) else { throw Failure.state }
        let result = try mind.advance(tick: 13, observer: [3, 0], facing: [1, 0], stimuli: [
            .init(id: 4, cell: [2, 0], visible: false, hearingRadius: 2, strength: 0.5),
            .init(id: 6, cell: [4, 0], visible: false, hearingRadius: 2, strength: 0.75)
        ], grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _, _ in false },
           utility: { memory, _ in
               page.actorStates[1]?.relationships[memory.id] == 1 ? 1 : memory.strength
           })
        return result.attention?.id
    }

    /// The source owns sectors 1–3. Sector 4 belongs to a second save region
    /// using the same observation coordinates and portable event values.
    private static func handoff(_ page: WorldStatePage, tick: UInt64, from: UInt64, to: UInt64,
                                arguments: [String]) throws -> (WorldStateGroup, String) {
        guard from == 3, to == 4, let target = try nextContact(page), target == 4 else { throw Failure.route }
        var west = page
        try west.advance(to: tick, maximumEvents: 1) { _, _ in throw Failure.state }
        try west.set(entity: 1, cell: from, value: 5)
        let protected = ["--record-protected-transfer", "--restore-protected-transfer"].contains(arguments.first ?? "")
        let task = try protected
            ? west.beginTransferProtectedActivity(for: 1, id: 2, goal: Response.resolved, target: target)
            : west.beginActivity(for: 1, id: 2, goal: Response.resolved, target: target)
        let travelling = try west.advanceActivity(task)
        try west.enqueue(id: 5, tick: tick + 1, entity: 1, value: 7)
        var east = WorldStatePage(region: 2, tick: tick)
        try east.set(entity: 7, cell: to, value: 0)
        try east.enqueue(id: 1, tick: tick + 1, entity: 7, value: 1)
        let before = try WorldStateGroup([west, east])
        var after = before
        let remap = try after.transfer(entity: 1, from: west.region, to: east.region,
                                       cell: to, observationSpace: page.region)
        guard remap == [5: 2] else { throw Failure.state }
        let previousTimeline = WorldStatePage.ActivityTimeline()
        guard let destination = after.pages[east.region] else { throw Failure.state }
        let pending = try protected ? previousTimeline.capture(for: 1, in: destination) : nil
        var report = "1 region transfer"
        if ["--record-transfer", "--restore-transfer", "--record-protected-transfer", "--restore-protected-transfer"]
            .contains(arguments.first ?? "") {
            let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
            let recording = arguments[0] == "--record-transfer" || arguments[0] == "--record-protected-transfer"
            if recording && mkdir(directory.path, 0o700) != 0 { throw Failure.storage }
            let store = try CheckpointStore(directory: directory)
            if recording {
                try before.save(to: store, replacing: nil)
                try after.save(to: store, replacing: before)
            }
            guard var saved = try WorldStateGroup.load(from: store) else { throw Failure.storage }
            if saved == before && !recording {
                try saved.transfer(entity: 1, from: west.region, to: east.region,
                                   cell: to, observationSpace: page.region)
                report += " after fallback"
            }
            guard saved == after else { throw Failure.storage }
            after = saved
        }
        if protected {
            // On a disposable branch, retain the old callback across a return.
            // The actual route continues from `after` unchanged.
            var returned = after
            try returned.transfer(entity: 1, from: east.region, to: west.region, cell: from, observationSpace: page.region)
            guard var home = returned.pages[west.region], let current = home.actorStates[1]?.activity,
                  current.id == travelling.id, current.step == travelling.step, current.transferGeneration == 2
            else { throw Failure.state }
            let unchanged = home
            do {
                try home.finishActivity(travelling, relationship: 99)
                throw Failure.state
            } catch WorldStatePage.Failure.invalid {}
            guard home == unchanged else { throw Failure.state }
            try home.finishActivity(current, relationship: 2)
            do {
                try home.finishActivity(current, relationship: 2)
                throw Failure.state
            } catch WorldStatePage.Failure.invalid {}
            guard home.actorStates[1]?.relationships[target] == 2 else { throw Failure.state }
            report += ", protected round trip"
        }
        guard let origin = after.pages[west.region], var arrival = after.pages[east.region],
              origin.deltas[1] == nil, origin.actorStates[1] == nil, origin.knowledge[1] == nil,
              origin.pending.isEmpty, arrival.deltas[1] == .init(cell: to, value: 5),
              arrival.knowledge[1] == west.knowledge[1],
              arrival.actorStates[1]?.relationships[target] == 1,
              let resumed = arrival.actorStates[1]?.activity, resumed.region == east.region,
              resumed.step == travelling.step, resumed.id == travelling.id, resumed.target == target
        else { throw Failure.state }
        // Catch up one event at a time. The pre-existing resident goes first.
        guard try !arrival.advance(to: tick + 1, maximumEvents: 1, apply: { _, value in value + 1 }),
              arrival.deltas[7]?.value == 1, arrival.deltas[1]?.value == 5,
              try arrival.advance(to: tick + 1, maximumEvents: 1, apply: { event, _ in event.value }),
              arrival.deltas[1]?.value == 7, arrival.pending.isEmpty else { throw Failure.state }
        if let pending {
            // A restored task can be identical to one from the discarded timeline.
            let current = WorldStatePage.ActivityTimeline()
            let unchanged = arrival
            do {
                try current.finish(pending, in: &arrival, relationship: 99)
                throw Failure.state
            } catch WorldStatePage.Failure.invalid {}
            guard arrival == unchanged else { throw Failure.state }
            let fresh = try current.capture(for: 1, in: arrival)
            // Compare a missing-target branch without altering the recorded route.
            var diverted = arrival
            let replacement = try current.replan(fresh, in: &diverted, id: 3, goal: Response.resolved, target: 7)
            do {
                try current.finish(fresh, in: &diverted, relationship: 99)
                throw Failure.state
            } catch WorldStatePage.Failure.invalid {}
            try current.finish(replacement, in: &diverted, relationship: 2)
            guard diverted.actorStates[1]?.relationships[target] == 1,
                  diverted.actorStates[1]?.relationships[7] == 2,
                  diverted.actorStates[1]?.activity == nil else { throw Failure.state }
            try current.finish(fresh, in: &arrival, relationship: 2)
        } else {
            try arrival.finishActivity(resumed, relationship: 2)
        }
        guard arrival.actorStates[1]?.relationships[target] == 2 else { throw Failure.state }
        return (try WorldStateGroup([origin, arrival]), report)
    }

    private enum ReturnMode: String, CaseIterable {
        case record = "--record-return"
        case interrupt = "--interrupt-return"
        case restore = "--restore-return"
    }

    // Both pages are at the crossing tick. Persist the queued work before
    // moving it, so a restart can replay the transfer from either generation.
    private static func returnHome(west: WorldStatePage, east: WorldStatePage, cell: UInt64,
                                   arguments: [String]) async throws -> (WorldStateGroup, String) {
        var home = west, away = east
        let due = home.tick + 1
        try home.enqueue(id: 6, tick: due, entity: 4, value: 1)
        try away.enqueue(id: 3, tick: due, entity: 1, value: 2)
        let before = try WorldStateGroup([home, away])
        func crossing(_ previous: WorldStateGroup) throws -> WorldStateGroup {
            var next = previous
            let ids = try next.transfer(entity: 1, from: 2, to: 1, cell: cell, observationSpace: west.region)
            guard ids == [3: 7] else { throw Failure.state }
            return next
        }
        let expected = try crossing(before)
        var result = expected
        var candidate: WorldStateGroup?
        var report = ", 1 return"
        if let mode = arguments.first.flatMap(ReturnMode.init(rawValue:)) {
            let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
            if mode != .restore && mkdir(directory.path, 0o700) != 0 { throw Failure.storage }
            let store = try CheckpointStore(directory: directory)
            if mode == .record {
                let bytes = WorldStateGroup.Writer.minimumReservation
                guard let configuration = EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                    maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: bytes) else { throw Failure.setup }
                let jobs = EngineJobSystem(configuration: configuration)
                do {
                    let writer = try WorldStateGroup.Writer(store: store, jobs: jobs, estimatedMemoryBytes: bytes)
                    try await writer.submit(before, replacing: nil).value()
                    let ticket = try writer.submit(expected, replacing: before)
                    // Advance a private candidate while storage owns the crossing snapshot.
                    candidate = try deliverReturnEvents(expected, cell: cell, due: due)
                    try await ticket.value()
                } catch {
                    await jobs.shutdown()
                    throw error
                }
                await jobs.shutdown()
                guard jobs.metrics.succeededCount == 2, jobs.metrics.reservedMemoryBytes == 0 else {
                    throw Failure.storage
                }
                report += " via regional writer"
            } else if mode == .interrupt {
                try before.save(to: store, replacing: nil)
                try expected.save(to: store, replacing: before, beforePublish: { _exit(73) })
            }
            guard let saved = try WorldStateGroup.load(from: store) else { throw Failure.storage }
            if saved == before && mode == .restore {
                result = try crossing(saved)
                report += " after return fallback"
            } else {
                result = saved
            }
            guard result == expected else { throw Failure.storage }
        }
        let continued = try deliverReturnEvents(result, cell: cell, due: due)
        if let candidate, candidate != continued { throw Failure.storage }
        return (continued, report + ", 2 ordered return events")
    }

    private static func deliverReturnEvents(_ result: WorldStateGroup, cell: UInt64,
                                            due: UInt64) throws -> WorldStateGroup {
        // A one-event budget must deliver
        // the resident's event first, then the transferred event exactly once.
        guard var owner = result.pages[1], var other = result.pages[2], other.pending.isEmpty,
              owner.deltas[1] == .init(cell: cell, value: 7),
              try other.advance(to: due, maximumEvents: 1, apply: { _, _ in throw Failure.state }),
              try !owner.advance(to: due, maximumEvents: 1, apply: { event, value in value + event.value }),
              owner.deltas[4]?.value == 2, owner.deltas[1]?.value == 7,
              try owner.advance(to: due, maximumEvents: 1, apply: { event, value in value + event.value }),
              owner.deltas[1]?.value == 9, owner.pending.isEmpty,
              try owner.advance(to: due, maximumEvents: 1, apply: { _, _ in throw Failure.state })
        else { throw Failure.state }
        return try WorldStateGroup([owner, other])
    }

    static func run(_ arguments: [String]) async throws {
        do { try await execute(arguments) }
        catch let error as DemoArgumentsError { throw error }
        catch let error as Failure { throw error }
        catch is CocoaError { throw Failure.storage }
        catch is CheckpointStore.Failure { throw Failure.storage }
        catch is CheckpointStore.WriteLimit { throw Failure.storage }
        catch { throw Failure.operation }
    }

    private static func execute(_ arguments: [String]) async throws {
        if arguments.first == "--population" {
            try PopulationCheck.run(Array(arguments.dropFirst()))
            return
        }
        if arguments.first == "--district" {
            try DistrictSimulation.run(Array(arguments.dropFirst()))
            return
        }
        let modes = ["--record", "--record-resolved", "--restore", "--record-transfer", "--restore-transfer",
                     "--record-protected-transfer", "--restore-protected-transfer"]
            + ReturnMode.allCases.map(\.rawValue)
        guard arguments.isEmpty || (arguments.count == 2 && modes.contains(arguments[0])
            && !arguments[1].isEmpty && !arguments[1].hasPrefix("-")) else { throw DemoArgumentsError.usage }
        guard try linkedCrossings(reverse: false) == [1, 2],
              try linkedCrossings(reverse: true) == [1, 2] else { throw Failure.conflict }
        let (trace, original, live) = try simulate(reverse: false)
        let (other, replay, reversedMind) = try simulate(reverse: true)
        guard try ReplayCheckpointComparator.compare(expected: trace, actual: other) == .matched(checkpointCount: 24),
              original == replay, let retained = live.knowledge(in: original.region),
              retained.observations.count == 1, retained == reversedMind.knowledge(in: original.region)
        else { throw Failure.state }
        var page = original
        try page.setKnowledge(retained, for: 1)
        try page.set(entity: 4, cell: 2, value: 0)
        var resolved: WorldStatePage?
        if !arguments.isEmpty {
            let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
            if arguments[0] == "--record" {
                guard mkdir(directory.path, 0o700) == 0 else { throw Failure.storage }
                try page.save(to: CheckpointStore(directory: directory))
            } else if arguments[0] == "--restore" {
                guard let saved = try WorldStatePage.load(from: CheckpointStore(directory: directory), region: 1)
                else { throw Failure.storage }
                if saved.tick == 12 {
                    resolved = saved
                } else {
                    if saved.actorStates.isEmpty {
                        var legacy = try simulate(reverse: false, trackActivity: false).1
                        if !saved.knowledge.isEmpty {
                            try legacy.setKnowledge(retained, for: 1)
                            try legacy.set(entity: 4, cell: 2, value: 0)
                        }
                        guard saved == legacy else { throw Failure.storage }
                    } else {
                        guard saved == page else { throw Failure.storage }
                    }
                    page = saved
                }
            }
        }
        let route = try path()
        func resume(_ event: WorldStatePage.Event, _ old: WorldStatePage.Delta) throws -> WorldStatePage.Delta {
            if event.entity == 4 {
                guard old.value == 0, event.value == 1 else { throw Failure.state }
                return .init(cell: old.cell, value: 1)
            }
            guard event.entity == 1 else { return .init(cell: old.cell, value: event.value) }
            guard let step = Int(exactly: event.value), route.indices.contains(step) else { throw Failure.route }
            return .init(cell: route[step], value: event.value)
        }
        var continuous = page
        if let known = page.knowledge[1] {
            guard var restored = NPCDecision(resuming: known, in: page.region, through: page.tick,
                                             sightRadius: 6, cosHalfFOV: 0) else { throw Failure.state }
            var uninterrupted = live
            try rendezvous(&uninterrupted, page: &continuous)
            try rendezvous(&restored, page: &page)
            guard restored.knowledge(in: page.region) == uninterrupted.knowledge(in: page.region)
            else { throw Failure.state }
        } else {
            // Old saves contain the original return trip but no evidence of a call.
            try continuous.enqueue(id: 3, tick: 11, entity: 1, value: 3)
            try page.enqueue(id: 3, tick: 11, entity: 1, value: 3)
        }
        for tick: UInt64 in 9...11 {
            guard try continuous.advanceEntities(to: tick, maximumEvents: 2, apply: resume)
            else { throw Failure.state }
        }
        guard try !page.advanceEntities(to: 11, maximumEvents: 1, apply: resume),
              try !page.advanceEntities(to: 11, maximumEvents: 1, apply: resume),
              try page.advanceEntities(to: 11, maximumEvents: 1, apply: resume), page == continuous
        else { throw Failure.state }
        if let known = page.knowledge[1] {
            // Missing directory data is not an observation of departure.
            var incomplete = WorldStatePage(region: page.region, tick: page.tick)
            guard let walker = page.deltas[1],
                  let aged = NPCDecision(resuming: known, in: page.region, through: page.tick,
                                         sightRadius: 6, cosHalfFOV: 0)?.knowledge(in: page.region),
                  aged.observations.count == 1 else { throw Failure.state }
            try incomplete.set(entity: 1, cell: walker.cell, value: walker.value)
            try incomplete.setKnowledge(aged, for: 1)
            let before = incomplete
            try acknowledge(&incomplete)
            guard incomplete == before else { throw Failure.state }

            if let task = page.actorStates[1]?.activity {
                var cancelled = page
                try cancelled.finishActivity(task)
                let afterCancellation = cancelled
                try acknowledge(&cancelled)
                guard cancelled == afterCancellation, cancelled.knowledge[1] == known,
                      cancelled.pending.isEmpty, cancelled.actorStates[1]?.relationships.isEmpty == true
                else { throw Failure.state }
            }
            var departed = page
            try departed.set(entity: 4, cell: 3, value: 0)
            try acknowledge(&departed)
            try acknowledge(&departed)
            guard departed.pending.isEmpty, departed.knowledge[1] == nil,
                  departed.actorStates[1]?.activity == nil, departed.actorStates[1]?.relationships[4] == nil else { throw Failure.state }
            try acknowledge(&continuous)
            try acknowledge(&page)
            try acknowledge(&page)
            guard page.pending.count == 1,
                  let expired = NPCDecision(resuming: known, in: page.region, through: 12,
                                            sightRadius: 6, cosHalfFOV: 0),
                  expired.knowledge(in: page.region)?.observations.isEmpty == true else { throw Failure.state }
        }
        guard try continuous.advanceEntities(to: 12, maximumEvents: 2, apply: resume),
              try page.advanceEntities(to: 12, maximumEvents: 1, apply: resume),
              try page.advanceEntities(to: 12, maximumEvents: 1, apply: resume),
              page.deltas[4]?.value == (page.knowledge.isEmpty ? nil : 1),
              page == continuous, page.deltas[3]?.value == 0, page.deltas[1] == .init(cell: 2, value: 3) else { throw Failure.state }
        if let resolved {
            guard resolved == page else { throw Failure.storage }
            page = resolved
        }
        if arguments.first == "--record-resolved" {
            let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
            guard mkdir(directory.path, 0o700) == 0 else { throw Failure.storage }
            try page.save(to: CheckpointStore(directory: directory))
        }
        var social = ""
        if !page.actorStates.isEmpty {
            guard page.actorStates[1]?.activity == nil, page.actorStates[1]?.relationships == [4: 1],
                  try nextContact(page) == 4 else { throw Failure.state }
            var unknown = page
            try unknown.forgetRelationship(for: 1, target: 4)
            guard try nextContact(unknown) == 6 else { throw Failure.state }
            social = ", next contact 4 (control 6)"
        }
        var visiting: WorldStateGroup?
        var returning: (WorldStatePage, WorldStatePage, UInt64)?
        _ = try path(continuing: page) { tick, from, to in
            guard !page.actorStates.isEmpty else { return }
            if from == 3 && to == 4 {
                guard visiting == nil else { throw Failure.state }
                let (group, report) = try handoff(page, tick: tick, from: from, to: to, arguments: arguments)
                visiting = group
                social += ", " + report
            } else {
                guard from == 4, to == 3, returning == nil, var west = visiting?.pages[1],
                      var east = visiting?.pages[2] else { throw Failure.state }
                try west.advance(to: tick, maximumEvents: 1) { _, _ in throw Failure.state }
                try east.advance(to: tick, maximumEvents: 1) { _, _ in throw Failure.state }
                returning = (west, east, to)
            }
        }
        guard (returning != nil) == !page.actorStates.isEmpty else { throw Failure.state }
        if let (west, east, cell) = returning {
            let (group, report) = try await returnHome(west: west, east: east, cell: cell, arguments: arguments)
            guard group.pages[2]?.deltas[1] == nil, group.pages[1]?.deltas[1] == .init(cell: cell, value: 9),
                  group.pages[1]?.actorStates[1]?.relationships[4] == 2,
                  group.pages[1]?.actorStates[1]?.activity == nil,
                  group.pages[1]?.knowledge[1] == page.knowledge[1] else { throw Failure.state }
            social += report
        }
        let count = page.lastIssuedID
        let report = page.knowledge.isEmpty ? "legacy route" : "1 remembered call, 1 acknowledgement, departed call dismissed"
        print("Living world check passed. 4 sectors, 3 resident, 1 recovered load, 3 vehicle yield ticks, 24 checkpoints, 2 sheltered steps, \(count) dormant events, 5 spatial cues, 1 unloaded destination, 1 mid-leg eviction recovered, \(report)\(social).")
    }
}
