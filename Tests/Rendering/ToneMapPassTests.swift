import AegisMetal
import Foundation
import Metal
import XCTest

final class ToneMapPassTests: XCTestCase {
    func testExposureRejectsNonfiniteValuesAndOutOfRangeStops() {
        for stops in [Float.nan, Float.infinity, -Float.infinity, -8.01, 8.01] {
            XCTAssertNil(ToneMapPass.Exposure(stops: stops))
        }
        for stops: Float in [-8, 0, 8] {
            XCTAssertEqual(ToneMapPass.Exposure(stops: stops)?.stops, stops)
        }
    }

    func testPBRNeutralMatchesIndependentLinearReference() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let swatches: [SIMD4<Float16>] = [
            [0, 0, 0, 1], [0.02, 0.03, 0.07, 1], [0.18, 0.18, 0.18, 1], [0.5, 0.2, 0.1, 1],
            [0.79, 0.79, 0.79, 1], [0.81, 0.81, 0.81, 1], [2, 0.5, 0, 1], [24, 6, 0.5, 1],
            [65504, 65504, 65504, 1], [-1, 0.18, Float16.nan, 1],
            [Float16.infinity, -Float16.infinity, Float16.nan, 1],
        ]
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                   width: swatches.count, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        swatches.withUnsafeBytes { bytes in
            source.replace(region: MTLRegionMake2D(0, 0, swatches.count, 1), mipmapLevel: 0,
                           withBytes: bytes.baseAddress!, bytesPerRow: bytes.count)
        }
        let plan = try XCTUnwrap(OffscreenFramePlan(width: swatches.count, height: 1,
                                                   maximumBufferBytes: device.maxBufferLength, budgetBytes: 4096))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let initial = try XCTUnwrap(ToneMapPass.Exposure(stops: 0))
        let pass = try ToneMapPass(device: device, style: .pbrNeutral(exposure: initial))
        for stops: Float in [-1, 0, 1] {
            let exposure = try XCTUnwrap(ToneMapPass.Exposure(stops: stops))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(pass.encode(source: source, output: targets.output, command: command, exposureOverride: exposure))
            try targets.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let pixels = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
            for (index, swatch) in swatches.enumerated() {
                let expected = expectedSRGB(swatch, stops: Double(stops))
                let actual = [pixels[index * 4 + 2], pixels[index * 4 + 1], pixels[index * 4]]
                for (value, reference) in zip(actual, expected) {
                    XCTAssertLessThanOrEqual(abs(Int(value) - reference), 1, "Swatch \(index), exposure \(stops)")
                }
                XCTAssertEqual(pixels[index * 4 + 3], 255)
            }
        }
    }

    func testReferenceReinhardMatchesSRGBTransferKneeAndExposureControl() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        // Invert Reinhard to place two readbacks on opposite sides of the sRGB
        // linear-light transfer knee, plus neutral, saturated, and HDR samples.
        func reinhardInput(_ output: Double) -> Float16 { Float16(output / (1 - output)) }
        let swatches: [SIMD4<Float16>] = [
            [reinhardInput(0.0029), reinhardInput(0.0029), reinhardInput(0.0029), 1],
            [reinhardInput(0.0034), reinhardInput(0.0034), reinhardInput(0.0034), 1],
            [reinhardInput(0.18), reinhardInput(0.18), reinhardInput(0.18), 1],
            [2, 0.5, 0.1, 1], [0, 0, 2, 1], [24, 6, 0.5, 1], [65504, 0, 0, 1],
        ]
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                   width: swatches.count, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        swatches.withUnsafeBytes { bytes in
            source.replace(region: MTLRegionMake2D(0, 0, swatches.count, 1), mipmapLevel: 0,
                           withBytes: bytes.baseAddress!, bytesPerRow: bytes.count)
        }
        let plan = try XCTUnwrap(OffscreenFramePlan(width: swatches.count, height: 1,
                                                   maximumBufferBytes: device.maxBufferLength, budgetBytes: 4096))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let pass = try ToneMapPass(device: device, style: .reference)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(pass.encode(source: source, output: targets.output, command: command))
        try targets.encodeReadback(command)
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)

        let pixels = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
        for (index, swatch) in swatches.enumerated() {
            let expected = expectedReferenceSRGB(swatch)
            let actual = [pixels[index * 4 + 2], pixels[index * 4 + 1], pixels[index * 4]]
            for (value, reference) in zip(actual, expected) {
                XCTAssertLessThanOrEqual(abs(Int(value) - reference), 1, "Reference swatch \(index)")
            }
            XCTAssertEqual(pixels[index * 4 + 3], 255)
        }

        // These controls show the reference swatches would reject linear output
        // without the attachment transfer and a material exposure shift.
        let belowKnee = expectedReferenceSRGB(swatches[0])
        let untransferred = (0..<3).map { index -> Int in
            let radiance = max(0, Double(swatches[0][index]))
            let value = radiance / (1 + radiance)
            return Int((255 * value).rounded())
        }
        XCTAssertGreaterThan(maximumChannelDelta(belowKnee, untransferred), 3,
                             "A missing sRGB transfer must be distinguishable at low radiance")
        let correctExposure = expectedReferenceSRGB(swatches[3])
        let oneStopHigh = expectedReferenceSRGB(swatches[3], stops: 1)
        XCTAssertGreaterThan(maximumChannelDelta(correctExposure, oneStopHigh), 3,
                             "The HDR highlight must reject a one-stop exposure error")
    }

    func testMeterReadsRec709AndRejectsPendingOrInvalidSamples() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                   width: 2, height: 2, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let meter = try HDRLuminanceMeter(queue: queue)

        func read(_ pixels: [SIMD4<Float16>]) throws -> HDRLuminanceMeter.Reading {
            pixels.withUnsafeBytes { bytes in
                source.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
                               withBytes: bytes.baseAddress!, bytesPerRow: 2 * MemoryLayout<SIMD4<Float16>>.stride)
            }
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(meter.encode(source: source, command: command))
            XCTAssertNil(meter.takeReading())
            XCTAssertFalse(meter.encode(source: source, command: command))
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return try XCTUnwrap(meter.takeReading())
        }

        let colors = try read([[1, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 1], [Float16.nan, 1, 1, 1]])
        XCTAssertEqual(colors.sampledPixels, 4)
        XCTAssertEqual(colors.validPixels, 3)
        XCTAssertEqual(try XCTUnwrap(colors.medianLuminance), 0.2126, accuracy: 0.0001)
        let black = try read(Array(repeating: [0, 0, 0, 1], count: 4))
        XCTAssertEqual(black.validPixels, 4)
        XCTAssertNil(black.medianLuminance)
        let invalid: SIMD4<Float16> = [.nan, 0, 0, 1]
        let sparse = try read([[1, 1, 1, 1], invalid, invalid, invalid])
        XCTAssertEqual(sparse.validPixels, 1)
        XCTAssertNil(sparse.medianLuminance)
    }

    // Double-precision scalar oracle from the published linear Rec.709 equations.
    private func expectedSRGB(_ swatch: SIMD4<Float16>, stops: Double) -> [Int] {
        let input = (0..<3).map { index -> Double in
            let channel = Double(swatch[index])
            return channel.isFinite ? max(0, channel) * pow(2, stops) : 0
        }
        let minimum = input.min() ?? 0
        let pedestal = minimum > 0.08 ? 0.04 : minimum - minimum * minimum / 0.16
        let shifted = input.map { $0 - pedestal }
        let peak = shifted.max() ?? 0
        let linear: [Double]
        if peak > 0.76 {
            let compressed = 1 - 0.0576 / (peak - 0.52)
            let colorWeight = 1 / (1 + 0.15 * (peak - compressed))
            linear = shifted.map { compressed * ((1 - colorWeight) + colorWeight * $0 / peak) }
        } else {
            linear = shifted
        }
        return linear.map {
            let sw = $0 <= 0.0031308 ? 12.92 * $0 : 1.055 * pow($0, 1 / 2.4) - 0.055
            return Int((255 * sw).rounded())
        }
    }

    private func expectedReferenceSRGB(_ swatch: SIMD4<Float16>, stops: Double = 0) -> [Int] {
        (0..<3).map { index in
            let radiance = Double(swatch[index])
            let finite = radiance.isFinite ? max(0, radiance) : 0
            let linear = finite * pow(2, stops) / (1 + finite * pow(2, stops))
            let encoded = linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
            return Int((255 * encoded).rounded())
        }
    }

    private func maximumChannelDelta(_ lhs: [Int], _ rhs: [Int]) -> Int {
        zip(lhs, rhs).map { abs($0 - $1) }.max() ?? 0
    }
}
