import AegisCore
import CryptoKit
import Darwin
import Foundation

/// The two regional shards each fit one PopulationCadence window. They
/// share the same accepted clock and never own the same identity.
enum ConnectedPopulation {
    enum Failure: Error { case state, timing, budget }
    struct Resident {
        var tick = 0
        var progress = 0
        var deliveries = 0
        var action: UInt64 = 0

        mutating func advance(id: Int, to now: Int, routine: PopulationRoutine) throws {
            guard tick < now else { throw Failure.state }
            let phase = id % 120
            deliveries += (now + phase) / 120 - (tick + phase) / 120
            progress += (now - tick) * (1 + id % 3)
            action = try routine.action(at: UInt64(now + phase))
            tick = now
        }
    }

    struct World {
        let street: PopulationStreet
        let active, region: PopulationCadence
        let routine: PopulationRoutine
        var residents = Array(repeating: Resident(), count: 276000)
        var ids = Array(0..<276000)
        var actions = Array(repeating: UInt64(1), count: 1000)
        var exchanges = 0
        var visits = 0
        var roster: PopulationRoster
        var moves = 0

        init() throws {
            street = try PopulationStreet(connected: true)
            active = try PopulationCadence(bands: [.init(count: 1000, interval: 1),
                .init(count: 25000, interval: 60)], budget: 1417)
            region = try PopulationCadence(bands: [.init(count: 125000, interval: 600)], budget: 209)
            routine = try PopulationRoutine(period: 720, entries: [.init(start: 0, action: 1),
                                                                   .init(start: 480, action: 2)])
            roster = try PopulationRoster(capacity: 1000, maximumPerCell: 100, maximumChanges: 250)
            for batch in 0..<4 {
                let members = (batch*250..<(batch+1)*250).map { id in
                    PopulationRoster.Member(id: UInt64(id), cell: PopulationCheck.District.cell(id: id, distance: 0, action: 1))
                }
                try roster.apply(tick: UInt64(batch), spawning: members)
            }
        }

        mutating func update(_ slot: Int, _ tick: Int) throws {
            let id = ids[slot]
            try residents[id].advance(id: id, to: tick, routine: routine)
            if slot < 1000 { actions[slot] = residents[id].action }
            visits += 1
        }

        mutating func step(_ tick: Int, scan: Bool) throws {
            var departing = [UInt64]()
            if tick % 30 == 0 {
                // Publish only caught-up commuters. Return the same pair on
                // the next exchange to test a complete round trip.
                let a = 50 + exchanges / 2
                let b = 1000 + (exchanges / 2) * 97
                let id = ids[b]
                if residents[id].tick < tick - 1 {
                    try residents[id].advance(id: id, to: tick - 1, routine: routine)
                }
                guard residents[id].progress == (tick - 1) * (1 + id % 3),
                      residents[ids[a]].tick == tick - 1 else { throw Failure.state }
                departing = [UInt64(ids[a])]
                ids.swapAt(a, b)
                exchanges += 1
            }
            let previous = visits
            if scan {
                for i in ids.indices {
                    if i < 1000 || (i < 26000 ? (i-1000)%60 == (tick-1)%60
                        : ((i-26000)%125000)%600 == (tick-1)%600) { try update(i, tick) }
                }
            } else {
                let local = active, remote = region
                try local.visit(at: UInt64(tick)) { try update($0, tick) }
                for offset in [26000,151000] {
                    try remote.visit(at: UInt64(tick)) { try update(offset + $0, tick) }
                }
            }
            let expected = 1000 + ((tick-1)%60 < 40 ? 417 : 416) + ((tick-1)%600 < 200 ? 418 : 416)
            guard visits - previous == expected else { throw Failure.state }
            var arrivals = [PopulationRoster.Member](), changes = [PopulationRoster.Member]()
            for slot in 50..<1000 {
                let id = ids[slot]
                let cell = PopulationCheck.District.cell(id: id, distance: UInt64(residents[id].progress),
                                                         action: actions[slot])
                let member = PopulationRoster.Member(id: UInt64(id), cell: cell)
                if let old = roster.cell(of: member.id) {
                    if cell != old { changes.append(member) }
                } else { arrivals.append(member) }
            }
            guard arrivals.count == departing.count else { throw Failure.state }
            try roster.apply(tick: UInt64(tick + 4), spawning: arrivals, moving: changes, despawning: departing)
            moves += changes.count
            try street.step(tick: UInt64(tick), actions: actions)
        }

