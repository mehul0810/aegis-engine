import AegisCore
import AegisMetal
import Foundation
@testable import AegisPlatform
import Metal
import XCTest

final class NativeStreetPassEncoderTests: XCTestCase {
    func testTemporalLabTargetBudgetIncludesAllHistoryTextures() {
        let bytes = UInt64(3840 * 2160 * NativeTemporalReference.bytesPerPixel(encoding: .packed))
        XCTAssertTrue(NativeTemporalReference.supports(width: 3840, height: 2160, recommendedBytes: bytes * 8))
        XCTAssertFalse(NativeTemporalReference.supports(width: 3840, height: 2160, recommendedBytes: bytes * 8 - 1))
        XCTAssertFalse(NativeTemporalReference.supports(width: .max, height: 1, recommendedBytes: 0))
        XCTAssertFalse(NativeTemporalReference.supports(width: 128, height: 0, recommendedBytes: 0))
    }

    func testHDRBudgetChecksOverflowAndAllows4K() {
        XCTAssertTrue(NativeStreetPassEncoder.supportsRadiance(width: 3840, height: 2160))
        XCTAssertFalse(NativeStreetPassEncoder.supportsRadiance(width: 5120, height: 2880))
        XCTAssertFalse(NativeStreetPassEncoder.supportsRadiance(width: .max, height: 2))
        XCTAssertFalse(NativeStreetPassEncoder.supportsRadiance(width: 0, height: 2))
    }

    func testHDRSlotReallocatesOnlyWhenThatSlotChangesSize() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let encoder = try NativeStreetPassEncoder(path: .linearHDRToSDR, device: device)
        let a = try XCTUnwrap(encoder.sceneTexture(slot: 0, width: 64, height: 32))
        let b = try XCTUnwrap(encoder.sceneTexture(slot: 1, width: 64, height: 32))
        XCTAssertFalse(a === b)
        XCTAssertTrue(encoder.sceneTexture(slot: 0, width: 64, height: 32) === a)
        let resized = try XCTUnwrap(encoder.sceneTexture(slot: 0, width: 96, height: 64))
        XCTAssertFalse(a === resized)
        XCTAssertEqual(resized.width, 96)
        XCTAssertEqual(resized.height, 64)
        XCTAssertTrue(encoder.sceneTexture(slot: 1, width: 64, height: 32) === b)
        XCTAssertNil(encoder.sceneTexture(slot: 3, width: 64, height: 32))
    }

    func testNativeScheduleMatchesDirectSDRAndHDRReadback() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let layout = StreetLayout.testStreet
            let scene = StreetSimulation(layout: layout).snapshot
            let size = 256
            let planBudget = 2 * 1024 * 1024
            let exposure = try XCTUnwrap(ToneMapPass.Exposure(stops: 1))
            let settings = try XCTUnwrap(ExposureAdaptation(initialStops: -0.5))
            let paths: [NativeStreetColorPath] = [
                .directSDR, .linearHDRToSDR, .pbrNeutral(exposure: exposure), .meteredPBRNeutral(settings),
            ]
            for path in paths {
                let resolve = try path.resolveStyle.map { try ToneMapPass(device: device, style: $0) }
                let host = Application(layout: layout, title: "Native pass parity fixture", presentation: nil,
                                       decoration: nil, pointLight: nil, colorPath: path)
                let renderer = try host.makeRenderer(device: device)
                let encoder = try NativeStreetPassEncoder(path: path, device: device, queue: renderer.queue)
                let expected = try readStreetPixels(renderer, device: device, scene: scene,
                                                    toneMap: resolve)
                renderer.resetCamera()

                // The fixture supplies a readable SDR output in place of a window drawable.
                let allocation = try XCTUnwrap(OffscreenFramePlan(width: size, height: size,
                                                                 maximumBufferBytes: device.maxBufferLength,
                                                                 budgetBytes: planBudget))
                let targets = try StreetOffscreenBindings.allocate(plan: allocation, device: device)
                let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                                    drawableTexture: targets.output, device: device))
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                XCTAssertEqual(encoder.encode(renderer: renderer, input: .gameplay(scene), frame: frame, slot: 0,
                                             command: command, elapsed: nil), .scene)
                try targets.encodeReadback(command)
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                XCTAssertGreaterThan(Set(expected).count, 12)
                XCTAssertEqual(Data(bytes: targets.readback.contents(), count: targets.readback.length), expected)
            }
        }
    }
}
