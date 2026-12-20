import AegisCore
import simd

extension HomeWalk {
    // Isolated session. Drive the same interaction edges used by the native window.
    func verifyCompanion() throws {
        var now = 0.0
        try update([.focus(true)],time: now)
        func tap(_ key: UInt16) throws {
            try update([.key(key,down: true),.key(key,down: false)],time: now)
        }
        func advance(_ frames: Int) throws {
            for _ in 0..<frames {
                let prior = partner
                now += 1.0/60
                try update([],time: now)
                guard simd_distance(prior,partner) < 0.071, simd_distance(state.player,partner) > 0.56
                else { throw HomeCheckError.failed("companion clearance or discontinuity") }
            }
        }
        // A closed pane separates the actors, even when the partner is under cover.
        try tap(17)
        try advance(90)
        guard partner.z > -5.8 else { throw HomeCheckError.failed("rain shelter") }
        state.player = [1.85,0,-4.45]
        try tap(14)
        guard !state.greeted && !accompanying else { throw HomeCheckError.failed("greeted through glass") }
        state.player = [0.7,0,-6.2]
        try tap(14)
        try tap(14)
        guard state.greeted && accompanying else { throw HomeCheckError.failed("deck invitation") }
        try tap(17)
        try tap(17)
        try update([.key(0,down:true)],time: now)
        try advance(80)
        try update([.key(0,down:false)],time: now)
        try advance(140)
        guard partner.x < 0 && interaction == "End the walk"
        else { throw HomeCheckError.failed("companion lost deck route") }
        _ = try payload()
        try tap(14)
        guard !accompanying else { throw HomeCheckError.failed("end deck walk") }
        state.player = [0, -0.09, -9]
        try advance(120)
        guard partner.z < -7.3 else { throw HomeCheckError.failed("poolside attention") }
        try tap(15)
        guard !accompanying && !state.greeted && partner == HomePoint(2.2,0,-6.6)
        else { throw HomeCheckError.failed("companion reset") }
        state.player = [2.2,0,-5.65]
        try update([.key(13,down:true)],time: now)
        try advance(50)
        guard state.player.z < -6.75 && partner.x < 1.6
        else { throw HomeCheckError.failed("companion did not yield") }
    }
}
