import AegisAssets
import Darwin
import Foundation

extension DistrictSimulation {
    private static func encode(_ state: State) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(state)
    }

    static func run(_ args: [String]) throws {
        guard args.isEmpty || (args.count == 2 && ["--record", "--restore"].contains(args[0])
            && !args[1].isEmpty && !args[1].hasPrefix("-")) else { throw DemoArgumentsError.usage }
        var storm = try Self(scenario: .storm)
        var reverse = try Self(scenario: .storm, reverse: true)
        var dry = try Self(scenario: .dry)
        var isolated = try Self(scenario: .isolated)
        var pages = [Data]()
        var reference = [State]()
        var litHours = 0, peakPrice = 0
        for t in UInt64(1)...96 {
            try storm.advance(to: t)
            try reverse.advance(to: t, reverse: true)
            try dry.advance(to: t)
            try isolated.advance(to: t)
            guard storm.state == reverse.state else { throw Failure.invariant }
            reference.append(storm.state)
            if t == 2 {
                guard storm.state.occupied == [10], storm.state.cars[0] == 0,
                      dry.state.cars[0] == 1, storm.state.wetDelays == 1, dry.state.wetDelays == 0,
                      storm.state.incident, !storm.state.powered else { throw Failure.invariant }
            }
            if t == 2 || t == 3 { pages.append(try encode(storm.state)) }
            if storm.state.lit { litHours += 1 }
            peakPrice = max(peakPrice, storm.state.price)
        }
        let final = storm.state
        guard final.reports == 1, final.repairs == 1, final.detours == 1, final.closures > 0,
              !final.incident, final.powered, final.water, final.barrierDamage == 0,
              final.residents[0].witnessed, final.residents[1].informed, final.residents[1].trust == 1,
              !final.residents[2].informed, !final.residents[2].witnessed,
              final.conversations == 1, final.shelterVisits > 0, final.queuedHours > 0,
              final.passes >= 8, final.cars == [2, 2],
              final.details < 96 * 3, final.deliveries == 4, final.stock + final.sales == 14,
              final.sales > 0, final.purchases.reduce(0, +) == final.sales,
              final.purchases.filter({ $0 > 0 }).count >= 2, final.householdShortfall > final.poweredShortfall,
              final.poweredShortfall > 0, isolated.state.poweredShortfall == 0,
              reference.contains(where: { $0.powered && !$0.marketWater }),
              peakPrice > 1, litHours > 0, final.building > 0, final.population > 12,
              reference.contains(where: { $0.herd != State().herd }),
              final.watered > 0, final.animalMeals > 0, final.retreats > 0, final.season == 3,
              dry.state.reports == 0, dry.state.detours == 0, dry.state.closures == 0,
              isolated.state.incident, isolated.state.reports == 0, isolated.state.repairs == 0,
              isolated.state.sales == 0, isolated.state.deterioration > final.deterioration
        else { throw Failure.invariant }

        if !args.isEmpty {
            let directory = URL(fileURLWithPath: args[1], isDirectory: true)
            if args[0] == "--record" {
                guard mkdir(directory.path, 0o700) == 0 else { throw Failure.storage }
                let store = try CheckpointStore(directory: directory)
                func validate(_ data: Data) throws {
                    guard pages.contains(data) else { throw Failure.storage }
                }
                try store.save(pages[0], validate: validate)
                do {
                    try store.save(pages[1], validate: validate, beforePublish: { throw Failure.interrupted })
                    throw Failure.storage
                } catch Failure.interrupted {}
                guard try store.load() == pages[0] else { throw Failure.storage }
                try store.save(pages[1], validate: validate)
                guard try CheckpointStore(directory: directory).load() == pages[1] else { throw Failure.storage }
            }
            guard let data = try CheckpointStore(directory: directory).load(), pages.contains(data)
            else { throw Failure.storage }
            // This fixed lab accepts only its two exact, independently reconstructed states.
            let saved = try JSONDecoder().decode(State.self, from: data)
            var resumed = try Self(scenario: .storm, saved: saved)
            for expected in reference.dropFirst(Int(saved.tick)) {
                try resumed.advance(to: expected.tick)
                guard resumed.state == expected else { throw Failure.invariant }
            }
            print("resumed from tick \(saved.tick)")
        }
        print("96 district ticks, 4 seasons, \(final.passes) crossings, \(final.detours) detour, \(final.repairs) repair")
        print("\(final.sales) sales, \(litHours) lit hours, \(final.population) residents, \(final.animalMeals) forage consumed")
    }
}
