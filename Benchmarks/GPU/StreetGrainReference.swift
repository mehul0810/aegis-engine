import AegisCore
import AegisMetal
import Foundation

// This crop stays inside the road and clear of the stripe and actors for
// all twelve poses. Compare against a linear-light box integral, not a
// blurred copy of the candidate. Measure frame-to-frame
// changes in signed residuals so alternating errors do not cancel.
private let roadRows = 130..<157
private let roadColumns = 72..<104

private struct RoadError {
    private var previous = [Double]()
    private var spatial = 0.0
    private var temporal = 0.0
    private var frames = 0

    mutating func record(_ image: Data, reference: [Double], linear: [Double]) {
        var next = [Double]()
        next.reserveCapacity(reference.count)
        for y in roadRows {
            for x in roadColumns {
                for channel in 0..<3 {
                    let i = next.count
                    let difference = linear[Int(image[4 * (320 * y + x) + channel])] - reference[i]
                    spatial += abs(difference)
                    if frames > 0 { temporal += abs(difference - previous[i]) }
                    next.append(difference)
                }
            }
        }
        previous = next
        frames += 1
    }

    var colorError: Double { spatial / Double(previous.count * frames) }
    var changeError: Double { temporal / Double(previous.count * (frames - 1)) }
}

func runStreetGrainReference() throws {
    let linear = (0...255).map { code -> Double in
        let v = Double(code) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    let layout = StreetLayout(footprint: Bounds([-20,-80], [20,30]), buildings: [],
                              playerStart: [0,0], carStart: [5,0], goal: [0,-50])
    guard let shadow = StreetDirectionalShadow(center: .zero, radius: 16) else { throw BenchmarkError.incomplete }
    for lighting in [nil, shadow] {
        let original = try VisibilityHarness(layout: layout, culling: false, shadow: lighting, width: 320, height: 180)
        let filtered = try VisibilityHarness(layout: layout, culling: false, shadow: lighting,
                                             width: 320, height: 180, filterStreetGrain: true)
        let fine = try VisibilityHarness(layout: layout, culling: false, shadow: lighting, width: 1280, height: 720)
        var scene = StreetSimulation(layout: layout)
        let start = scene.snapshot
        var first = Data()
        var baseline = RoadError(), candidate = RoadError()
        for tick in 0..<12 {
            let snapshot = scene.snapshot
            _ = try original.render(snapshot, copy: true)
            _ = try filtered.render(snapshot, copy: true)
            _ = try fine.render(snapshot, copy: true)
            let before = try original.pixels(), after = try filtered.pixels(), source = try fine.pixels()
            guard before.prefix(320 * 4 * 8) == after.prefix(320 * 4 * 8) else { throw BenchmarkError.incomplete }
            if tick == 0 { first = after }
            var reference = [Double]()
            for y in roadRows {
                for x in roadColumns {
                    for channel in 0..<3 {
                        var sum = 0.0
                        for dy in 0..<4 {
                            for dx in 0..<4 {
                                let index = (y * 4 + dy) * 1280 + x * 4 + dx
                                sum += linear[Int(source[4 * index + channel])]
                            }
                        }
                        reference.append(sum / 16)
                    }
                }
            }
            baseline.record(before, reference: reference, linear: linear)
            candidate.record(after, reference: reference, linear: linear)
            scene.advance(elapsed: 1.0 / 60, controls: Controls(throttle: 1))
        }
        filtered.renderer.resetCamera()
        _ = try filtered.render(start, copy: true)
        print("Street grain shadows=\(lighting != nil) color MAE \(baseline.colorError) -> \(candidate.colorError) change MAE \(baseline.changeError) -> \(candidate.changeError)")
        guard scene.snapshot.player != start.player, try filtered.pixels() == first,
              baseline.colorError > 0.001, baseline.changeError > 0.001,
              candidate.colorError < baseline.colorError * 0.5,
              candidate.changeError < baseline.changeError * 0.5 else { throw BenchmarkError.incomplete }
    }
}
