import AegisMetal
import AegisPlatform
import Metal
import XCTest

final class AdaptiveDisplayResolveTests: XCTestCase {
    private typealias Resolve = AdaptiveDisplayResolve

    @MainActor
    func testMissingNativeDisplayUsesSafeObservation() {
        let observation = NativeDisplayObservation.sample(screen: nil, layer: nil, generation: 1)
        XCTAssertFalse(observation.extendedLayerConfirmed)
        XCTAssertNil(observation.availableHeadroom)
        XCTAssertEqual(ToneMapPass.DisplayTarget.select(availableHeadroom: Float(1).nextUp), .sRGB)
    }

    func testPlansRequireCurrentLayerHeadroomAndAttachmentBudget() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let resolve = try Resolve(queue: queue, allowsExtended: true)
        for value: Float? in [nil, .nan, .infinity, 1, Float(1).nextUp] {
            let sample = Resolve.Observation(generation: 7, availableHeadroom: value, extendedLayerConfirmed: true)
            let plan = try XCTUnwrap(resolve.plan(observation: sample, width: 8, height: 4,
                maximumOutputBytes: 256))
            XCTAssertEqual(plan.color, .sRGB)
            XCTAssertEqual(plan.logicalOutputBytes, 128)
        }
        let headroom = Resolve.Observation(generation: 7, availableHeadroom: 2, extendedLayerConfirmed: true)
        let unconfirmed = Resolve.Observation(generation: 7, availableHeadroom: 3, extendedLayerConfirmed: false)
        XCTAssertEqual(resolve.plan(observation: unconfirmed, width: 8, height: 4, maximumOutputBytes: 256)?.color, .sRGB)
        XCTAssertEqual(resolve.plan(observation: headroom, width: 8, height: 4, maximumOutputBytes: 128)?.color, .sRGB)
        XCTAssertNil(resolve.plan(observation: headroom, width: 8, height: 4, maximumOutputBytes: 127))
        XCTAssertNil(resolve.plan(observation: headroom, width: Int.max, height: Int.max, maximumOutputBytes: Int.max))
        XCTAssertNil(resolve.plan(observation: .init(generation: 0, availableHeadroom: 2, extendedLayerConfirmed: true),
            width: 8, height: 4, maximumOutputBytes: 256))
        let disabled = try Resolve(queue: queue, allowsExtended: false)
        XCTAssertEqual(disabled.plan(observation: headroom, width: 8, height: 4,
            maximumOutputBytes: 256)?.color, .sRGB)
    }

    func testChangingHeadroomReusesDisplayPipelineAndRejectsStalePlan() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let resolve = try Resolve(queue: queue, allowsExtended: true)
        let wide = Resolve.Observation(generation: 1, availableHeadroom: 4, extendedLayerConfirmed: true)
        let reduced = Resolve.Observation(generation: 1, availableHeadroom: 2, extendedLayerConfirmed: true)
        let lost = Resolve.Observation(generation: 2, availableHeadroom: nil, extendedLayerConfirmed: false)
        let budget = 1 << 20
        let planA = try XCTUnwrap(resolve.plan(observation: wide, width: 2, height: 1, maximumOutputBytes: budget))
        guard planA.color == .extendedLinearSRGB else { throw XCTSkip("Extended resolve pipeline unavailable") }
        let planB = try XCTUnwrap(resolve.plan(observation: reduced, width: 2, height: 1, maximumOutputBytes: budget))
        let planSDR = try XCTUnwrap(resolve.plan(observation: lost, width: 2, height: 1, maximumOutputBytes: budget))
        XCTAssertEqual(planB.target.headroom, 2)
        XCTAssertEqual(planSDR.color, .sRGB)
        XCTAssertNotEqual(planA, planB)
        func texture(_ format: MTLPixelFormat, usage: MTLTextureUsage) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: 2, height: 1, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.hazardTrackingMode = .tracked
            descriptor.usage = usage
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        let source = try texture(.rgba16Float, usage: .shaderRead)
        let out = try texture(.rgba16Float, usage: .renderTarget)
        let sdr = try texture(.bgra8Unorm_srgb, usage: .renderTarget)
        let swatches: [SIMD4<Float16>] = [[0.18,0.18,0.18,1], [10,10,10,1]]
        swatches.withUnsafeBytes { raw in
            source.replace(region: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0,
                withBytes: raw.baseAddress!, bytesPerRow: raw.count)
        }
        let exposure = try XCTUnwrap(ToneMapPass.Exposure(stops: 0))
        let invalid = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertFalse(resolve.encode(source: source, output: out, command: invalid, exposure: exposure,
            prepared: planA, current: reduced, maximumOutputBytes: budget))
        XCTAssertFalse(resolve.encode(source: source, output: out, command: invalid, exposure: exposure,
            prepared: planB, current: lost, maximumOutputBytes: budget))
        XCTAssertFalse(resolve.encode(source: source, output: out, command: invalid, exposure: exposure,
            prepared: planSDR, current: lost, maximumOutputBytes: budget))
        XCTAssertEqual(invalid.status, .notEnqueued)

        func encode(_ plan: Resolve.Plan, observation: Resolve.Observation, target: any MTLTexture) throws {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(resolve.encode(source: source, output: target, command: command, exposure: exposure,
                prepared: plan, current: observation, maximumOutputBytes: budget))
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
        }
        func pixels() -> [SIMD4<Float16>] {
            var values = [SIMD4<Float16>](repeating: .zero, count: 2)
            values.withUnsafeMutableBytes {
                out.getBytes($0.baseAddress!, bytesPerRow: $0.count, from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)
            }
            return values
        }
        try encode(planA, observation: wide, target: out)
        let above = pixels()
        try encode(planB, observation: reduced, target: out)
        let limited = pixels()
        XCTAssertEqual(above[0], limited[0]) // same authored gray and exposure
        XCTAssertLessThanOrEqual(Float(limited[1].x), 2)
        XCTAssertLessThan(limited[1].x, above[1].x)
        try encode(planSDR, observation: lost, target: sdr)
    }
}