        func verify() throws -> String {
            guard exchanges == 24, moves > 0, street.paths == 36000, street.poses == 36000,
                  street.carSteps == 108000, street.pedestrianWaits > 0, street.vehicleYields > 0,
                  street.crossings.count == 50, street.following > 0 else { throw Failure.state }
            var digest = SHA256()
            var buffer = Data()
            for id in ids.indices {
                let r = residents[id]
                let limit = id < 1000 ? 1 : id < 26000 ? 60 : 600
                guard ids[id] == id, (0..<limit).contains(720-r.tick),
                      r.progress == r.tick * (1 + id%3), r.deliveries == (r.tick + id%120)/120,
                      r.action == ((r.tick + id%120)%720 < 480 ? 1 : 2),
                      (roster.cell(of: UInt64(id)) != nil) == (id < 1000) else { throw Failure.state }
                for word in [UInt64(id), UInt64(r.tick), UInt64(r.progress), UInt64(r.deliveries), r.action] {
                    withUnsafeBytes(of: word.littleEndian) { buffer.append(contentsOf: $0) }
                }
                if buffer.count >= 40960 { digest.update(data: buffer); buffer.removeAll(keepingCapacity: true) }
            }
            digest.update(data: buffer)
            for v in street.positions + [street.travel, street.poseSum, Double(moves)] {
                withUnsafeBytes(of: v.bitPattern.littleEndian) { digest.update(bufferPointer: $0) }
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}

extension ConnectedPopulation {
    static func run(_ args: [String]) throws {
        guard args.isEmpty || args == ["--scan"] else { throw DemoArgumentsError.usage }
        let scan = !args.isEmpty
        var world = try World()
        var cpu = [Double](), wall = [Double]()
        for t in 1...720 {
            let before = try PopulationCheck.usage()
            let start = DispatchTime.now().uptimeNanoseconds
            try world.step(t, scan: scan)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            let after = try PopulationCheck.usage()
            if t > 120 {
                cpu.append(after.cpu - before.cpu)
                wall.append(Double(elapsed) / 1e6)
            }
        }
        let street = world.street
        let people = street.humans
        let totals = [\ConnectedHuman.contacts, \.wetMarks, \.remembered, \.corrections, \.holds, \.historyUses]
            .map { key in people.reduce(0) { $0 + $1[keyPath: key] } }
        let energy = people.reduce(0.0) { $0 + $1.energy }
        guard let cost = FrameStatistics(milliseconds: cpu, budget: 4),
              let elapsed = FrameStatistics(milliseconds: wall, budget: 4), cost.p95Milliseconds > 0 else { throw Failure.timing }
        let checksum = try? world.verify()
        let peak = try PopulationCheck.usage().peak
        let good = cost.p95Milliseconds <= 4 && peak <= 512 << 20
        var report: [String: Any] = [
            "scan": scan, "visits": world.visits, "moves": world.moves, "exchanges": world.exchanges,
            "paths": street.paths, "poses": street.poses, "vehicles": street.carSteps,
            "waits": street.pedestrianWaits, "yields": street.vehicleYields,
            "crossed": street.crossings.count, "following": street.following,
            "contacts": totals[0], "tracks": totals[1], "remembered": totals[2],
            "corrections": totals[3], "holds": totals[4], "history": totals[5], "response": energy,
            "p95CPU": cost.p95Milliseconds, "p99CPU": cost.p99Milliseconds, "over4": cost.overBudget,
            "p95Wall": elapsed.p95Milliseconds, "peakBytes": peak, "withinBudget": good]
        let valid = checksum != nil && totals.allSatisfy { $0 > 0 } && totals[5] == 35900 && energy.isFinite
        report["valid"] = valid
        report["digest"] = checksum
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: .sortedKeys), as: UTF8.self))
        guard valid else { throw Failure.state }
        if !scan && !good { throw Failure.budget }
    }
}
