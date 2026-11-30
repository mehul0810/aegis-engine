import AegisCore
import AegisMetal
import Metal
import XCTest

final class FramePassPlanTests: XCTestCase {
    private typealias Plan = FramePassPlan<Int, Int>

    func testStreetVariantsDeclareOrderAndResourceUse() throws {
        let sceneOnly = try StreetOffscreenPass.plan(hdr: false, readback: false)
        XCTAssertEqual(sceneOnly.orderedPasses, [.scene])
        XCTAssertEqual(sceneOnly.uses, [.depth: 0...0, .output: 0...0])
        let sdrCapture = try StreetOffscreenPass.plan(hdr: false, readback: true)
        XCTAssertEqual(sdrCapture.orderedPasses, [.scene, .readback])
        XCTAssertEqual(sdrCapture.uses, [.depth: 0...0, .output: 0...1, .readbackBuffer: 1...1])
        let hdr = try StreetOffscreenPass.plan(hdr: true, readback: false)
        XCTAssertEqual(hdr.orderedPasses, [.scene, .toneMap])
        XCTAssertNil(hdr.uses[.readbackBuffer])
        let hdrCapture = try StreetOffscreenPass.plan(hdr: true, readback: true)
        XCTAssertEqual(hdrCapture.orderedPasses, [.scene, .toneMap, .readback])
        XCTAssertEqual(hdrCapture.uses, [.depth: 0...0, .hdrScene: 0...1, .output: 1...2, .readbackBuffer: 2...2])
    }

    func testRejectsInvalidOrderingAndAccess() throws {
        func rejects(_ passes: [Plan.Pass], imports: Set<Int> = [], _ error: Plan.ValidationError) {
            XCTAssertThrowsError(try Plan(passes: passes, imports: imports)) {
                XCTAssertEqual($0 as? Plan.ValidationError, error)
            }
        }
        rejects([], .noPasses)
        rejects([.init(0, reads: [1]), .init(1, writes: [1])], .readBeforeWrite(pass: 0, resource: 1))
        rejects([.init(0, reads: [1], writes: [2]), .init(1, reads: [2], writes: [1])],
                .readBeforeWrite(pass: 0, resource: 1))
        rejects([.init(0), .init(0)], .duplicatePass(0))
        rejects([.init(0, reads: [1], writes: [1])], imports: [1], .duplicateAccess(pass: 0, resource: 1))
        rejects([.init(0, writes: [1])], imports: [1], .writeToImport(1))
        rejects([.init(0, writes: [1]), .init(1, writes: [1])], .multipleWriters(1))
        rejects((0...Plan.maximumPasses).map { .init($0) }, .capacityExceeded)
        rejects([.init(0, writes: Array(0...Plan.maximumResources))], .capacityExceeded)
        rejects([.init(0, writes: [Plan.maximumResources])], imports: Set(0..<Plan.maximumResources), .capacityExceeded)
        let valid = try Plan(passes: [.init(0, reads: [3], writes: [4]), .init(1, reads: [3, 4])], imports: [3])
        XCTAssertEqual(valid.uses, [3: 0...1, 4: 0...1])
    }

    func testPlannedPassesMatchDirectSDRAndHDRPixelsOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let layout = StreetLayout.testStreet
        let scene = StreetSimulation(layout: layout).snapshot
        for hdr in [false, true] {
            let renderer = try StreetRenderer(device: device, color: hdr ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb,
                                              layout: layout)
            let resolve = hdr ? try ToneMapPass(device: device) : nil
            let direct = try readStreetPixels(renderer, device: device, scene: scene, toneMap: resolve)
            renderer.resetCamera()
            let planned = try readStreetPixels(renderer, device: device, scene: scene, toneMap: resolve, usePlan: true)
            XCTAssertGreaterThan(Set(direct).count, 12)
            XCTAssertEqual(planned, direct)
        }
    }
}
