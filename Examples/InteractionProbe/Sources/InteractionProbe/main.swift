import AegisCore
import AegisPhysics
import AegisPlatform
import Foundation

enum Action: Hashable { case next }
enum Failure: Error { case contact, input, navigation, overlay, budget }

struct Result: Encodable {
    let hardware: NativeHardwareReport
    let ticks: Int
    let taps: Int
    let bodies: Int
    let p95Milliseconds: Double
    let maximumMilliseconds: Double
}

@MainActor
func replay() throws -> Result {
    let hardware = NativeHardwareReport()
    let world = try PhysicsWorld(maxBodies: 65)
    _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [10, 0.5, 10], motion: .stationary)
    var bodies: [PhysicsBody] = []
    for index in 0..<64 {
        let position = SIMD3<Float>(Float(index % 8) - 4, 2, Float(index / 8) - 4)
        bodies.append(try world.createSphere(position: position, radius: 0.25, motion: .dynamic))
    }
    let overlay = NativeSceneOverlay()
    var menu = SceneMenuNavigation()
    guard menu.enter(count: 3), !menu.select(3) else { throw Failure.navigation }
    var input = ActionInput<Action>(bindings: try .init([.init(.key(4), to: .next)]))
    var timings: [Double] = []
    var taps = 0
    timings.reserveCapacity(1800)
    for tick in 0..<1860 {
        let start = DispatchTime.now().uptimeNanoseconds
        if tick % 60 == 0 {
            for body in bodies { try world.applyImpulse([0, 2, 0], to: body) }
            let reset = try input.advance([.key(4, down: true), .focus(false)])
            guard reset.values[.next, default: 0] == 0 else { throw Failure.input }
            let tap = try input.advance([.focus(true), .key(4, down: true), .key(4, down: false)])
            guard tap.edges == [.pressed(.next), .released(.next)] else { throw Failure.input }
            taps += 1
            menu.move(forward: true)
            guard menu.enter(count: 2) else { throw Failure.navigation }
            menu.back()
            guard menu.selection == taps % 3 else { throw Failure.navigation }
            guard let content = SceneOverlayContent(heading: "Playback", items: ["Run", "Pause", "Resume"],
                                                    selection: menu.selection, caption: "Step \(tick)",
                                                    textScale: 1.5, highContrast: true) else { throw Failure.overlay }
            overlay.present(content)
        }
        try world.step(seconds: 1.0 / 60)
        for body in bodies {
            let y = try world.transform(of: body).position.y
            guard (0.20...3.0).contains(y) else { throw Failure.contact }
            if tick % 60 == 59, y > 0.29 { throw Failure.contact }
            if tick >= 60, tick % 60 == 10, y < 0.38 { throw Failure.contact }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        if tick >= 60 { timings.append(Double(elapsed) / 1_000_000) }
    }
    timings.sort()
    guard taps == 31, timings.count == 1800 else { throw Failure.input }
    return Result(hardware: hardware, ticks: timings.count, taps: taps, bodies: bodies.count,
                  p95Milliseconds: timings[(timings.count * 95 - 1) / 100], maximumMilliseconds: timings.last!)
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
let result = try replay()
FileHandle.standardOutput.write(try encoder.encode(result) + Data([10]))
guard result.p95Milliseconds <= 4 else { throw Failure.budget }
