import AegisAssets
import AegisCore
import CryptoKit
import Darwin
import Foundation

/// Synthetic headless workload. The 50 nearby people are part of the active 500.
/// The other bands and vehicles have disjoint identity ranges.
enum PopulationCheck {
    enum Failure: Error { case navigation, traffic, accounting, storage, measurement, budget }

    struct Record {
        var tick: UInt64 = 0
        var events: UInt64 = 0
        var action: UInt64 = 0
        var distance: UInt64 = 0
    }

    struct District {
        let street: PopulationStreet
        let cadence: PopulationCadence
        let routine: PopulationRoutine
        var records = Array(repeating: Record(), count: 110_500)
        var slots = Array(0..<110_500)
        var actions = Array(repeating: UInt64(0), count: 500)
        var roster: PopulationRoster
        var moves = 0
        var swaps = 0

        // The low-detail commuters follow a closed 32-block loop. Station
        // offsets are stable across promotion. The return trip uses a parallel lane.
        static func cell(id: Int, distance: UInt64, action: UInt64) -> UInt64 {
            if id < 50 { return 0 }
            let block = (UInt64(id) * 37 + distance) / 60 % 32
            return 1 + block + (action == 2 ? 32 : 0)
        }
        var visits = 0

        init() throws {
            street = try PopulationStreet()
            cadence = try PopulationCadence(bands: [.init(count: 500, interval: 1),
                .init(count: 10_000, interval: 60), .init(count: 100_000, interval: 600)], budget: 834)
            routine = try PopulationRoutine(period: 360, entries: [.init(start: 0, action: 1), .init(start: 180, action: 2)])
            roster = try PopulationRoster(capacity: 500, maximumPerCell: 50, maximumChanges: 250)
            for batch in 0..<2 {
                let members = (0..<250).map { index -> PopulationRoster.Member in
                    let id = UInt64(250 * batch + index)
                    return .init(id: id, cell: Self.cell(id: Int(id), distance: 0, action: 1))
                }
                try roster.apply(tick: UInt64(batch), spawning: members)
            }
        }

        // Reduce all elapsed schedule boundaries, even on a slot that changed bands.
        // One periodic delivery every 120 ticks, with a stable per-person phase.
        mutating func update(_ slot: Int, tick: UInt64) throws {
            let id = slots[slot]
            let phase = UInt64(id % 120)
            var record = records[id]
            guard record.tick < tick else { throw Failure.accounting }
            record.events += (tick + phase) / 120 - (record.tick + phase) / 120
            record.distance += (tick - record.tick) * (1 + UInt64(id % 3))
            record.tick = tick
            record.action = try routine.action(at: tick + phase)
            records[id] = record
            if slot < 500 { actions[slot] = record.action }
            visits += 1
        }

        mutating func advance(_ tick: UInt64, scan: Bool) throws {
            var departures = [UInt64]()
            if tick.isMultiple(of: 60) {
                let active = 50 + swaps % 450
                let asleep = 500 + (swaps * 97) % 10_000
                departures.append(UInt64(slots[active]))
                slots.swapAt(active, asleep)
                swaps += 1
            }
            let before = visits
            if scan {
                for index in 0..<110_500 {
                    if index < 500 || (index < 10_500
                        ? (index - 500) % 60 == Int(tick - 1) % 60
                        : (index - 10_500) % 600 == Int(tick - 1) % 600) {
                        try update(index, tick: tick)
                    }
                }
            } else {
                let schedule = cadence
                try schedule.visit(at: tick) { try update($0, tick: tick) }
            }
            let background = (tick - 1) % 60 < 40 ? 167 : 166
            let regional = (tick - 1) % 600 < 400 ? 167 : 166
            guard visits - before == 500 + background + regional else { throw Failure.accounting }
            var arrivals = [PopulationRoster.Member]()
            var changes = [PopulationRoster.Member]()
            for slot in 50..<500 {
                let id = slots[slot]
                let destination = Self.cell(id: id, distance: records[id].distance, action: actions[slot])
                let member = PopulationRoster.Member(id: UInt64(id), cell: destination)
                if let previous = roster.cell(of: member.id) {
                    if previous != destination { changes.append(member) }
                } else { arrivals.append(member) }
            }
            guard arrivals.count == departures.count else { throw Failure.accounting }
            try roster.apply(tick: tick + 1, spawning: arrivals, moving: changes, despawning: departures)
            moves += changes.count
            try street.step(tick: tick, actions: actions)
        }

