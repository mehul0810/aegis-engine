import AegisCore
import AegisMetal
import AegisPlatform
import Metal
import simd
import XCTest

final class ProductionSystemsPhase2Tests: XCTestCase {
    func testHiZPyramidComputesConservativeMaxDepth() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let pass = try HiZOcclusionPass(device: device, width: 16, height: 16)

        // Create a depth32Float source filled with 0.25 except one far texel at 0.90.
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: 16, height: 16, mipmapped: false)
        srcDesc.storageMode = .shared
        srcDesc.usage = [.shaderRead]
        let src = try XCTUnwrap(device.makeTexture(descriptor: srcDesc))
        var depths = [Float](repeating: 0.25, count: 16 * 16)
        depths[15 * 16 + 15] = 0.90
        depths.withUnsafeBytes {
            src.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: 16 * 4)
        }

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(pass.encode(depthSource: src, command: cmd))

        // Copy top 1x1 mip (level 4) back to a shared buffer for CPU verification.
        let topLevel = pass.mipLevels - 1
        let readback = try XCTUnwrap(device.makeBuffer(length: 16, options: .storageModeShared))
        let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
        blit.copy(from: pass.pyramidTexture, sourceSlice: 0, sourceLevel: topLevel,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                  to: readback, destinationOffset: 0, destinationBytesPerRow: 4, destinationBytesPerImage: 4)
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)

        let maxDepth = readback.contents().bindMemory(to: Float.self, capacity: 1)[0]
        XCTAssertEqual(maxDepth, 0.90, accuracy: 0.001, "Top Hi-Z mip must retain the conservative furthest depth")
    }

    func testBatchedSkinningPassTransformsVerticesAndAppliesCorrectiveDelta() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let pass = try BatchedSkinningPass(device: device)

        let restVerts: [BatchedSkinningPass.VertexInput] = [
            .init(position: SIMD3(1, 0, 0), normal: SIMD3(0, 1, 0),
                  joints: SIMD4(0, 0, 0, 0), weights: SIMD4(1, 0, 0, 0))
        ]
        // Bone 0 translates by (+5, +2, -1)
        let palette: [simd_float4x4] = [
            simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [5, 2, -1, 1]))
        ]
        // Pose-space corrective adds (0, +1, 0) at weight 0.5 => (0, +0.5, 0)
        let deltas: [SIMD4<Float>] = [SIMD4(0, 1, 0, 0)]

        func buf<T>(_ array: [T]) -> any MTLBuffer {
            array.withUnsafeBytes {
                device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared)!
            }
        }
        let outBuf = try XCTUnwrap(device.makeBuffer(length: MemoryLayout<ProductionFramePipeline.Vertex>.stride,
                                                     options: .storageModeShared))
        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(pass.encode(command: cmd,
                                  dispatches: [.init(vertexCount: 1, paletteBase: 0, correctiveWeight: 0.5, outputBase: 0)],
                                  restVerticesBuffer: buf(restVerts),
                                  paletteBuffer: buf(palette),
                                  correctiveDeltasBuffer: buf(deltas),
                                  outputVerticesBuffer: outBuf))
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)

        let out = outBuf.contents().bindMemory(to: ProductionFramePipeline.Vertex.self, capacity: 1)[0]
        XCTAssertEqual(out.position.x, 6.0, accuracy: 0.001)
        XCTAssertEqual(out.position.y, 2.5, accuracy: 0.001)
        XCTAssertEqual(out.position.z, -1.0, accuracy: 0.001)
        XCTAssertEqual(out.normal.y, 1.0, accuracy: 0.001)
    }

    func testToneMapPassEncodeLUT3DAppliesColorGrade() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }

        func tex2D(_ rgba: [UInt8]) -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 4, height: 4, mipmapped: false)
            d.usage = [.shaderRead, .renderTarget]
            d.storageMode = .shared
            let t = device.makeTexture(descriptor: d)!
            rgba.withUnsafeBytes {
                t.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 16)
            }
            return t
        }
        // Source is solid red (255, 0, 0, 255)
        let src = tex2D((0..<16).flatMap { _ in [UInt8(255), 0, 0, 255] })
        let dst = tex2D([UInt8](repeating: 0, count: 64))

        // 2x2x2 3D LUT swapping R and B channels: (r,g,b) -> (b,g,r)
        let lutDesc = MTLTextureDescriptor()
        lutDesc.textureType = .type3D
        lutDesc.pixelFormat = .rgba8Unorm
        lutDesc.width = 2; lutDesc.height = 2; lutDesc.depth = 2
        lutDesc.usage = [.shaderRead]
        lutDesc.storageMode = .shared
        let lut = try XCTUnwrap(device.makeTexture(descriptor: lutDesc))
        var lutBytes: [UInt8] = []
        for z in 0..<2 {
            for y in 0..<2 {
                for x in 0..<2 {
                    lutBytes.append(contentsOf: [UInt8(z * 255), UInt8(y * 255), UInt8(x * 255), 255])
                }
            }
        }
        lutBytes.withUnsafeBytes {
            lut.replace(region: MTLRegionMake3D(0, 0, 0, 2, 2, 2), mipmapLevel: 0, slice: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: 8, bytesPerImage: 16)
        }

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(try ToneMapPass.encodeLUT3D(device: device, source: src, lut: lut,
                                                  output: dst, blend: 1.0, command: cmd))
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)

        var out = [UInt8](repeating: 0, count: 64)
        out.withUnsafeMutableBytes {
            dst.getBytes($0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
        }
        XCTAssertLessThan(out[0], 20, "Red channel should swap to ~0")
        XCTAssertGreaterThan(out[2], 235, "Blue channel should swap to ~255")
    }

    func testNativeMixKeepsForeignVoicesAndDeterministicPriorityFallback() {
        let audio = SpatialAudioEngine(limits: .init(maximumVoices: 3)!)
        let mix = AudioMixRuntime(engine: audio)
        XCTAssertTrue(audio.registerVoice(id: 1, position: .zero))
        XCTAssertTrue(mix.requestVoice(id: 20, bus: .ambience, priority: .ambience, position: .zero))
        XCTAssertTrue(mix.requestVoice(id: 10, bus: .ambience, priority: .ambience, position: .zero))
        XCTAssertFalse(mix.requestVoice(id: 1, bus: .dialogue, priority: .dialogue, position: .zero))
        XCTAssertFalse(mix.requestVoice(id: 30, bus: .dialogue, priority: .dialogue, position: [.nan, 0, 0]))
        XCTAssertEqual(mix.voiceCount, 2)
        XCTAssertTrue(mix.requestVoice(id: 30, bus: .dialogue, priority: .dialogue, position: .zero))
        XCTAssertNil(mix.effectiveGain(for: 10))
        XCTAssertNotNil(mix.effectiveGain(for: 20))
        audio.unregisterVoice(id: 20)
        XCTAssertTrue(audio.registerVoice(id: 20, position: .zero))
        mix.releaseVoice(id: 20)
        mix.reset()
        XCTAssertEqual(audio.activeVoiceCount, 2)
        XCTAssertEqual(mix.voiceCount, 0)
    }

    func testAudioMixRuntimeVoiceStealingDopplerAndDucking() {
        let engine = SpatialAudioEngine(limits: .init(maximumVoices: 1)!)
        let mix = AudioMixRuntime(engine: engine, musicDuckFactor: 0.25)

        XCTAssertTrue(mix.requestVoice(id: 1, bus: .ambience, priority: .ambience, position: .zero))
        // Equal priority cannot steal
        XCTAssertFalse(mix.requestVoice(id: 2, bus: .ambience, priority: .ambience, position: .zero))
        // Higher priority steals ambience voice cleanly
        XCTAssertTrue(mix.requestVoice(id: 3, bus: .music, priority: .vehicle, position: .zero, baseGain: 1.0))
        XCTAssertEqual(mix.voiceCount, 1)
        XCTAssertEqual(mix.effectiveGain(for: 3) ?? -1, 1.0, accuracy: 0.001)

        // Dialogue ducks music bus
        mix.setDialogueActive(true)
        XCTAssertEqual(mix.effectiveGain(for: 3) ?? -1, 0.25, accuracy: 0.001)

        // Doppler: source at z=-20 moving +Z toward listener at z=0 raises pitch > 1, moving -Z away lowers < 1
        let approaching = AudioMixRuntime.dopplerPitch(
            listenerPos: .zero, listenerVel: .zero,
            sourcePos: SIMD3(0, 0, -20), sourceVel: SIMD3(0, 0, 30))
        let receding = AudioMixRuntime.dopplerPitch(
            listenerPos: .zero, listenerVel: .zero,
            sourcePos: SIMD3(0, 0, -20), sourceVel: SIMD3(0, 0, -30))
        XCTAssertGreaterThan(approaching, 1.05)
        XCTAssertLessThan(receding, 0.95)
        mix.releaseVoice(id: 3)
        engine.stop()
    }

    func testCascadedShadowPlanSplitsAndSelectsMonotonically() throws {
        let plan = try XCTUnwrap(CascadedShadowPlan(
            cascadeCount: 4, resolution: 2_048, nearMeters: 0.1, farMeters: 200,
            fovYRadians: .pi / 3, aspectRatio: 16.0 / 9.0,
            cameraView: matrix_identity_float4x4,
            sunDirectionTowardLight: SIMD3(-0.5, 0.8, 0.3)))
        XCTAssertEqual(plan.cascades.count, 4)
        for i in 1..<plan.cascades.count {
            XCTAssertGreaterThan(plan.cascades[i].splitFarMeters, plan.cascades[i - 1].splitFarMeters)
            XCTAssertEqual(plan.cascades[i].splitNearMeters, plan.cascades[i - 1].splitFarMeters, accuracy: 1e-4)
        }
        XCTAssertEqual(plan.cascadeIndex(forViewDepth: 0.5), 0)
        XCTAssertEqual(plan.cascadeIndex(forViewDepth: 199.0), 3)
    }

    func testIrradianceProbeGridInterpolatesAndRejectsInvalidBounds() throws {
        var grid = try XCTUnwrap(IrradianceProbeGrid(
            origin: .zero, spacing: SIMD3(2, 2, 2), countX: 2, countY: 2, countZ: 2,
            fill: .constantAmbient(SIMD3(0.2, 0.2, 0.2))))
        XCTAssertTrue(grid.setProbe(x: 1, y: 0, z: 0, .constantAmbient(SIMD3(1.0, 0.2, 0.2))))
        let left = grid.sampleIrradiance(worldPosition: SIMD3(0, 0, 0), normal: SIMD3(0, 1, 0), normalBiasMeters: 0)
        let right = grid.sampleIrradiance(worldPosition: SIMD3(2, 0, 0), normal: SIMD3(0, 1, 0), normalBiasMeters: 0)
        XCTAssertGreaterThan(right.x, left.x + 0.5)
        XCTAssertNil(IrradianceProbeGrid(origin: .zero, spacing: SIMD3(0, 1, 1), countX: 2, countY: 2, countZ: 2))
    }
}
