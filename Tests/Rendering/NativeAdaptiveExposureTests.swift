import AegisCore
import AegisMetal
import Foundation
@testable import AegisPlatform
import Metal
import XCTest

final class NativeAdaptiveExposureTests: XCTestCase {
    func testMeterBackoffAndStableRecovery() {
        var budget = MeterWorkBudget()
        func reduced(_ state: ProcessInfo.ThermalState = .nominal, _ low: Bool = false,
                     _ bytes: UInt64 = 0, _ limit: UInt64 = 0) -> Bool {
            budget.reduce(thermal: state, lowPower: low, allocated: bytes, recommended: limit)
        }
        XCTAssertFalse(reduced(.nominal, false, 100, 0))
        XCTAssertTrue(reduced(.serious))
        for _ in 1..<60 { XCTAssertTrue(reduced()) }
        XCTAssertTrue(reduced(.fair, false, 875, 1000))
        for _ in 1..<60 { XCTAssertTrue(reduced()) }
        XCTAssertFalse(reduced())
        XCTAssertTrue(reduced(.nominal, true))
    }

    func testMetalBudgetTransitionsReuseMeter() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let meter = try HDRLuminanceMeter(queue: queue, sampling: .stratified)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                  width: 128, height: 128, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        Array(repeating: SIMD4<Float16>(repeating: 1), count: 128 * 128).withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, 128, 128), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: 128 * 8)
        }
        for reduced in [false, true, false] {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(meter.encode(source: texture, command: command, reducedWork: reduced))
            command.commit()
            command.waitUntilCompleted()
            let reading = try XCTUnwrap(meter.takeReading())
            XCTAssertEqual(reading.sampledPixels, reduced ? 256 : 1024)
            XCTAssertEqual(try XCTUnwrap(reading.medianLuminance), 1, accuracy: 0.001)
        }
    }

    func testReducedMeterTracksMovingHDRGradientAndRecoversFromInvalidPixels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let meter = try HDRLuminanceMeter(queue: queue, sampling: .stratified)
        let width = 257, height = 131
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        func read(reduced: Bool) throws -> Float? {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(meter.encode(source: texture, command: command, reducedWork: reduced))
            command.commit()
            command.waitUntilCompleted()
            return try XCTUnwrap(meter.takeReading()).medianLuminance
        }
        // Rotate a four-stop ramp across odd dimensions. Its true median stays at 1.
        for offset in [0, 23, 79, -1, 113, 187, 256] {
            let row = (0..<width).map { x -> SIMD4<Float16> in
                let phase = Float((x + offset) % width) / Float(width - 1)
                let value: Float16 = offset < 0 ? .nan : Float16(exp2(4 * phase - 2))
                return [value, value, value, 1]
            }
            let pixels = Array(Array(repeating: row, count: height).joined())
            pixels.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: width * MemoryLayout<SIMD4<Float16>>.stride)
            }
            let full = try read(reduced: false)
            let reduced = try read(reduced: true)
            if offset < 0 {
                XCTAssertNil(full)
                XCTAssertNil(reduced)
            } else {
                let reference = try XCTUnwrap(full)
                let candidate = try XCTUnwrap(reduced)
                XCTAssertEqual(log2(reference), 0, accuracy: 0.1)
                XCTAssertEqual(log2(candidate / reference), 0, accuracy: 0.125)
            }
        }
    }

    func testNativeResolveChangesWithCompletedMeteringAndRestartsAtInitialExposure() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                  playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: layout)
        let settings = try XCTUnwrap(ExposureAdaptation())
        let encoder = try NativeStreetPassEncoder(path: .meteredPBRNeutral(settings), device: device, queue: renderer.queue)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 32, height: 32, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 2, 6], target: [0, 1, 0], boxes: [], meshPlacements: []))

        func draw() throws -> Data {
            let pass = targets.makeScenePass()
            pass.colorAttachments[0].clearColor = .init(red: 0.045, green: 0.045, blue: 0.045, alpha: 1)
            let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: pass, drawableTexture: targets.output,
                                                                    device: device))
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            XCTAssertEqual(encoder.encode(renderer: renderer, input: .explicit(snapshot), frame: frame, slot: 0,
                                          command: command, elapsed: 0.1), .scene)
            try targets.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
        }

        let initial = try draw()
        for _ in 0..<10 { _ = try draw() }
        let adapted = try draw()
        XCTAssertNotEqual(initial, adapted)
        XCTAssertLessThanOrEqual(abs(Int(adapted[0]) - 105), 2)
        encoder.resetExposure()
        XCTAssertEqual(try draw(), initial)
    }

    func testPendingReadingsAreDeferredAndDiscardedAcrossResetAndResize() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let adaptation = try XCTUnwrap(ExposureAdaptation())
        let meter = try NativeAdaptiveExposure(queue: queue, adaptation: adaptation)
        func dimTexture(width: Int) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                       width: width, height: 4, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let pixels = Array(repeating: SIMD4<Float16>(0.045, 0.045, 0.045, 1), count: width * 4)
            pixels.withUnsafeBytes { bytes in
                source.replace(region: MTLRegionMake2D(0, 0, width, 4), mipmapLevel: 0,
                               withBytes: bytes.baseAddress!, bytesPerRow: width * MemoryLayout<SIMD4<Float16>>.stride)
            }
            return source
        }
        let source = try dimTexture(width: 4)

        func stops(width: Int = 4, elapsed: Float = 0.1) throws -> Float {
            try XCTUnwrap(meter.exposure(width: width, height: 4, elapsed: elapsed)).stops
        }

        XCTAssertEqual(try stops(), 0)
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let pending = try XCTUnwrap(queue.makeCommandBuffer())
        pending.encodeWaitForEvent(gate, value: 1)
        meter.sample(source: source, command: pending)
        pending.commit()
        XCTAssertEqual(try stops(), 0)
        let skipped = try XCTUnwrap(queue.makeCommandBuffer())
        meter.sample(source: source, command: skipped)
        meter.abandon(skipped)
        gate.signaledValue = 1
        pending.waitUntilCompleted()
        XCTAssertEqual(try stops(), 0.2, accuracy: 0.0001)

        let discarded = try XCTUnwrap(queue.makeCommandBuffer())
        meter.sample(source: source, command: discarded)
        meter.abandon(discarded)
        let resetReading = try XCTUnwrap(queue.makeCommandBuffer())
        meter.sample(source: source, command: resetReading)
        resetReading.commit()
        resetReading.waitUntilCompleted()
        meter.reset()
        XCTAssertEqual(try stops(), 0)

        let resizeReading = try XCTUnwrap(queue.makeCommandBuffer())
        meter.sample(source: source, command: resizeReading)
        resizeReading.commit()
        resizeReading.waitUntilCompleted()
        XCTAssertEqual(try stops(width: 8), 0)
        XCTAssertEqual(try stops(width: 8), 0)
        let fresh = try XCTUnwrap(queue.makeCommandBuffer())
        meter.sample(source: try dimTexture(width: 8), command: fresh)
        fresh.commit()
        fresh.waitUntilCompleted()
        XCTAssertEqual(try stops(width: 8), 0.2, accuracy: 0.0001)

        meter.reset()
        XCTAssertEqual(try stops(width: 8, elapsed: 0.02), 0)
        let firstAfterReset = try XCTUnwrap(queue.makeCommandBuffer())
        meter.sample(source: try dimTexture(width: 8), command: firstAfterReset)
        firstAfterReset.commit()
        firstAfterReset.waitUntilCompleted()
        XCTAssertEqual(try stops(width: 8, elapsed: 0.02), 0.04, accuracy: 0.0001)
    }
}
