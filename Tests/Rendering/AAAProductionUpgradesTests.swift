import AegisAssets
import AegisMetal
import AegisPlatform
import AVFoundation
import Metal
import simd
import XCTest

final class AAAProductionUpgradesTests: XCTestCase {
    func testSceneMeshIndexFormatSelectsAndValidatesUInt32() {
        XCTAssertEqual(SceneMeshIndexFormat.recommended(forVertexCount: 65_536), .uint16)
        XCTAssertEqual(SceneMeshIndexFormat.recommended(forVertexCount: 65_537), .uint32)
        XCTAssertNil(SceneMeshIndexFormat.recommended(forVertexCount: -1))
        XCTAssertEqual(SceneMeshIndexFormat.uint16.metalType, .uint16)
        XCTAssertEqual(SceneMeshIndexFormat.uint32.metalType, .uint32)
        XCTAssertEqual(SceneMeshIndexFormat.uint32.byteCount(indexCount: 300, maximumBytes: 1_200), 1_200)
        XCTAssertNil(SceneMeshIndexFormat.uint32.byteCount(indexCount: 4, maximumBytes: 1_200))
        XCTAssertNil(SceneMeshIndexFormat.uint32.byteCount(indexCount: 300, maximumBytes: 1_199))
    }

    func testSceneMeshUInt32BufferRejectsOutOfRangeIndex() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        XCTAssertNotNil(SceneMeshIndexFormat.makeUInt32Buffer(
            device: device, indices: [0, 1, 70_000], vertexCount: 70_001, maximumBytes: 64))
        XCTAssertNil(SceneMeshIndexFormat.makeUInt32Buffer(
            device: device, indices: [0, 1, 70_001], vertexCount: 70_001, maximumBytes: 64))
    }

    func testProductionRendererBudgetPresetAndCeilings() {
        let standard = SceneSnapshotRendererBudget.standard
        let prod = SceneSnapshotRendererBudget.production
        XCTAssertEqual(standard.maximumMeshes, 128)
        XCTAssertEqual(prod.maximumMeshes, 1_024)
        XCTAssertEqual(prod.maximumResourceBytes, 1_073_741_824)
        XCTAssertGreaterThanOrEqual(SceneSnapshotRendererBudget.maximumMeshCount, 4_096)
        XCTAssertGreaterThanOrEqual(SceneSnapshotRendererBudget.maximumResourceBytes, 4_294_967_296)
    }

    func testBlockTextureUploadBC7AndASTC4KByteCounts() {
        XCTAssertEqual(BlockTextureUpload.maximumDimension, 4_096)
        XCTAssertEqual(BlockTextureUpload.Map.colorBC7.compressedFormat, .bc7_rgbaUnorm_srgb)
        XCTAssertEqual(BlockTextureUpload.Map.linearBC7.compressedFormat, .bc7_rgbaUnorm)
        XCTAssertEqual(BlockTextureUpload.Map.astc4x4SRGB.compressedFormat, .astc_4x4_srgb)
        XCTAssertEqual(BlockTextureUpload.Map.astc4x4Linear.compressedFormat, .astc_4x4_ldr)
        // 4096×4096 level 0 = 1024×1024 blocks × 16 bytes = 16 MiB
        XCTAssertEqual(BlockTextureUpload.Map.colorBC7.compressedByteCount(width: 4_096, height: 4_096, levels: 1),
                       16 * 1_024 * 1_024)
        // Full chain down to 4×4 (11 levels: 4096 -> 4)
        let fullChain = BlockTextureUpload.Map.astc4x4SRGB.compressedByteCount(width: 4_096, height: 4_096, levels: 11)
        XCTAssertNotNil(fullChain)
        XCTAssertNil(BlockTextureUpload.Map.astc4x4SRGB.compressedByteCount(width: 4_096, height: 4_096, levels: 12))
    }

    func testStreetDirectionalShadowSupportsHighResolutions() {
        let low = StreetDirectionalShadow(center: .zero, radius: 16)
        XCTAssertEqual(low?.mapResolution, 512)
        XCTAssertEqual(low?.allocatedLogicalTextureBytes, 512 * 512 * 4)

        let hi = StreetDirectionalShadow(center: .zero, radius: 16, resolution: 4_096)
        XCTAssertEqual(hi?.mapResolution, 4_096)
        XCTAssertEqual(hi?.allocatedLogicalTextureBytes, 4_096 * 4_096 * 4)

        let cascade = StreetDirectionalShadow(center: .zero, radius: 16, anchor: .viewTarget,
                                              farRadius: 48, resolution: 2_048)
        XCTAssertEqual(cascade?.allocatedLogicalTextureBytes, 2 * 2_048 * 2_048 * 4)
        XCTAssertNil(StreetDirectionalShadow(center: .zero, radius: 16, resolution: 777))
    }

    func testClusteredLightGridAssignsOver32Lights() throws {
        let config = try XCTUnwrap(ClusteredLightGrid.Configuration(
            clustersX: 16, clustersY: 9, clustersZ: 24, nearMeters: 0.1, farMeters: 100.0))
        let lights = (0..<128).compactMap { i -> ClusteredLightGrid.LightBounds? in
            ClusteredLightGrid.LightBounds(viewPosition: SIMD3(0, 0, -Float(1 + i % 20)), radiusMeters: 2.0)
        }
        let grid = try XCTUnwrap(ClusteredLightGrid.build(
            configuration: config, lights: lights, projectionScale: SIMD2(1.0, 1.77)))
        XCTAssertEqual(grid.ranges.count, config.clusterCount)
        XCTAssertGreaterThan(grid.lightIndices.count, 32)
        XCTAssertGreaterThan(grid.logicalBytes, 0)
        XCTAssertNotNil(grid.range(x: 8, y: 4, z: 10))
        XCTAssertNil(grid.range(x: 16, y: 0, z: 0))
    }

    func testGPUCullPlanAndFrustumIntersection() throws {
        let plan = try XCTUnwrap(GPUCullPlan(instanceCount: 65_536, batchCount: 256,
                                             maximumBytes: 16 * 1_024 * 1_024))
        XCTAssertGreaterThan(plan.totalLogicalBytes, 0)
        XCTAssertNil(GPUCullPlan(instanceCount: 65_536, batchCount: 256, maximumBytes: 1024))

        let identity = matrix_identity_float4x4
        let frustum = GPUCullPlan.FrustumPlanes(viewProjection: identity)
        XCTAssertTrue(frustum.intersectsSphere(center: SIMD3(0, 0, 0.5), radius: 0.1))
        XCTAssertFalse(frustum.intersectsSphere(center: SIMD3(5, 0, 0.5), radius: 0.1))
    }

    func testSpatialAudioEngineVoiceBounds() {
        let engine = SpatialAudioEngine(limits: .init(maximumVoices: 2)!)
        XCTAssertEqual(engine.activeVoiceCount, 0)
        XCTAssertTrue(engine.registerVoice(id: 1, position: SIMD3(1, 0, -2)))
        XCTAssertTrue(engine.registerVoice(id: 2, position: SIMD3(-1, 0, -3)))
        XCTAssertFalse(engine.registerVoice(id: 3, position: .zero))
        XCTAssertEqual(engine.activeVoiceCount, 2)
        engine.unregisterVoice(id: 1)
        XCTAssertEqual(engine.activeVoiceCount, 1)
        engine.stop()
        XCTAssertEqual(engine.activeVoiceCount, 0)
    }

    func testAgXToneMapPipelineCompiles() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let exposure = try XCTUnwrap(ToneMapPass.Exposure(stops: 0))
        _ = try ToneMapPass(device: device, style: .agx(exposure: exposure))
    }

    func testHDRBloomPassCompilesAndEncodesOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let pass = try HDRBloomPass(device: device)
        func makeHDR(w: Int, h: Int) -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)!
        }
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(pass.encode(sceneHDR: makeHDR(w: 64, h: 64),
                                  scratchHalfA: makeHDR(w: 32, h: 32),
                                  scratchHalfB: makeHDR(w: 32, h: 32),
                                  outputHDR: makeHDR(w: 64, h: 64),
                                  settings: .cinematic,
                                  command: command))
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
    }

    func testIBLSpecEnvironmentGeneratesBoundedBRDFLUT() throws {
        let env = try XCTUnwrap(IBLSpecEnvironment(lutSize: 32, cubeFaceSize: 64, mipLevels: 4))
        XCTAssertEqual(env.lutByteCount, 32 * 32 * 2 * MemoryLayout<Float>.stride)
        XCTAssertGreaterThan(env.cubeLogicalBytes, 0)
        XCTAssertNil(IBLSpecEnvironment(lutSize: 30, cubeFaceSize: 64, mipLevels: 4))
        let lut = env.generateBRDFLUT(sampleCount: 16)
        XCTAssertEqual(lut.count, 32 * 32)
        XCTAssertTrue(lut.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.x >= 0 && $0.y >= 0 })
    }

    func testContactAudioBridgeEnforcesThresholdCooldownAndVoiceCap() {
        let audio = SpatialAudioEngine(limits: .init(maximumVoices: 1)!)
        let bridge = ContactAudioBridge(audio: audio, policy: .init(
            minimumImpulse: 1.0, fullScaleImpulse: 11.0, cooldownSeconds: 0.1)!)
        // Below impulse threshold
        XCTAssertNil(bridge.handle(.init(sourceID: 1, position: .zero, impulse: 0.5, timestampSeconds: 0.0)))
        // Admitted
        let gain = bridge.handle(.init(sourceID: 1, position: SIMD3(1, 0, -2), impulse: 6.0, timestampSeconds: 1.0))
        XCTAssertEqual(gain ?? -1, 0.5, accuracy: 0.001)
        // Cooldown suppresses immediate repeat
        XCTAssertNil(bridge.handle(.init(sourceID: 1, position: SIMD3(1, 0, -2), impulse: 6.0, timestampSeconds: 1.05)))
        // Voice cap blocks second unique source
        XCTAssertNil(bridge.handle(.init(sourceID: 2, position: .zero, impulse: 8.0, timestampSeconds: 1.2)))
        // Re-trigger after cooldown succeeds
        XCTAssertNotNil(bridge.handle(.init(sourceID: 1, position: SIMD3(2, 0, -2), impulse: 8.0, timestampSeconds: 1.2)))
        bridge.release(sourceID: 1)
        XCTAssertEqual(audio.activeVoiceCount, 0)
        audio.stop()
    }

    func testContactBridgeOwnershipSurvivesResetAndExternalVoiceReuse() {
        let audio = SpatialAudioEngine(limits: .init(maximumVoices: 2)!)
        let bridge = ContactAudioBridge(audio: audio)
        XCTAssertTrue(audio.registerVoice(id: 1, position: .zero))
        XCTAssertNil(bridge.handle(.init(sourceID: 1, position: .zero, impulse: 5, timestampSeconds: 1)))
        bridge.release(sourceID: 1)
        XCTAssertEqual(audio.activeVoiceCount, 1)
        XCTAssertNotNil(bridge.handle(.init(sourceID: 2, position: .zero, impulse: 5, timestampSeconds: 1)))
        audio.unregisterVoice(id: 2)
        XCTAssertTrue(audio.registerVoice(id: 2, position: .zero))
        XCTAssertNil(bridge.handle(.init(sourceID: 2, position: .zero, impulse: 5, timestampSeconds: 2)))
        bridge.reset()
        XCTAssertEqual(audio.activeVoiceCount, 2)
        audio.stop()
        XCTAssertNotNil(bridge.handle(.init(sourceID: 3, position: .zero, impulse: 5, timestampSeconds: 3)))
        bridge.reset()
        XCTAssertEqual(audio.activeVoiceCount, 0)
    }

    func testProductionAssetBudgetPresets() {
        XCTAssertGreaterThan(SkinnedMeshPack.Limits.production.maximumBytes, SkinnedMeshPack.Limits.lab.maximumBytes)
        XCTAssertGreaterThan(StaticMeshPack.productionMaximumBytes, StaticMeshPack.maximumBytes)
        XCTAssertGreaterThan(GLTFStaticMeshCompiler.productionMaximumInputBytes, GLTFStaticMeshCompiler.maximumInputBytes)
        XCTAssertGreaterThan(GLTFStaticMeshCompiler.productionMaximumBufferBytes, GLTFStaticMeshCompiler.maximumBufferBytes)
        XCTAssertGreaterThan(GLTFStaticMeshCompiler.productionMaximumDecodedTextureBytes,
                             GLTFStaticMeshCompiler.maximumDecodedBaseColorBytes)
    }

    func testHeroSkinLimitsAndGPUCullParams() {
        let params = GPUCullPass.Parameters(instanceCount: 65_536, batchCount: 128, activeLODMask: 0b11)
        XCTAssertEqual(params.instanceCount, 65_536)
        XCTAssertEqual(params.batchCount, 128)
        XCTAssertEqual(params.activeLODMask, 3)
        XCTAssertEqual(SceneSnapshotSkinLimits.lab.maximumVertices, 4_096)
        XCTAssertEqual(SceneSnapshotSkinLimits.hero.maximumVertices, 131_072)
    }

    func testGPUCullPassResetsClampsAndPopulatesIndirectArgs() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let shaderURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Shaders/Compute/CullInstances.metal")
        let source = try String(contentsOf: shaderURL, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        let pass = try GPUCullPass(device: device, library: library)

        let plan = try XCTUnwrap(GPUCullPlan(instanceCount: 4, batchCount: 2, maximumBytes: 65_536))
        let frustum = GPUCullPlan.FrustumPlanes(viewProjection: matrix_identity_float4x4)
        let bounds: [GPUCullPlan.InstanceBound] = [
            .init(center: SIMD3(0, 0, 0.5), radius: 0.1, batchIndex: 0), // visible (batch 0)
            .init(center: SIMD3(0.1, 0, 0.5), radius: 0.1, batchIndex: 0), // visible, clamped by cap=1
            .init(center: SIMD3(0, 0, 0.5), radius: 0.1, batchIndex: 1), // visible (batch 1)
            .init(center: SIMD3(9, 0, 0.5), radius: 0.1, batchIndex: 1)  // culled
        ]
        let offsets: [UInt32] = [0, 1]
        let capacities: [UInt32] = [1, 3]
        let initialCounts: [UInt32] = [99, 77] // verify reset clears stale counters
        let initialIndirect = [
            MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 3, instanceCount: 42, indexStart: 0, baseVertex: 0, baseInstance: 0),
            MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 3, instanceCount: 19, indexStart: 0, baseVertex: 0, baseInstance: 0)
        ]

        func buf<T>(_ array: [T]) -> any MTLBuffer {
            array.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)! }
        }
        let boundsBuf = buf(bounds)
        let offsetsBuf = buf(offsets)
        let capsBuf = buf(capacities)
        let countsBuf = buf(initialCounts)
        let visibleBuf = device.makeBuffer(length: plan.visibleIndexBufferBytes, options: .storageModeShared)!
        let indirectBuf = buf(initialIndirect)

        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(pass.encode(command: command, plan: plan, frustum: frustum,
                                  boundsBuffer: boundsBuf, batchBaseOffsetsBuffer: offsetsBuf,
                                  batchCapacitiesBuffer: capsBuf, visibleIndicesBuffer: visibleBuf,
                                  batchCountsBuffer: countsBuf, indirectArgsBuffer: indirectBuf))
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)

        let outArgs = indirectBuf.contents().bindMemory(to: MTLDrawIndexedPrimitivesIndirectArguments.self, capacity: 2)
        XCTAssertEqual(outArgs[0].instanceCount, 1) // clamped to capacity 1
        XCTAssertEqual(outArgs[1].instanceCount, 1) // 1 visible, 1 culled
        let outVisible = visibleBuf.contents().bindMemory(to: UInt32.self, capacity: 4)
        XCTAssertTrue(outVisible[0] == 0 || outVisible[0] == 1)
        XCTAssertEqual(outVisible[1], 2)
    }

    func testIBLSpecEnvironmentUploadsRG16FloatTexture() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let env = try XCTUnwrap(IBLSpecEnvironment(lutSize: 32, cubeFaceSize: 64, mipLevels: 4))
        let texture = try XCTUnwrap(env.makeBRDFLUTTexture(device: device, sampleCount: 16))
        XCTAssertEqual(texture.pixelFormat, .rg16Float)
        XCTAssertEqual(texture.width, 32)
        XCTAssertEqual(texture.height, 32)
    }

    func testSpatialAudioEngineBufferScheduling() throws {
        let engine = SpatialAudioEngine(limits: .init(maximumVoices: 2)!)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        XCTAssertTrue(engine.registerVoice(id: 7, position: SIMD3(1, 0, -2), format: format))
        engine.setVolume(0.5, for: 7)
        XCTAssertTrue(engine.scheduleBuffer(buffer, for: 7))
        XCTAssertFalse(engine.play(id: 7)) // engine not started yet
        engine.pause(id: 7)
        engine.unregisterVoice(id: 7)
    }

    func testToneMapPassEncodeWithBloomAgX() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let exposure = try XCTUnwrap(ToneMapPass.Exposure(stops: 0))
        let toneMap = try ToneMapPass(device: device, style: .agx(exposure: exposure))
        let bloom = try HDRBloomPass(device: device)
        func makeTex(_ format: MTLPixelFormat, _ w: Int, _ h: Int, _ usage: MTLTextureUsage) -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            d.usage = usage
            d.storageMode = .private
            return device.makeTexture(descriptor: d)!
        }
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(toneMap.encodeWithBloom(
            sourceHDR: makeTex(.rgba16Float, 64, 64, [.shaderRead]),
            bloomPass: bloom,
            scratchHalfA: makeTex(.rgba16Float, 32, 32, [.shaderRead, .shaderWrite]),
            scratchHalfB: makeTex(.rgba16Float, 32, 32, [.shaderRead, .shaderWrite]),
            compositedHDR: makeTex(.rgba16Float, 64, 64, [.shaderRead, .shaderWrite]),
            output: makeTex(.bgra8Unorm_srgb, 64, 64, [.renderTarget]),
            command: command))
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
    }
}
