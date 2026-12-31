import AegisCore
import AegisMetal
import Metal
import MetalFX
import XCTest

final class SerialSRGBResolutionTests: XCTestCase {
    private typealias Output = SerialSRGBResolution
    private let size = SIMD2(512, 288)
    private let accept = ResourcePressurePolicy.OptionalAdmission.allow(upToEstimatedBytes: 4 << 20)

    private func ledger(_ limit: Int = 8) throws -> ResourceResidencyBudget {
        ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 8 << 20, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 8 << 20, maximumTotalLogicalBytes: 8 << 20,
            maximumLiveLeaseCount: limit)))
    }

    @MainActor func testPendingReadbackKeepsGenerationCharged() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let budget = try ledger()
        var pending: Output.Frame? = try autoreleasepool {
            let output = try Output(device: device, ledger: budget, output: size,
                                    budgetMilliseconds: 14, metal4Supported: false)
            return try output.draw(mode: .native, admission: nil) { _ in nil }
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)
        XCTAssertEqual(pending?.texture.width, size.x)
        pending = nil
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
    }

    @MainActor func testUnsupportedInvalidAndReentrantRequestsRetainNativeOutput() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let budget = try ledger()
        for bad in [SIMD2(128, 0), SIMD2(-4, 72), SIMD2(3841, 2160), SIMD2(Int.max, 72), SIMD2(4096, 4096)] {
            XCTAssertThrowsError(try Output(device: device, ledger: budget, output: bad,
                                            budgetMilliseconds: 14, metal4Supported: true))
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        try autoreleasepool {
            let output = try Output(device: device, ledger: budget, output: size,
                                    budgetMilliseconds: 14, metal4Supported: false)
            XCTAssertThrowsError(try output.draw(mode: .metal4, admission: accept) { _ in
                XCTFail("Unsupported request must not submit")
                return nil
            })
            XCTAssertThrowsError(try output.draw(mode: .native, admission: nil) { pass in
                pass.colorAttachments[0].texture = nil
                return 1
            }) { XCTAssertEqual($0 as? Output.Failure, .resolve) }
            for _ in 0..<10 {
                let frame = try output.draw(mode: .adaptive, admission: accept) { pass in
                    XCTAssertThrowsError(try output.draw(mode: .native, admission: nil) { _ in 1 }) {
                        XCTAssertEqual($0 as? Output.Failure, .busy)
                    }
                    XCTAssertEqual(pass.colorAttachments[0].texture?.pixelFormat, .bgra8Unorm_srgb)
                    return 30
                }
                XCTAssertEqual(frame.input, size)
                XCTAssertEqual(frame.reason, .unsupported)
            }
            XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
    }

    @MainActor func testBoundedFeedbackAndRefusalWithCompletedScene() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4), MTLFXSpatialScalerDescriptor.supportsMetal4FX(device)
        else { throw XCTSkip("Metal 4 MetalFX spatial unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        func scene(_ pass: MTLRenderPassDescriptor, _ ms: Double?) throws -> Double? {
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.16, 0.26, 0.44, 1)
            let encoder = try XCTUnwrap(buffer.makeRenderCommandEncoder(descriptor: pass))
            encoder.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            return ms // Injected policy stimulus only. GPU work is real.
        }
        let reduced = SIMD2(384, 216)
        let budget = try ledger()
        try autoreleasepool {
            let output = try Output(device: device, ledger: budget, output: size,
                                    budgetMilliseconds: 1000, metal4Supported: true)
            @MainActor func draw(_ value: Double?) throws -> Output.Frame {
                try output.draw(mode: .adaptive, admission: accept) { try scene($0, value) }
            }
            XCTAssertThrowsError(try output.draw(mode: .metal4, admission: .allow(upToEstimatedBytes: 1)) { _ in nil })
            XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)
            for _ in 0..<3 { XCTAssertEqual(try draw(1100).input, size) }
            XCTAssertNil(try draw(.nan).gpuMS)
            for _ in 0..<4 { XCTAssertEqual(try draw(1100).input, size) }
            do {
                let first = try draw(1)
                XCTAssertEqual(first.input, reduced)
                XCTAssertEqual(first.texture.width, size.x)
                XCTAssertEqual(first.texture.height, size.y)
            }
            XCTAssertEqual(budget.snapshot.liveLeaseCount, 5)
            for _ in 0..<29 { XCTAssertEqual(try draw(1).input, reduced) }
            XCTAssertEqual(try draw(1).input, size)
            for veto: ResourcePressurePolicy.OptionalAdmission? in [nil, .deferAdmission(.warningPressure)] {
                let denied = try output.draw(mode: .adaptive, admission: veto) { try scene($0, 1100) }
                XCTAssertEqual(denied.input, size)
                XCTAssertEqual(denied.reason, .pressure)
                XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)
                for _ in 0..<4 { XCTAssertEqual(try draw(1100).input, size) }
                XCTAssertEqual(try draw(1).input, reduced)
            }
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        // A scene can replace a color attachment. Check a real completed
        // draw followed by deliberate source rejection, without inducing a
        // GPU fault. Both calls represent one pose in the same draw request.
        try autoreleasepool {
            let output = try Output(device: device, ledger: budget, output: size,
                                    budgetMilliseconds: 14, metal4Supported: true)
            for _ in 0..<4 {
                let frame = try output.draw(mode: .adaptive, admission: accept) { try scene($0, 20) }
                XCTAssertEqual(frame.input, size)
            }
            var widths = [Int]()
            let retry = try output.draw(mode: .adaptive, admission: accept) { pass in
                let width = try XCTUnwrap(pass.colorAttachments[0].texture).width
                widths.append(width)
                let duration = try scene(pass, 20)
                if width == reduced.x { pass.colorAttachments[0].texture = nil }
                return duration
            }
            XCTAssertEqual(widths, [reduced.x, size.x])
            XCTAssertEqual(retry.reason, .retried)
            XCTAssertNil(retry.gpuMS)
            XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)
            let next = try output.draw(mode: .adaptive, admission: accept) { try scene($0, 10) }
            XCTAssertEqual(next.reason, .rejected)
            XCTAssertEqual(next.input, size)
            XCTAssertEqual(next.gpuMS, 10)
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        // Deny the final reservation after part of the optional set was admitted.
        let tight = try ledger(4)
        try autoreleasepool {
            let output = try Output(device: device, ledger: tight, output: size,
                                    budgetMilliseconds: 14, metal4Supported: true)
            XCTAssertThrowsError(try output.draw(mode: .metal4, admission: accept) { _ in nil })
            XCTAssertEqual(tight.snapshot.liveLeaseCount, 2)
            for _ in 0..<5 {
                let f = try output.draw(mode: .adaptive, admission: accept) { try scene($0, 20) }
                XCTAssertEqual(f.input, size)
            }
            XCTAssertEqual(tight.snapshot.liveLeaseCount, 2)
        }
        XCTAssertEqual(tight.snapshot.liveLeaseCount, 0)
    }
}
