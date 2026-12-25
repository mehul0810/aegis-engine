import AegisCore
import AegisMetal
import Metal
import simd
import XCTest

final class Phase4PhotorealismTests: XCTestCase {
    private static func makePerspective(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let f = 1 / tan(fovY * 0.5), q = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, q, -1), SIMD4(0, 0, q * near, 0)
        ))
    }

    private static func buf<T>(_ device: any MTLDevice, _ array: [T]) -> any MTLBuffer {
        if array.isEmpty { return device.makeBuffer(length: 16, options: .storageModeShared)! }
        return array.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared)!
        }
    }

    func testScreenSpaceEffectsAppliesVolumetricFogToFarPixels() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let w = 32, h = 32
        let ssfx = try ScreenSpaceEffectsPass(device: device, width: w, height: h)

        // Black HDR input, far depth (0.99) -> volumetric fog must raise pixel radiance toward fog color!
        let hdrDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        hdrDesc.usage = [.shaderRead]; hdrDesc.storageMode = .shared
        let hdr = try XCTUnwrap(device.makeTexture(descriptor: hdrDesc))
        [Float16](repeating: 0, count: w * h * 4).withUnsafeBytes {
            hdr.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8)
        }
        let dDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: w, height: h, mipmapped: false)
        dDesc.usage = [.shaderRead]; dDesc.storageMode = .shared
        let depth = try XCTUnwrap(device.makeTexture(descriptor: dDesc))
        [Float](repeating: 0.99, count: w * h).withUnsafeBytes {
            depth.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4)
        }

        let proj = Self.makePerspective(fovY: .pi / 3, aspect: 1, near: 0.1, far: 200)
        let weather = try XCTUnwrap(WeatherConsequenceState(rainIntensity: 0.9, fogDensity: 0.8, windSpeedMPS: 5, puddleWetness: 0.7))
        let params = ScreenSpaceEffectsPass.Parameters(
            projection: proj, width: w, height: h,
            fogExtinctionPerMeter: weather.fogExtinctionPerMeter,
            fogColor: SIMD3(0.5, 0.6, 0.8))

        let readback = try XCTUnwrap(device.makeBuffer(length: w * h * 8, options: .storageModeShared))
        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(ssfx.encode(sceneHDR: hdr, depthTexture: depth, parameters: params, command: cmd))
        let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
        blit.copy(from: ssfx.outputHDRTexture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: readback, destinationOffset: 0, destinationBytesPerRow: w * 8, destinationBytesPerImage: w * h * 8)
        blit.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)

        let out = readback.contents().bindMemory(to: Float16.self, capacity: w * h * 4)
        XCTAssertGreaterThan(Float(out[(16 * w + 16) * 4 + 2]), 0.25, "Volumetric fog must scatter blue sky haze into distant pixels (expected ~0.2705 from Beer-Lambert)")
    }

    func testProductionV2EncodeCascadesAndMetalFX2xEndToEnd() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let inW = 64, inH = 64
        let v2 = try ProductionForwardV2Pass(device: device, width: inW, height: inH, iblLUTSize: 32, iblSampleCount: 16)
        let mfx = try ProductionTemporalUpscalePass(device: device, inputWidth: inW, inputHeight: inH)

        let saDesc = MTLTextureDescriptor()
        saDesc.textureType = .type2DArray; saDesc.pixelFormat = .depth32Float
        saDesc.width = 512; saDesc.height = 512; saDesc.arrayLength = 4
        saDesc.storageMode = .private; saDesc.usage = [.renderTarget, .shaderRead]
        let shadowArray = try XCTUnwrap(device.makeTexture(descriptor: saDesc))

        let csmPlan = try XCTUnwrap(CascadedShadowPlan(
            cascadeCount: 4, resolution: 512, nearMeters: 0.1, farMeters: 100,
            fovYRadians: .pi / 3, aspectRatio: 1, cameraView: matrix_identity_float4x4,
            sunDirectionTowardLight: SIMD3(-0.4, 0.8, 0.4)))
        let cullPlan = try XCTUnwrap(GPUCullPlan(instanceCount: 1, batchCount: 1, maximumBytes: 65_536))
        let verts: [ProductionForwardV2Pass.Vertex] = [
            .init(position: SIMD3(-2, -2, -5), normal: SIMD3(0, 0, 1)),
            .init(position: SIMD3(2, -2, -5), normal: SIMD3(0, 0, 1)),
            .init(position: SIMD3(2, 2, -5), normal: SIMD3(0, 0, 1)),
            .init(position: SIMD3(-2, 2, -5), normal: SIMD3(0, 0, 1)),
        ]
        let indices: [UInt32] = [0, 1, 2, 0, 2, 3]
        let inst = [ProductionForwardV2Pass.Instance(model: matrix_identity_float4x4)]
        let mats = [ProductionForwardV2Pass.Material(baseColor: SIMD3(0.8, 0.6, 0.4), emissive: SIMD3(0.5, 0.3, 0.2))]
        let bounds = [GPUCullPlan.InstanceBound(center: SIMD3(0, 0, -5), radius: 3, batchIndex: 0)]
        let batches = [ProductionFramePipeline.BatchDraw(batchBaseOffset: 0, batchIndex: 0)]

        let proj = Self.makePerspective(fovY: .pi / 3, aspect: 1, near: 0.1, far: 100)
        let camera = ProductionForwardV2Pass.Camera(
            view: matrix_identity_float4x4, viewProjection: proj, eyeWorld: .zero,
            viewportWidth: inW, viewportHeight: inH, csmEnabled: true, sunIntensity: 3.0)
        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 4, clustersY: 4, clustersZ: 4))
        let grid = try XCTUnwrap(ClusteredLightGrid.build(configuration: clusterCfg, lights: [], projectionScale: SIMD2(proj[0][0], proj[1][1])))
        let cParams = ProductionFramePipeline.ClusterGridParams(configuration: clusterCfg, width: inW, height: inH)

        let out64Desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: inW, height: inH, mipmapped: false)
        out64Desc.usage = [.renderTarget]; out64Desc.storageMode = .private
        let out64 = try XCTUnwrap(device.makeTexture(descriptor: out64Desc))
        let out128Desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: inW * 2, height: inH * 2, mipmapped: false)
        out128Desc.usage = [.renderTarget, .shaderRead]; out128Desc.storageMode = .shared
        let out128 = try XCTUnwrap(device.makeTexture(descriptor: out128Desc))

        let vBuf = Self.buf(device, verts); let iBuf = Self.buf(device, indices)
        let instBuf = Self.buf(device, inst); let mBuf = Self.buf(device, mats)
        let bBuf = Self.buf(device, bounds); let offBuf = Self.buf(device, [UInt32(0)])
        let capBuf = Self.buf(device, [UInt32(1)])
        let visBuf = device.makeBuffer(length: 16, options: .storageModeShared)!
        let cntBuf = device.makeBuffer(length: 16, options: .storageModeShared)!
        let indBuf = Self.buf(device, [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)])

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(v2.encodeCascades(
            command: cmd, plan: csmPlan, shadowArray: shadowArray, cullPlan: cullPlan,
            vertexBuffer: vBuf, indexBuffer: iBuf, instancesBuffer: instBuf,
            boundsBuffer: bBuf, batchBaseOffsetsBuffer: offBuf, batchCapacitiesBuffer: capBuf,
            visibleIndicesBuffer: visBuf, batchCountsBuffer: cntBuf, indirectArgsBuffer: indBuf, batches: batches))
        XCTAssertTrue(v2.encodeFrame(
            command: cmd, camera: camera, frustum: .init(viewProjection: proj), cullPlan: cullPlan,
            vertexBuffer: vBuf, indexBuffer: iBuf, instancesBuffer: instBuf, materialsBuffer: mBuf,
            boundsBuffer: bBuf, batchBaseOffsetsBuffer: offBuf, batchCapacitiesBuffer: capBuf,
            visibleIndicesBuffer: visBuf, batchCountsBuffer: cntBuf, indirectArgsBuffer: indBuf,
            batches: batches, cascades: .init(plan: csmPlan), cascadeShadowArray: shadowArray,
            probeSHBuffer: device.makeBuffer(length: 16, options: .storageModeShared)!,
            clusterParams: cParams, clusterRangesBuffer: Self.buf(device, grid.ranges),
            clusterLightIndicesBuffer: Self.buf(device, grid.lightIndices as [UInt16]),
            localLightsBuffer: device.makeBuffer(length: 64, options: .storageModeShared)!, output: out64))
        XCTAssertTrue(mfx.encode(colorHDR: v2.sceneHDRTexture, depthTexture: v2.depthTexture,
                                 velocityTexture: v2.velocityTexture, output: out128,
                                 resetHistory: true, command: cmd))
        cmd.commit(); cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)

        var rgba = [UInt8](repeating: 0, count: 128 * 128 * 4)
        rgba.withUnsafeMutableBytes {
            out128.getBytes($0.baseAddress!, bytesPerRow: 128 * 4, from: MTLRegionMake2D(0, 0, 128, 128), mipmapLevel: 0)
        }
        let centerIdx = (64 * 128 + 64) * 4
        XCTAssertGreaterThan(Int(rgba[centerIdx + 2]), 80, "MetalFX 2x reconstructed 128x128 center pixel must be brightly lit")
    }
}