        func validate() throws {
            guard moves > 0, visits == 600_040, Set(slots).count == records.count, swaps == 12, roster.members.count == 500,
                  street.poses == 36_000, street.paths == 36_000, street.carSteps == 72_000,
                  street.travel > 100, street.braking > 0, street.poseSum > 0 else { throw Failure.accounting }
            for (slot, id) in slots.enumerated() {
                let stride = slot < 500 ? 1 : slot < 10_500 ? 60 : 600
                let first = slot < 500 ? 0 : slot < 10_500 ? 500 : 10_500
                let phase = (slot - first) % stride
                let scheduled = 1 + phase + ((719 - phase) / stride) * stride
                // A demoted resident retains its last active tick until its new phase.
                let lastActive = (50..<62).contains(id) ? (id - 49) * 60 - 1 : 0
                let due = max(scheduled, lastActive)
                let item = records[id]
                guard item.tick == UInt64(due), item.events == UInt64((due + id % 120) / 120),
                      item.distance == UInt64(due * (1 + id % 3)),
                      item.action == ((due + id % 120) % 360 < 180 ? 1 : 2),
                      roster.cell(of: UInt64(id)) == (slot < 500 ? Self.cell(id: id, distance: item.distance, action: item.action) : nil)
                else { throw Failure.accounting }
            }
        }

        // Fixed-width records keep checkpoint reads bounded. Slot order retains
        // the active/background exchanges. This lab verifies exact replay bytes.
        func page(_ range: Range<Int>) -> Data {
            var data = Data()
            data.reserveCapacity(range.count * 40)
            for slot in range {
                let id = slots[slot]
                let item = records[id]
                for word in [UInt64(id), item.tick, item.events, item.action, item.distance] {
                    withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
                }
            }
            return data
        }

        func checksum() -> String {
            var hash = SHA256()
            for start in stride(from: 0, to: records.count, by: 1000) {
                hash.update(data: page(start..<min(start + 1000, records.count)))
            }
            for value in street.positions + [street.travel, street.poseSum, Double(street.braking), Double(moves)] {
                withUnsafeBytes(of: value.bitPattern.littleEndian) { hash.update(bufferPointer: $0) }
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    static func usage() throws -> (cpu: Double, peak: Int64) {
        var sample = rusage()
        guard getrusage(RUSAGE_SELF, &sample) == 0, sample.ru_maxrss > 0 else { throw Failure.measurement }
        let seconds = Double(sample.ru_utime.tv_sec + sample.ru_stime.tv_sec)
        let micros = Double(sample.ru_utime.tv_usec + sample.ru_stime.tv_usec)
        return (seconds * 1000 + micros / 1000, Int64(sample.ru_maxrss))
    }

    static func run(_ args: [String]) throws {
        if args.first == "--connected" {
            try ConnectedPopulation.run(Array(args.dropFirst()))
            return
        }
        let persistence = args.count == 2 && ["--record", "--restore"].contains(args[0])
            && !args[1].isEmpty && !args[1].hasPrefix("-")
        let scan = args == ["--scan"]
        guard args.isEmpty || scan || persistence else { throw DemoArgumentsError.usage }
        var world = try District()
        var cpu = [Double](), wall = [Double]()
        cpu.reserveCapacity(600)
        wall.reserveCapacity(600)
        for tick in UInt64(1)...720 {
            let before = try usage()
            let start = DispatchTime.now().uptimeNanoseconds
            try world.advance(tick, scan: scan)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            let after = try usage()
            if tick > 120 {
                cpu.append(after.cpu - before.cpu)
                wall.append(Double(elapsed) / 1e6)
            }
        }
        try world.validate()
        let checksum = world.checksum()
        var resumedHash = ""
        if persistence {
            resumedHash = try persist(world, directory: URL(fileURLWithPath: args[1], isDirectory: true),
                        recording: args[0] == "--record")
        }
        let peak = try usage().peak
        guard let cost = FrameStatistics(milliseconds: cpu, budget: 4),
              let time = FrameStatistics(milliseconds: wall, budget: 4), cost.p95Milliseconds > 0
        else { throw Failure.measurement }
        let passed = cost.p95Milliseconds <= 4 && peak <= 512 * 1024 * 1024
        let report: [String: Any] = [
            "resumedSHA256": resumedHash, "backgroundResumed": persistence ? 10000 : 0,
            "mode": scan ? "scan" : "indexed", "measuredTicks": cost.count, "warmup": 120,
            "nearby": 50, "activeIncludingNearby": 500, "background": 10000, "regional": 100000,
            "vehicles": 100, "identityExchanges": world.swaps, "totalVisits": world.visits, "districtMoves": world.moves,
            "paths": world.street.paths, "poses": world.street.poses, "vehicleSteps": world.street.carSteps,
            "cpuP50MS": cost.medianMilliseconds, "cpuP95MS": cost.p95Milliseconds,
            "cpuP99MS": cost.p99Milliseconds, "cpuMaxMS": cost.maxMilliseconds,
            "cpuOver4MS": cost.overBudget, "wallP95MS": time.p95Milliseconds,
            "peakRSSBytes": peak, "stateSHA256": checksum, "withinBudget": passed]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: .sortedKeys), as: UTF8.self))
        if !scan && !passed { throw Failure.budget }
    }
}
