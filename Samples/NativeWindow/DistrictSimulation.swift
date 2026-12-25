import AegisAssets
import AegisCore
import Foundation

/// Synthetic lab rules only. Each district tick represents one hour.
struct DistrictSimulation {
    enum Failure: Error { case invariant, storage, interrupted }
    enum Scenario { case storm, dry, isolated }
    struct Resident: Codable, Equatable {
        let id: UInt64
        var place: UInt64 = 0
        var witnessed = false
        var informed = false
        var trust = 0
        var wet = false
        var lastDetail: UInt64 = 0
        var noticedLocation: UInt64?
    }

    struct State: Codable, Equatable {
        var tick: UInt64 = 0
        var residents = [Resident(id: 1), Resident(id: 2), Resident(id: 3, place: 4)]
        var crossing = Data()
        var occupied = [UInt64]()
        var waiting = [UInt64]()
        var passes = 0
        var admissions = 0
        var incident = false
        var barrierDamage = 0
        var reports = 0
        var responder: UInt64 = 4
        var repairs = 0
        var detours = 0
        var cars: [UInt64] = [0, 0]
        var stock = 2
        var sales = 0
        var price = 1
        var wages = 0
        var population = 12
        var workers = 5
        var migration = 0
        var building = 0
        var deterioration = 0
        var forage = 4
        var herd = 2
        var wildlife: UInt64 = 4
        var animalMeals = 0
        var watered = 0
        var retreats = 0
        var season = 0
        var powered = true
        var water = true
        var householdShortfall = 0
        var poweredShortfall = 0
        var marketWater = false
        var lastBuyer: UInt64?
        var purchases = [0, 0, 0]
        var lit = false
        var customers = 0
        var closures = 0
        var wetDelays = 0
        var conversations = 0
        var shelterVisits = 0
        var details = 0
        var queuedHours = 0
        var deliveries = 0
    }

    private(set) var state: State
    private let road: DistrictNetwork
    private let routine: PopulationRoutine
    private let weather: EnvironmentTimeline
    private var population: PopulationRoster
    private var signal: IntersectionControl
    private var permits: [IntersectionControl.Permit] = []
    private var farm: WorldStatePage
    private static let damaged = DistrictNetwork.Link(1, 2)

