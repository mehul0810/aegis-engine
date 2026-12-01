import AegisMetal
import Metal
import XCTest

final class SerialRenderPassProfilerTests: XCTestCase {
    func testBoundsPassesAndReadsResolveStagesOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try SerialRenderPassProfiler(device: device, maximumPasses: 17))
        let profiler: SerialRenderPassProfiler
        do {
            profiler = try SerialRenderPassProfiler(device: device, maximumPasses: 1)
        } catch SerialRenderPassProfiler.Failure.unsupported {
            throw XCTSkip("Render stage timestamp sampling unavailable on this device")
        }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let inputInfo = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: ToneMapPass.sceneFormat, width: 320, height: 192, mipmapped: false
        )
        inputInfo.usage = [.renderTarget, .shaderRead]
        let input = try XCTUnwrap(device.makeTexture(descriptor: inputInfo))
        let outputInfo = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: ToneMapPass.outputFormat, width: 320, height: 192, mipmapped: false
        )
        outputInfo.usage = .renderTarget
        let output = try XCTUnwrap(device.makeTexture(descriptor: outputInfo))
        let resolve = try ToneMapPass(device: device)

        let abandoned = try XCTUnwrap(queue.makeCommandBuffer())
        let abandonedPass = MTLRenderPassDescriptor()
        XCTAssertTrue(profiler.attach(to: abandonedPass, command: abandoned))
        let oldBuffer = try XCTUnwrap(abandonedPass.sampleBufferAttachments[0]?.sampleBuffer)
        try profiler.discardUnsubmittedCommand()
        let next = try XCTUnwrap(queue.makeCommandBuffer())
        let nextPass = MTLRenderPassDescriptor()
        XCTAssertTrue(profiler.attach(to: nextPass, command: next))
        XCTAssertFalse(nextPass.sampleBufferAttachments[0]?.sampleBuffer === oldBuffer)
        try profiler.discardUnsubmittedCommand()

        for _ in 0..<2 {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let clear = MTLRenderPassDescriptor()
            clear.colorAttachments[0].texture = input
            clear.colorAttachments[0].loadAction = .clear
            clear.colorAttachments[0].storeAction = .store
            try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: clear)).endEncoding()
            XCTAssertTrue(resolve.encode(source: input, output: output, command: command, profiler: profiler))
            XCTAssertFalse(profiler.attach(to: MTLRenderPassDescriptor(), command: command))
            XCTAssertThrowsError(try profiler.readCompletedCommand())
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            XCTAssertThrowsError(try profiler.discardUnsubmittedCommand())
            let samples = try profiler.readCompletedCommand()
            XCTAssertEqual(samples.count, 1)
            XCTAssertGreaterThan(try XCTUnwrap(samples[0].vertexMilliseconds), 0)
            XCTAssertGreaterThan(try XCTUnwrap(samples[0].fragmentMilliseconds), 0)
        }
    }
}
