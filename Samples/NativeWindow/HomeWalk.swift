import AegisAssets
import AegisCore
import AegisPlatform
import Foundation
import simd

struct HomeState: Codable, Equatable {
    var player = HomePoint(0,0,0.75)
    var yaw: Float = 0, pitch: Float = -0.14
    var rear = false, front = false, lamps = true, thirdPerson = false, female = false
    var weather = 0
    var greeted = false, swam = false, returned = false
    var swimming: Bool { player.y < 0 }
    var goal: String {
        if !greeted { return "Meet your partner on the pool deck" }
        if !swam { return "Take a swim" }
        return returned ? "Home again" : "Return to the living room"
    }
}

@MainActor
final class HomeWalk {
    enum Action: Hashable {
        case forward, back, left, right, turnLeft, turnRight, up, down, interact, lights, weather, camera, swap, reset, run, record
    }
    private var input: ActionInput<Action>
    private var clock = FixedStepClock()
    private var previous: Double?
    private var focused = false
    private var recording: URL?
    private(set) var pendingSave: Task<Void,Never>?
    private(set) var saveMessage = ""

    func enableRecording(_ directory: URL) {
        recording = directory
        saveMessage = "P save once"
    }
    private let solids: [HomeSolid]
    var state = HomeState()
    // A seated inspection never replaces the last safe on-foot checkpoint.
    private(set) var seatLook: SIMD2<Float>?
    private var atDriverDoor: Bool {
        let p = state.player - HomeScene.parking
        return state.player.y == 0 && (-2.05 ... -1.3).contains(p.x) && abs(p.z) < 0.74
    }
    private(set) var ticks = 0
    private(set) var distance: Float = 0
    private(set) var moving = false
    private(set) var wave = 0
    private(set) var partner = HomePoint(2.2,0,-6.6)
    private(set) var partnerYaw: Float = 0
    private(set) var strolling = false
    private(set) var accompanying = false

    private var canSpeak: Bool {
        let p = state.player
        return p.y == 0 && p.z < -5.35 && simd_distance(p,partner) < 1.65
    }

    var companionActivity: String {
        if wave > 0 { return "Waving" }
        if state.weather == 1 { return "Sheltering under the balcony" }
        if state.swimming { return "Watching the pool" }
        if accompanying { return "Keeping you company on the deck" }
        return "On the garden deck"
    }

    init(solids: [HomeSolid]) throws {
        self.solids = solids
        let keys: [(UInt16,Action)] = [(13,.forward),(1,.back),(0,.left),(2,.right),(123,.turnLeft),
            (124,.turnRight),(126,.up),(125,.down),(14,.interact),(37,.lights),(17,.weather),
            (8,.camera),(5,.swap),(15,.reset),(49,.run),(35,.record)]
        input = ActionInput(bindings: try .init(keys.map { .init(.key($0.0), to: $0.1) }), focused: false)
    }

    var interaction: String? {
        let p = state.player
        guard p.y == 0 else { return nil }
        if seatLook != nil { return "Exit parked car" }
        if atDriverDoor { return "Sit in parked car" }
        if canSpeak {
            if !state.greeted { return "Greet" }
            return accompanying ? "End the walk" : "Walk with me on deck"
        }
        if abs(p.z+5) < 1.5 && abs(p.x) < 2.8 { return state.rear ? "Close patio" : "Open patio" }
        if abs(p.z-5) < 1.5 && abs(p.x) < 1.1 { return state.front ? "Close entry" : "Open entry" }
        return nil
    }