    init(scenario: Scenario, saved: State = State(), reverse: Bool = false) throws {
        state = saved
        if scenario == .isolated && saved.tick == 0 {
            state.residents[0].place = 4
            state.residents[1].place = 4
        }
        // Home, junction, market, bypass, forest, reservoir.
        let pairs: [(UInt64, UInt64)] = [(0,1), (1,2), (1,3), (3,2), (2,4), (4,5)]
        let links = pairs.flatMap { [DistrictNetwork.Link($0, $1), DistrictNetwork.Link($1, $0)] }
        road = try DistrictNetwork(nodes: [0,1,2,3,4,5], links: reverse ? Array(links.reversed()) : links)
        routine = try PopulationRoutine(period: 24, entries: [
            .init(start: 0, action: 0), .init(start: 7, action: 2),
            .init(start: 16, action: 4), .init(start: 19, action: 0)])
        let clear = EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                       rainPermille: 0, wetnessPermille: 0)!
        let rain = EnvironmentWeather(windXCentimetersPerSecond: 300, windZCentimetersPerSecond: 0,
                                      rainPermille: 1000, wetnessPermille: 1000)!
        guard let timeline = EnvironmentTimeline(revision: 1, startMillisecondOfDay: 0, initial: clear,
            legs: [.init(durationMilliseconds: 7_200_000, target: scenario == .dry ? clear : rain)!,
                   .init(durationMilliseconds: 32_400_000, target: clear)!], ending: .hold)
        else { throw Failure.invariant }
        weather = timeline
        population = try PopulationRoster(capacity: 3, maximumPerCell: 3, maximumChanges: 3)
        let members = state.residents.map { PopulationRoster.Member(id: $0.id, cell: $0.place) }
        try population.apply(tick: saved.tick, spawning: reverse ? Array(members.reversed()) : members)
        signal = try IntersectionControl(movements: [
            .init(id: 1, kind: .lane, zones: 1), .init(id: 2, kind: .crossing, zones: 1)
        ], capacity: 4, maximumWaitTicks: 12)
        if saved.tick > 0 {
            permits = try signal.restoreCheckpoint(saved.crossing, junctionID: 1, tick: saved.tick,
                occupied: saved.occupied.map(Self.request), waiting: saved.waiting.map(Self.request))
        }
        // The remote supplier has no active actors. Its immutable dispatch calendar
        // can be reconstructed from the number of deliveries already consumed.
        farm = WorldStatePage(region: 9, tick: saved.tick)
        try farm.set(entity: 1, cell: 1, value: 0)
        for day in saved.deliveries..<4 {
            try farm.enqueue(id: UInt64(day + 1), tick: UInt64(day * 24 + 8), entity: 1, value: 3)
        }
    }

    private static func request(_ id: UInt64) -> IntersectionControl.Request {
        .init(agent: id, movement: id >= 10 ? 1 : 2)
    }

    private func next(_ place: UInt64, _ goal: UInt64) throws -> UInt64 {
        let blocked: Set<DistrictNetwork.Link> = state.incident ? [Self.damaged, .init(2,1)] : []
        guard let path = try road.route(from: place, to: goal, closed: blocked, maximumVisits: 6)
        else { throw Failure.invariant }
        return path.dropFirst().first ?? place
    }

    // Link 0 <-> 1 is the shared stop line. An admitted actor remains in
    // transit until clearance, even if its desired destination changes.
    private mutating func travel(goals: [UInt64], wet: Bool, reverse: Bool) throws {
        let t = state.tick
        let ids: [UInt64] = [1, 2, 3, 10, 11]
        let places = state.residents.map(\.place) + state.cars
        var destinations = places
        var incoming = [UInt64]()
        var cancelled = [UInt64]()
        var cleared = [IntersectionControl.Permit]()
        for (i, id) in ids.enumerated() {
            let place = places[i]
            if let permit = permits.first(where: { $0.agent == id }) {
                guard place <= 1 else { throw Failure.invariant }
                if wet && permit.movement == 1 && t - permit.tick < 2 {
                    state.wetDelays += 1
                    continue
                }
                destinations[i] = 1 - place
                cleared.append(permit)
                continue
            }
            let step = try next(place, goals[i])
            let crossing = place != step && place <= 1 && step <= 1
            let waiting = state.waiting.contains(id)
            if crossing {
                if !waiting { incoming.append(id) }
            } else {
                if waiting { cancelled.append(id) }
                if id >= 10 && step == 3 && place == 1 { state.detours += 1 }
                destinations[i] = step
            }
        }
        if reverse { incoming.reverse() }
        let result = try signal.advance(tick: t, green: [t % 3 == 1 ? 1 : 2],
            obstructedZones: state.incident ? 1 : 0, arrivals: incoming.map(Self.request),
            cleared: cleared, cancelled: cancelled)
        permits = result.active
        state.occupied = permits.map(\.agent)
        state.waiting = result.waiting
        state.queuedHours += result.waiting.count
        state.admissions += result.admitted.count
        state.passes += cleared.count
        guard permits.count <= 1, state.passes + permits.count == state.admissions else { throw Failure.invariant }
        state.crossing = try signal.checkpoint(junctionID: 1, tick: t)
        var moves = [PopulationRoster.Member]()
        for i in state.residents.indices where destinations[i] != places[i] {
            state.residents[i].place = destinations[i]
            moves.append(.init(id: ids[i], cell: destinations[i]))
        }
        try population.apply(tick: t, moving: moves)
        state.cars = Array(destinations.suffix(2))
    }

    private mutating func respond(wet: Bool) throws {
        if wet && permits.contains(where: { $0.agent == 10 }) && state.barrierDamage == 0 {
            state.incident = true
            state.barrierDamage = 2
            if state.residents[0].place == 0 {
                state.residents[0].witnessed = true
                state.reports += 1
            }
        }
        if state.incident && state.reports > 0 {
            if state.responder == 1 {
                state.incident = false
                state.repairs += 1
            } else {
                state.responder = try next(state.responder, 1)
            }
        }
        if !state.incident && state.barrierDamage > 0 && !wet { state.barrierDamage -= 1 }
        state.powered = state.barrierDamage == 0
        // The pump serves households first. Summer demand and new households
        // can exhaust its capacity even after power returns.
        let demand = state.population + (state.season == 1 ? 6 : 0)
        let supply = try DistrictSupply.allocate(units: state.powered ? 19 : 0, requests: [
            .init(id: 1, units: demand, priority: 1), .init(id: 2, units: 2)])
        let unmet = demand - (supply.grants[1] ?? 0)
        state.householdShortfall += unmet
        if state.powered { state.poweredShortfall += unmet }
        state.water = supply.grants[1] != nil
        state.marketWater = supply.grants[2] == 2
        if !state.powered { state.closures += 1 }
    }

    private mutating func people(hour: Int, raining: Bool, wet: Bool, reverse: Bool) throws {
        if state.residents[0].witnessed && !state.residents[1].informed &&
            state.residents[0].place == state.residents[1].place {
            state.residents[1].informed = true
            state.residents[1].trust += 1
            state.conversations += 1
        }
        var goals = [UInt64]()
        for i in state.residents.indices {
            var person = state.residents[i]
            let t = state.tick
            let overrides: [PopulationRoutine.Interruption] = raining && i == 0
                ? [.init(action: 3, priority: 1, start: t, end: t + 1)] : []
            var goal = try routine.action(at: t, interruptions: overrides)
            if goal == 2 && !state.marketWater { goal = 0 }
            let close = hour < 12
            let relevance = SimulationRelevance(id: person.id, critical: state.waiting.contains(person.id),
                visible: false, distance: close ? Double(i * 3) : 100, predictedDistance: close ? Double(i * 3) : 100,
                lastDetailTick: person.lastDetail)
            let interval = try relevance.detailInterval(near: 2, regional: 8, regionalInterval: 3, distantInterval: 8)
            if t - person.lastDetail >= interval {
                person.noticedLocation = state.cars[0]
                person.lastDetail = t
                state.details += 1
            }
            // A trusted companion follows the witness to cover during rain.
            if i == 1 && person.trust > 0 && raining { goal = goals[0] }
            goals.append(goal)
            state.residents[i] = person
        }
        try travel(goals: goals + [2, 2], wet: wet, reverse: reverse)
        for i in state.residents.indices {
            let place = state.residents[i].place
            state.residents[i].wet = raining && place != 3 && place != 0
            if place == 3 && raining { state.shelterVisits += 1 }
        }
    }

    private mutating func economy(hour: Int) throws {
        if hour == 8 {
            let previous = farm.deltas[1]?.value ?? 0
            guard try farm.advance(to: state.tick, maximumEvents: 1, apply: { $1 + $0.value }),
                  let amount = farm.deltas[1]?.value, amount - previous == 3 else { throw Failure.invariant }
            state.stock += Int(amount - previous)
            state.deliveries += 1
        }
        let open = state.powered && state.marketWater && (7..<18).contains(hour)
        state.customers = open ? population.count(in: 2) : 0
        state.lit = state.customers > 0 && hour >= [15, 17, 14, 12][state.season]
        state.price = max(1, 2 + state.customers - state.stock)
        if state.customers > 0 {
            let buyers = state.residents.filter { $0.place == 2 }.map { DistrictSupply.Request(id: $0.id, units: 1) }
            guard buyers.count == state.customers else { throw Failure.invariant }
            let sale = try DistrictSupply.allocate(units: min(1, state.stock), requests: buyers,
                                                   after: state.lastBuyer)
            if let buyer = sale.lastServed, sale.grants[buyer] == 1 {
                state.lastBuyer = buyer
                state.purchases[Int(buyer) - 1] += 1
                state.sales += 1
                state.stock -= 1
                state.wages += state.price
            }
        }
        if hour == 0 {
            state.deterioration += 1
            if state.wages >= 3 && state.workers >= 3 {
                state.wages -= 3
                state.building += 1
                state.deterioration -= 1
            }
            if state.building > state.migration {
                state.population += 2
                state.workers += 1
                state.migration += 1
            }
        }
    }

    private mutating func ecology(raining: Bool) throws {
        let growth = [2, 3, 1, 0][state.season]
        if state.tick % 6 == 0 { state.forage = min(12, state.forage + growth) }
        let thirsty = state.tick % 8 < 2
        let disturbed = state.residents.contains(where: { $0.place == 4 })
        let goal: UInt64 = raining || disturbed ? 3 : thirsty ? 5 : 4
        let previous = state.wildlife
        state.wildlife = try next(previous, goal)
        if disturbed && !raining && previous == 4 && state.wildlife == 2 { state.retreats += 1 }
        if state.wildlife == 5 && state.water { state.watered += 1 }
        if state.wildlife == 4 && state.tick % 4 == 0 {
            let eaten = min(state.forage, state.herd)
            state.forage -= eaten
            state.animalMeals += eaten
            if eaten < state.herd { state.herd = max(1, state.herd - 1) }
            else if state.forage >= 4 { state.herd = min(4, state.herd + 1) }
        }
    }

    mutating func advance(to target: UInt64, reverse: Bool = false) throws {
        guard target >= state.tick, target <= 96 else { throw Failure.invariant }
        while state.tick < target {
            var staged = self
            staged.state.tick += 1
            let t = staged.state.tick
            let hour = Int(t % 24)
            staged.state.season = Int((t - 1) / 24)
            let frame = weather.frame(elapsedMilliseconds: t * 3_600_000)
            try staged.respond(wet: frame.wetnessFraction >= 0.75)
            try staged.people(hour: hour, raining: frame.rainFraction > 0,
                              wet: frame.wetnessFraction >= 0.75, reverse: reverse)
            try staged.economy(hour: hour)
            try staged.ecology(raining: frame.rainFraction > 0)
            self = staged
        }
    }
}
