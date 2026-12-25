import AegisCore
import AegisMetal
import Metal
import XCTest

final class CinematicLookInputTests: XCTestCase {
    func testBoundedLookFeedsExistingToneMapWithoutChangingDisplayTransfer() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let exposure = try XCTUnwrap(ToneMapPass.Exposure(stops: 0))
        let pixels: [SIMD3<Float>] = [[0.5, 0.25, 0.75]]
        var table = [SIMD3<Float>]()
        for b in 0...1 {
            for g in 0...1 {
                for r in 0...1 { table.append([Float(r) / 2, Float(g), Float(b)]) }
            }
        }
        let grade = try XCTUnwrap(CinematicLook.Grade(dimension: 2, domain: 1, entries: table))
        let look = try XCTUnwrap(CinematicLook(grade: grade, gradeStrength: 1, bloom: nil))
        XCTAssertNil(CinematicLookInput.prepare(device: device, look: look, pixels: pixels,
            width: 1, height: 1, exposure: exposure, amount: 1, maximumAdditionalBytes: 1))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let tone = try ToneMapPass(device: device, style: .reference)
        func resolve(amount: Float) throws -> [UInt8] {
            let source = try XCTUnwrap(CinematicLookInput.prepare(device: device, look: look, pixels: pixels,
                width: 1, height: 1, exposure: exposure, amount: amount, maximumAdditionalBytes: 64))
            let plan = try XCTUnwrap(OffscreenFramePlan(width: 1, height: 1,
                maximumBufferBytes: device.maxBufferLength, budgetBytes: 4096))
            let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(tone.encode(source: source, output: targets.output, command: command))
            try targets.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let bytes = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
            return [bytes[2], bytes[1], bytes[0], bytes[3]]
        }
        let neutral = try resolve(amount: 0)
        let graded = try resolve(amount: 1)
        XCTAssertLessThan(graded[0], neutral[0])
        XCTAssertEqual(graded[1], neutral[1])
        XCTAssertEqual(graded[2], neutral[2])
        XCTAssertEqual(graded[3], 255)
    }
}