    func update(_ events: [ActionInputEvent], time: Double) throws {
        for case let .focus(value) in events {
            focused = value
            previous = nil
        }
        let controls = try input.advance(events)
        guard focused else { return }
        for case let .pressed(action) in controls.edges {
            switch action {
            case .interact:
                guard interaction != nil else { break }
                if seatLook != nil {
                    seatLook = nil
                } else if atDriverDoor {
                    seatLook = [0,-0.48]
                    moving = false
                } else if canSpeak {
                    if state.greeted {
                        accompanying.toggle()
                        wave = 36
                    } else {
                        state.greeted = true
                        wave = 130
                    }
                } else if !(state.player.z < 0 ? state.rear : state.front) || abs(abs(state.player.z)-5) > 0.35 {
                    if state.player.z < 0 { state.rear.toggle() } else { state.front.toggle() }
                }
            case .lights: state.lamps.toggle()
            case .weather: state.weather = (state.weather+1)%3
            case .camera: if seatLook == nil { state.thirdPerson.toggle() }
            case .swap: state.female.toggle()
            case .record:
                if let directory = recording {
                    recording = nil
                    saveMessage = "Saving"
                    // The native host can terminate without returning to main.swift.
                    // Take the state now and publish after the frame callback returns.
                    let data = try payload()
                    let writer = Task.detached(priority: .utility) {
                        try Self.publish(data,in: directory)
                    }
                    pendingSave = Task { [weak self] in
                        do {
                            try await writer.value
                            self?.saveMessage = "Saved"
                        } catch { self?.saveMessage = "Save failed. Use a new directory." }
                    }
                }
            case .reset:
                seatLook = nil
                state = HomeState()
                ticks = 0; wave = 0; distance = 0; moving = false
                partner = [2.2,0,-6.6]; partnerYaw = 0; strolling = false; accompanying = false
                previous = nil; clock = FixedStepClock()
            default: break
            }
        }
        let elapsed = time - (previous ?? time)
        previous = time
        func held(_ action: Action) -> Float { controls.values[action] ?? 0 }
        for _ in 0..<clock.advance(elapsedSeconds: elapsed).fixedSteps {
            if var look = seatLook {
                look.x = min(1.52,max(-1.52,look.x + (held(.turnRight)-held(.turnLeft))*0.032))
                look.y = min(0.42,max(-1.04,look.y + (held(.up)-held(.down))*0.023))
                seatLook = look
                step(.zero)
                continue
            }
            state.yaw = (state.yaw + (held(.turnRight)-held(.turnLeft))*0.032).remainder(dividingBy: 2 * .pi)
            state.pitch = min(1.1,max(-1.25,state.pitch + (held(.up)-held(.down))*0.023))
            let forward = HomePoint(sin(state.yaw),0,-cos(state.yaw))
            let right = HomePoint(-forward.z,0,forward.x)
            let delta = forward*(held(.forward)-held(.back)) + right*(held(.right)-held(.left))
            let speed: Float = state.swimming ? 1.2 : (held(.run) > 0 ? 3.6 : 1.8)
            step(delta * (speed/60/max(1,simd_length(delta))))
        }
    }

    private func blocked(_ p: HomePoint) -> Bool {
        if p.y < 2 {
            if abs(p.z+5) < 0.31 && (!state.rear || abs(p.x) > 1.14) && abs(p.x) < 2.8 { return true }
            if abs(p.z-5) < 0.31 && !state.front && abs(p.x) < 1.1 { return true }
        }
        return solids.contains { $0.intersects(p) }
    }

    // A flight can only be entered via its landing. Infer which of the two
    // overlapping flights is closest to the previous support height.
    func destination(from p: HomePoint, to q: HomePoint) -> HomePoint? {
        var next = q
        guard abs(q.x) < 11.6, abs(q.z) < 14.6 else { return nil }
        func stair(_ v: HomePoint) -> Bool { (6...7.6).contains(v.x) && abs(v.z) < 3 }
        if stair(q) {
            if !stair(p) && abs(p.z) < 3 { return nil }
            let rise = (3-q.z)*3.4/6
            let floor = ((p.y-rise)/3.4).rounded()
            guard floor == 0 || floor == 1, (6.23...7.37).contains(q.x) else { return nil }
            next.y = floor*3.4 + rise
        } else {
            if stair(p) && abs(q.z) < 3 { return nil }
            next.y = max(0,(p.y/3.4).rounded()*3.4)
            if next.y > 0 {
                let balcony = next.y == 3.4 && abs(q.x) < 4.9 && q.z > -6.9 && q.z < -4.7
                guard balcony || (abs(q.x) < 7.78 && abs(q.z) < 4.88) else { return nil }
            } else if abs(q.x) < 3 && (-13 ... -8).contains(q.z) { next.y = -0.09 }
        }
        guard !blocked(next), simd_distance(next,partner) > 0.56 else { return nil }
        return next
    }

    private func step(_ delta: HomePoint) {
        ticks += 1
        let start = state.player
        for axis in [0,2] where delta[axis] != 0 {
            var q = state.player
            q[axis] += delta[axis]
            if let p = destination(from: state.player,to: q) { state.player = p }
        }
        moving = start != state.player
        distance += simd_distance(start,state.player)
        let p = state.player
        if state.greeted && state.swimming { state.swam = true }
        if state.swam && p.y == 0 && abs(p.z) < 3 && abs(p.x) < 1.2 { state.returned = true }

        advanceCompanion(movement: delta)
    }

