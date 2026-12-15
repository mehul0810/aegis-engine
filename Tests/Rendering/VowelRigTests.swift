import AegisCore
import AVFoundation
import Metal
import XCTest

/// The original four-anchor lab rig drives a flat diagnostic mesh. The
/// calibrated orthographic projection maps one millimetre to one pixel.
final class VowelRigTests: XCTestCase {
    private typealias Pixel = SIMD4<UInt8>

    /// Independent of the viseme sampler. One 120 Hz source with two
    /// harmonic formants per vowel. Synthesize directly into offline PCM.
    private func vowels(_ format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000))
        source.frameLength = 96000
        let channel = try XCTUnwrap(source.floatChannelData)[0]
        for frame in 0..<96000 {
            let p = Double(frame) * (2 * Double.pi / 400)
            let a = sin(6 * p) + 0.6 * sin(10 * p)
            let o = sin(4 * p) + 0.6 * sin(7 * p)
            let weight = max(0, 1 - abs(Double(frame - 48000)) / 24000)
            let envelope = min(1, Double(min(frame, 96000 - frame)) / 24000)
            channel[frame] = Float(envelope * (0.04 * sin(p) + 0.12 * (a + weight * (o - a))))
        }
        return source
    }

    func testOfflineVowelsDriveMetalAnchorsAndLOD() throws {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_VOWEL_RIG"] == "1",
              let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory else {
            throw XCTSkip("Requires AEGIS_TEST_VOWEL_RIG=1 and unified Metal memory")
        }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            struct Out { float4 p [[position]]; float value [[flat]]; };
            vertex Out anchor(uint i [[vertex_id]], constant float4 *v [[buffer(0)]]) {
                return {float4(v[i].xy * float2(1,-1) / 64.0f + float2(-1,1), 0, 1), v[i].z};
            }
            fragment float4 tag(Out in [[stage_in]]) { return float4(in.value / 255.0f,0,0,1); }
            """, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "anchor")
        desc.fragmentFunction = library.makeFunction(name: "tag")
        desc.colorAttachments[0].pixelFormat = .rgba8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: desc)
        let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 128,
                                                                height: 128, mipmapped: false)
        target.storageMode = .shared
        target.usage = .renderTarget
        let image = try XCTUnwrap(device.makeTexture(descriptor: target))
        XCTAssertLessThanOrEqual(image.allocatedSize, 1 << 20)
        let take = try XCTUnwrap(FacialPerformance(
            expressions: [.init(tick: 0), .init(tick: 120, blink: 1, smile: 1, brow: 1), .init(tick: 240)],
            visemes: [.init(tick: 0), .init(tick: 60, jaw: 1), .init(tick: 120, round: 1),
                      .init(tick: 180, jaw: 1), .init(tick: 240)], maximumKeys: 8))
        let rig = try [XCTUnwrap(FacialShapeVertex(rest: .zero, jaw: [0,-0.02,0], round: [0,0,0.01])),
                       XCTUnwrap(FacialShapeVertex(rest: [0.03,0,0], smile: [0,0.01,0])),
                       XCTUnwrap(FacialShapeVertex(rest: [0,0.04,0], blink: [0,-0.005,0])),
                       XCTUnwrap(FacialShapeVertex(rest: [0,0.05,0], brow: [0,0.003,0]))]
        var cpu = [Double](), gpu = [Double]()
        func render(_ frame: UInt64, _ strength: Float) throws -> [Pixel] {
            let start = DispatchTime.now().uptimeNanoseconds
            let pose = try XCTUnwrap(take.sample(audioFrame: frame, sampleRate: 48000,
                                                 ticksPerSecond: 120, articulation: strength))
            let points = rig.map { anchor -> SIMD3<Float> in
                let p = anchor.position(pose) * 1000
                return [p.x.rounded(), p.y.rounded(), p.z.rounded()]
            }
            var vertices = [SIMD4<Float>]()
            func rectangle(_ x: Float, _ y: Float, _ half: Float, _ height: Float, _ tag: Float) {
                let a = SIMD4<Float>(x-half,y,tag,0), b = SIMD4<Float>(x+half,y,tag,0)
                let up = SIMD4<Float>(0,height,0,0)
                vertices += [a,b,a+up,b,b+up,a+up]
            }
            // Lower jaw opens the lip gap. Forward rounding contracts the aperture.
            rectangle(64, 80, 16 - points[0].z, 3 - points[0].y, 1)
            for x: Float in [44,84] {
                rectangle(x, 80 - points[1].y, 2, 3, 2)
                rectangle(x, 80 - points[2].y, 8, 2, 3)
                rectangle(x, 80 - points[3].y, 9, 2, 4)
            }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = image
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline)
            vertices.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
            encoder.endEncoding()
            command.commit()
            cpu.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
            var pixels = [Pixel](repeating: .zero, count: 128 * 128)
            pixels.withUnsafeMutableBytes {
                image.getBytes($0.baseAddress!, bytesPerRow: 512, from: MTLRegionMake2D(0,0,128,128), mipmapLevel: 0)
            }
            return pixels
        }

        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 400)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 400))
        node.scheduleBuffer(try vowels(format))
        try engine.start()
        defer { node.stop(); engine.stop() }
        node.play()
        let line = try XCTUnwrap(DialoguePlayback.Line(caption: "A O A", frames: 96000))
        var player = try XCTUnwrap(DialoguePlayback(revision: 1, lines: [line], sampleRate: 48000))
        var first = [Pixel](), prior: SIMD2<Int>?
        for tick in 0...240 {
            if tick > 0 {
                guard try engine.renderOffline(400, to: buffer) == .success, buffer.frameLength == 400 else {
                    return XCTFail("Offline playback failed")
                }
            }
            let clock = engine.manualRenderingSampleTime
            XCTAssertEqual(clock, Int64(tick * 400))
            XCTAssertTrue(player.seek(to: UInt64(clock)))
            let t = min(1, Float(abs(tick - 120)) / 60)
            let strength: Float = 0.25 + 0.75 * t * t * (3 - 2 * t)
            let pixels = try render(player.cursor.frame, strength)
            let width = (0..<128).filter { pixels[80*128+$0].x == 1 }.count
            let height = (0..<128).filter { pixels[$0*128+64].x == 1 }.count
            XCTAssertTrue((12...32).contains(width) && (3...23).contains(height))
            if let prior {
                XCTAssertLessThanOrEqual(abs(width - prior.x), 2)
                XCTAssertLessThanOrEqual(abs(height - prior.y), 2)
            }
            prior = [width,height]
            if tick == 0 { first = pixels }
            if tick == 240 { XCTAssertTrue(first == pixels) }
            if [60,120,180].contains(tick) {
                let signal = try XCTUnwrap(buffer.floatChannelData)[0]
                func amplitude(_ harmonic: Int) -> Double {
                    var sum = 0.0
                    for i in 0..<400 {
                        sum += Double(signal[i]) * sin(Double(i * harmonic) * (2 * Double.pi / 400))
                    }
                    return sum / 200
                }
                XCTAssertGreaterThan(amplitude(tick == 120 ? 4 : 6), 0.11)
                XCTAssertLessThan(abs(amplitude(tick == 120 ? 6 : 4)), 0.01)
                XCTAssertEqual(height, tick == 120 ? 3 : 23)
                XCTAssertEqual(width, tick == 120 ? 26 : 32)
            }
            if tick == 120 {
                player.setInterrupted(true)
                XCTAssertFalse(player.seek(to: 48001))
                XCTAssertNil(take.sample(audioFrame: player.cursor.frame, sampleRate: 48000,
                                         ticksPerSecond: 120, articulation: .nan))
                let close = try render(player.cursor.frame, 1)
                XCTAssertEqual((0..<128).filter { close[80*128+$0].x == 1 }.count, 12)
                XCTAssertEqual((0..<128).filter { close[$0*128+64].x == 1 }.count, 3)
                XCTAssertEqual(close.filter { $0.x == 1 }.count, 36)
                for (tag, row, count) in [(UInt8(2), 70, 24), (3, 45, 64), (4, 27, 72)] {
                    let mask = close.indices.filter { close[$0].x == tag }
                    XCTAssertEqual(mask.count, count)
                    XCTAssertEqual(mask.first.map { $0 / 128 }, row)
                    XCTAssertEqual(mask, pixels.indices.filter { pixels[$0].x == tag })
                }
                player.setInterrupted(false)
                XCTAssertTrue(try render(player.cursor.frame, strength) == pixels)
            }
        }
        XCTAssertTrue(gpu.allSatisfy { $0 > 0 })
        let tail = (cpu.count * 95 - 1) / 100
        print("Vowel rig draws \(cpu.count) target bytes \(image.allocatedSize) CPU p95 ms \(cpu.sorted()[tail]) GPU p95 ms \(gpu.sorted()[tail])")
        XCTAssertLessThan(cpu.sorted()[tail], 5)
        XCTAssertLessThan(gpu.sorted()[tail], 33.34)
    }
}