    // All destinations lie on the continuous dry deck. Keep a side lane
    // available to pass, even when a greeting or a weather change interrupts.
    private func advanceCompanion(movement: HomePoint) {
        wave = max(0,wave-1)
        let p = state.player
        let offset = partner-p
        let separation = simd_length(offset)
        let onDeck = p.y == 0 && p.z < -5 && p.z > -8
        let nearDoor = abs(p.x) < 1.35 && p.z > -6.1 && p.z < -3.7 && p.y == 0
        let side: Float = partner.x >= 0 ? 1 : -1
        let passing = separation < 1.1 && simd_dot(movement,offset) > 0
        let avoiding = passing || (nearDoor && abs(partner.x) < 1.42)
        var goal = partner
        if avoiding {
            if abs(movement.x) > abs(movement.z) && passing {
                goal.z = p.z < -6.545 ? -5.63 : -7.46
            } else {
                goal.x = passing && abs(p.x) > 1.22 ? (p.x > 0 ? -2.2 : 2.2) : side * 2.2
            }
        } else if state.weather == 1 {
            goal = [side * 1.85,0,-5.72]
        } else if state.swimming {
            goal = [min(2.2,max(-2.2,p.x + side * 1.2)),0,-7.36]
        } else if wave == 0 {
            if accompanying {
                let lane: Float = partner.x >= p.x ? 1 : -1
                let x: Float = onDeck ? min(2.2,max(-2.2,p.x + lane * 1.18)) : side * 1.85
                goal = [x,0,onDeck ? min(-5.8,max(-7.35,p.z)) : -6.6]
            } else if !(onDeck && separation < 2.6) {
                goal = [(ticks/320)%2 == 0 ? 2.2 : -2.2,0,-6.6]
            }
        }
        let path = goal-partner
        let speed: Float = avoiding ? 0.035 : 0.018
        let proposed = simd_length(path) <= speed ? goal : partner + simd_normalize(path)*speed
        let clearance = simd_distance(proposed,p)
        strolling = proposed != partner && (clearance > 0.85 || clearance > separation) && !blocked(proposed)
        let direction = strolling && !avoiding ? proposed-partner : p-partner
        if strolling { partner = proposed }
        let target = atan2(direction.x,-direction.z)
        let turn = (target-partnerYaw).remainder(dividingBy: 2 * .pi)
        partnerYaw = (partnerYaw + min(0.055,max(-0.055,turn))).remainder(dividingBy: 2 * .pi)
    }

    private struct Record: Codable {
        let schema: Int
        var home: HomeState
        let driveway: Bool?
        let companion: HomePoint
        let yaw: Float
        let ticks, wave: Int
        let distance: Float
        let moving, strolling: Bool
        let accompanying: Bool? // Legacy records start with independent movement.
    }

    nonisolated static func publish(_ data: Data, in directory: URL) throws {
        guard mkdir(directory.path,0o700) == 0 else { throw CheckpointStore.Failure.unavailable }
        try CheckpointStore(directory: directory).save(data) { bytes in
            guard bytes == data else { throw CheckpointStore.Failure.invalid }
        }
    }

    func payload() throws -> Data {
        let record = Record(schema: 1,home: state,driveway: true,companion: partner,yaw: partnerYaw,ticks: ticks,
                            wave: wave,distance: distance,moving: moving,strolling: strolling,accompanying: accompanying)
        let data = try JSONEncoder().encode(record)
        _ = try decode(data)
        return data
    }

    func restore(from store: CheckpointStore) throws {
        guard let data = try store.load() else { throw CheckpointStore.Failure.invalid }
        let record = try decode(data)
        seatLook = nil
        state = record.home
        partner = record.companion
        partnerYaw = record.yaw
        ticks = record.ticks
        wave = record.wave
        distance = record.distance
        moving = record.moving
        strolling = record.strolling
        accompanying = record.accompanying ?? false
    }

    private func decode(_ data: Data) throws -> Record {
        var record = try JSONDecoder().decode(Record.self,from:data)
        // Pre-driveway records could stand on this unobstructed patch of lawn.
        // Only migrate grounded positions in that footprint. The normal saved
        // state and collision checks below still apply to the destination.
        let point = record.home.player
        if record.driveway == nil, point.y == 0, HomeScene.vehicle.intersects(point) {
            record.home.player.x = 2.5
        }
        let s = record.home
        guard record.schema == 1, (0...1_000_000_000).contains(record.ticks),
              (0...130).contains(record.wave), (0...1e8).contains(record.distance),
              (Float(-7.46)...Float(-5.63)).contains(record.companion.z), record.companion.y == 0, abs(record.companion.x) <= 2.2,
              abs(record.yaw) <= 4, record.accompanying != true || s.greeted else { throw CheckpointStore.Failure.invalid }
        guard (0...2).contains(s.weather), abs(s.yaw) <= .pi, (-1.25...1.1).contains(s.pitch),
              (-0.09...6.8).contains(s.player.y), !s.swam || s.greeted, !s.returned || s.swam
        else { throw CheckpointStore.Failure.invalid }
        let old = state, originalPartner = partner
        defer { state = old; partner = originalPartner }
        partner = record.companion
        state = s
        guard !blocked(partner), destination(from: s.player,to: s.player) == s.player else { throw CheckpointStore.Failure.invalid }
        return record
    }
}
