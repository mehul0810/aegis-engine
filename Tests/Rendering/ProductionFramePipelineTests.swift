import AegisCore
import AegisMetal
import AegisPlatform
import AVFoundation
import Metal
import simd
import XCTest

final class ProductionFramePipelineTests: XCTestCase {
    private static func makePerspective(fovYRadians: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let f = 1.0 / tan(fovYRadians * 0.5)
        let q = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0),
            SIMD4(0, f, 0, 0),
            SIMD4(0, 0, q, -1),
            SIMD4(0, 0, q * near, 0)
        ))
    }

    private static func makeOrtho(left: Float, right: Float, bottom: Float, top: Float, near: Float, far: Float) -> simd_float4x4 {
        let rl = right - left
        let tb = top - bottom
        let fn = far - near
        return simd_float4x4(columns: (
            SIMD4(2 / rl, 0, 0, 0),
            SIMD4(0, 2 / tb, 0, 0),
            SIMD4(0, 0, -1 / fn, 0),
            SIMD4(-(right + left) / rl, -(top + bottom) / tb, -near / fn, 1)
        ))
    }

    private static func makeLookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(center - eye)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        return simd_float4x4(columns: (
            SIMD4(s.x, u.x, -f.x, 0),
            SIMD4(s.y, u.y, -f.y, 0),
            SIMD4(s.z, u.z, -f.z, 0),
            SIMD4(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)
        ))
    }

    private static func makeSharedBuffer<T>(_ device: any MTLDevice, _ array: [T]) -> any MTLBuffer {
        if array.isEmpty {
            return device.makeBuffer(length: 16, options: .storageModeShared)!
        }
        return array.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared)!
        }
    }

    private static func makeOutputTexture(_ device: any MTLDevice, width: Int, height: Int) -> any MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)!
    }

    private static func readBGRA(_ texture: any MTLTexture) -> [SIMD4<UInt8>] {
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return stride(from: 0, to: bytes.count, by: 4).map {
            SIMD4(bytes[$0 + 2], bytes[$0 + 1], bytes[$0], bytes[$0 + 3]) // RGBA
        }
    }

    private static func quadGeometry(halfW: Float = 2.0, halfH: Float = 2.0) -> ([ProductionFramePipeline.Vertex], [UInt32]) {
        let n = SIMD3<Float>(0, 0, 1)
        let verts: [ProductionFramePipeline.Vertex] = [
            .init(position: SIMD3(-halfW, -halfH, 0), normal: n, uv: SIMD2(0, 0)),
            .init(position: SIMD3(halfW, -halfH, 0), normal: n, uv: SIMD2(1, 0)),
            .init(position: SIMD3(halfW, halfH, 0), normal: n, uv: SIMD2(1, 1)),
            .init(position: SIMD3(-halfW, halfH, 0), normal: n, uv: SIMD2(0, 1)),
        ]
        return (verts, [0, 1, 2, 0, 2, 3])
    }

    private static func render(
        pipeline: ProductionFramePipeline,
        camera: ProductionFramePipeline.CameraUniform,
        vertices: [ProductionFramePipeline.Vertex],
        indices: [UInt32],
        instances: [ProductionFramePipeline.Instance],
        bounds: [GPUCullPlan.InstanceBound],
        materials: [ProductionFramePipeline.Material],
        batchOffsets: [UInt32],
        batchCapacities: [UInt32],
        indirectArgs: [MTLDrawIndexedPrimitivesIndirectArguments],
        batches: [ProductionFramePipeline.BatchDraw],
        lights: [ProductionFramePipeline.LocalLight],
        clusterConfig: ClusteredLightGrid.Configuration,
        projectionScale: SIMD2<Float>,
        shadowMap: (any MTLTexture)? = nil,
        renderShadows: Bool = false,
        activeLODMask: UInt32 = .max
    ) throws -> [SIMD4<UInt8>] {
        let device = pipeline.device
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let w = pipeline.configuration.width
        let h = pipeline.configuration.height
        let outTex = Self.makeOutputTexture(device, width: w, height: h)

        let cullPlan = try XCTUnwrap(GPUCullPlan(
            instanceCount: instances.count, batchCount: indirectArgs.count, maximumBytes: 64 * 1_024 * 1_024))
        let frustum = GPUCullPlan.FrustumPlanes(viewProjection: camera.viewProjection)

        let lightBounds = lights.compactMap { l in
            ClusteredLightGrid.LightBounds(viewPosition: SIMD3(l.positionAndRange.x, l.positionAndRange.y, l.positionAndRange.z),
                                           radiusMeters: l.positionAndRange.w)
        }
        let grid = try XCTUnwrap(ClusteredLightGrid.build(
            configuration: clusterConfig, lights: lightBounds, projectionScale: projectionScale))
        let cParams = ProductionFramePipeline.ClusterGridParams(configuration: clusterConfig, width: w, height: h)

        let visibleBuf = device.makeBuffer(length: max(cullPlan.visibleIndexBufferBytes, 16), options: .storageModeShared)!
        let countsBuf = device.makeBuffer(length: max(cullPlan.batchCount * 4, 16), options: .storageModeShared)!

        XCTAssertTrue(pipeline.encodeFrame(
            command: command,
            camera: camera,
            frustum: frustum,
            cullPlan: cullPlan,
            vertexBuffer: Self.makeSharedBuffer(device, vertices),
            indexBuffer: Self.makeSharedBuffer(device, indices),
            instancesBuffer: Self.makeSharedBuffer(device, instances),
            materialsBuffer: Self.makeSharedBuffer(device, materials),
            boundsBuffer: Self.makeSharedBuffer(device, bounds),
            batchBaseOffsetsBuffer: Self.makeSharedBuffer(device, batchOffsets),
            batchCapacitiesBuffer: Self.makeSharedBuffer(device, batchCapacities),
            visibleIndicesBuffer: visibleBuf,
            batchCountsBuffer: countsBuf,
            indirectArgsBuffer: Self.makeSharedBuffer(device, indirectArgs),
            batches: batches,
            clusterParams: cParams,
            clusterRangesBuffer: Self.makeSharedBuffer(device, grid.ranges),
            clusterLightIndicesBuffer: Self.makeSharedBuffer(device, grid.lightIndices),
            localLightsBuffer: Self.makeSharedBuffer(device, lights),
            shadowMap: shadowMap,
            output: outTex,
            activeLODMask: activeLODMask,
            renderShadows: renderShadows
        ))
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        return Self.readBGRA(outTex)
    }

    func testClusteredLightingIlluminatesOver32LightsInSingleDraw() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(ProductionFramePipeline.Configuration(width: 128, height: 64, iblLUTSize: 32))
        let pipeline = try ProductionFramePipeline(device: device, configuration: config)
        let (verts, indices) = Self.quadGeometry(halfW: 6, halfH: 3)
        let view = Self.makeLookAt(eye: SIMD3(0, 0, 5), center: .zero, up: SIMD3(0, 1, 0))
        let proj = Self.makePerspective(fovYRadians: .pi / 3, aspect: 2, near: 0.1, far: 50)
        let camera = ProductionFramePipeline.CameraUniform(
            view: view, viewProjection: proj * view, eyeWorld: SIMD3(0, 0, 5),
            sunIntensity: 0, iblIntensity: 0)
        let materials: [ProductionFramePipeline.Material] = [.init(baseColor: SIMD3(0.8, 0.8, 0.8), metallic: 0, roughness: 0.8)]
        let instances: [ProductionFramePipeline.Instance] = [.init(model: matrix_identity_float4x4)]
        let bounds: [GPUCullPlan.InstanceBound] = [.init(center: .zero, radius: 7, batchIndex: 0)]
        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 16, clustersY: 8, clustersZ: 16, nearMeters: 0.1, farMeters: 50))
        let projScale = SIMD2(proj[0][0], proj[1][1])
        let indirect = [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)]

        // 32 dim red lights far left + 32 bright green lights (indices 32..63, past the old 32-light cap!) on right
        var lights32: [ProductionFramePipeline.LocalLight] = []
        for i in 0..<32 {
            let x = Float(-5.0 + Float(i) * 0.04)
            lights32.append(.init(viewPosition: SIMD3(x, 0, -4.0), rangeMeters: 2.5,
                                  linearColor: SIMD3(1, 0.1, 0.1), intensity: 0.4))
        }
        var lights64 = lights32
        for i in 0..<32 {
            let x = Float(1.5 + Float(i) * 0.08)
            lights64.append(.init(viewPosition: SIMD3(x, 0, -4.0), rangeMeters: 3.0,
                                  linearColor: SIMD3(0.1, 1.0, 0.2), intensity: 2.0))
        }

        let px32 = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                   instances: instances, bounds: bounds, materials: materials,
                                   batchOffsets: [0], batchCapacities: [1], indirectArgs: indirect,
                                   batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                   lights: lights32, clusterConfig: clusterCfg, projectionScale: projScale)
        let px64 = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                   instances: instances, bounds: bounds, materials: materials,
                                   batchOffsets: [0], batchCapacities: [1], indirectArgs: indirect,
                                   batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                   lights: lights64, clusterConfig: clusterCfg, projectionScale: projScale)

        let rightIdx = 32 * 128 + 96
        XCTAssertGreaterThan(Int(px64[rightIdx].y), Int(px32[rightIdx].y) + 80,
                             "Lights 32..63 must visibly illuminate the right half in one clustered draw")
    }

    func testGPUCullAndIndirectDrawHidesOffFrustumAndRespectsLODMask() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(ProductionFramePipeline.Configuration(width: 64, height: 64, iblLUTSize: 32))
        let pipeline = try ProductionFramePipeline(device: device, configuration: config)
        let (verts, indices) = Self.quadGeometry(halfW: 1, halfH: 1)
        let view = Self.makeLookAt(eye: SIMD3(0, 0, 5), center: .zero, up: SIMD3(0, 1, 0))
        let proj = Self.makePerspective(fovYRadians: .pi / 3, aspect: 1, near: 0.1, far: 50)
        let camera = ProductionFramePipeline.CameraUniform(
            view: view, viewProjection: proj * view, eyeWorld: SIMD3(0, 0, 5),
            sunIntensity: 0, iblIntensity: 0)
        let materials: [ProductionFramePipeline.Material] = [.init(baseColor: .one, emissive: SIMD3(2, 0.2, 0.2))]
        let offModel = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [40, 0, 0, 1]))
        let instances: [ProductionFramePipeline.Instance] = [
            .init(model: matrix_identity_float4x4), // visible, LOD 1
            .init(model: offModel)                  // off-frustum, LOD 1
        ]
        let bounds: [GPUCullPlan.InstanceBound] = [
            .init(center: .zero, radius: 1.5, batchIndex: 0, lodMask: 0b01),
            .init(center: SIMD3(40, 0, 0), radius: 1.5, batchIndex: 0, lodMask: 0b01)
        ]
        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 8, clustersY: 8, clustersZ: 8))
        let indirect = [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)]

        let visible = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                      instances: instances, bounds: bounds, materials: materials,
                                      batchOffsets: [0], batchCapacities: [2], indirectArgs: indirect,
                                      batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                      lights: [], clusterConfig: clusterCfg, projectionScale: SIMD2(proj[0][0], proj[1][1]),
                                      activeLODMask: 0b01)
        let culled = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                     instances: instances, bounds: bounds, materials: materials,
                                     batchOffsets: [0], batchCapacities: [2], indirectArgs: indirect,
                                     batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                     lights: [], clusterConfig: clusterCfg, projectionScale: SIMD2(proj[0][0], proj[1][1]),
                                     activeLODMask: 0b10)
        let center = 32 * 64 + 32
        XCTAssertGreaterThan(Int(visible[center].x), 150)
        XCTAssertLessThan(Int(culled[center].x), 40)
    }

    func testIBLBRDFLUTDrivesSmoothMetalFresnel() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(ProductionFramePipeline.Configuration(width: 64, height: 64, iblLUTSize: 64))
        let pipeline = try ProductionFramePipeline(device: device, configuration: config, iblSampleCount: 64)
        let (verts, indices) = Self.quadGeometry(halfW: 2, halfH: 2)
        let view = Self.makeLookAt(eye: SIMD3(0, 0, 4), center: .zero, up: SIMD3(0, 1, 0))
        let proj = Self.makePerspective(fovYRadians: .pi / 3, aspect: 1, near: 0.1, far: 50)
        let camera = ProductionFramePipeline.CameraUniform(
            view: view, viewProjection: proj * view, eyeWorld: SIMD3(0, 0, 4),
            sunIntensity: 0, skyZenith: SIMD3(1.5, 1.5, 1.8), skyHorizon: SIMD3(0.4, 0.4, 0.5), iblIntensity: 1.0)
        let metalMat: [ProductionFramePipeline.Material] = [.init(baseColor: SIMD3(0.95, 0.95, 0.95), metallic: 1.0, roughness: 0.05)]
        let matteMat: [ProductionFramePipeline.Material] = [.init(baseColor: SIMD3(0.05, 0.05, 0.05), metallic: 0.0, roughness: 0.95)]
        let instances: [ProductionFramePipeline.Instance] = [.init(model: matrix_identity_float4x4)]
        let bounds: [GPUCullPlan.InstanceBound] = [.init(center: .zero, radius: 3, batchIndex: 0)]
        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 4, clustersY: 4, clustersZ: 4))
        let indirect = [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)]

        let metalPx = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                      instances: instances, bounds: bounds, materials: metalMat,
                                      batchOffsets: [0], batchCapacities: [1], indirectArgs: indirect,
                                      batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                      lights: [], clusterConfig: clusterCfg, projectionScale: SIMD2(proj[0][0], proj[1][1]))
        let mattePx = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                      instances: instances, bounds: bounds, materials: matteMat,
                                      batchOffsets: [0], batchCapacities: [1], indirectArgs: indirect,
                                      batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                      lights: [], clusterConfig: clusterCfg, projectionScale: SIMD2(proj[0][0], proj[1][1]))
        let center = 32 * 64 + 32
        XCTAssertGreaterThan(Int(metalPx[center].x), Int(mattePx[center].x) + 40)
    }

    func testUInt32IndexedIndirectDrawBeyond65536Vertices() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(ProductionFramePipeline.Configuration(width: 64, height: 64, iblLUTSize: 32))
        let pipeline = try ProductionFramePipeline(device: device, configuration: config)

        // 70,000 vertices — strictly beyond UInt16 capacity (65,536).
        var verts = Array(repeating: ProductionFramePipeline.Vertex(position: .zero, normal: SIMD3(0, 0, 1)), count: 70_000)
        verts[69_997] = .init(position: SIMD3(-2, -2, 0), normal: SIMD3(0, 0, 1))
        verts[69_998] = .init(position: SIMD3(2, -2, 0), normal: SIMD3(0, 0, 1))
        verts[69_999] = .init(position: SIMD3(0, 2, 0), normal: SIMD3(0, 0, 1))
        let indices: [UInt32] = [69_997, 69_998, 69_999]

        let view = Self.makeLookAt(eye: SIMD3(0, 0, 4), center: .zero, up: SIMD3(0, 1, 0))
        let proj = Self.makePerspective(fovYRadians: .pi / 3, aspect: 1, near: 0.1, far: 50)
        let camera = ProductionFramePipeline.CameraUniform(
            view: view, viewProjection: proj * view, eyeWorld: SIMD3(0, 0, 4),
            sunIntensity: 0, iblIntensity: 0)
        let materials: [ProductionFramePipeline.Material] = [.init(baseColor: .one, emissive: SIMD3(0.2, 1.5, 2.0))]
        let instances: [ProductionFramePipeline.Instance] = [.init(model: matrix_identity_float4x4)]
        let bounds: [GPUCullPlan.InstanceBound] = [.init(center: .zero, radius: 3, batchIndex: 0)]
        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 4, clustersY: 4, clustersZ: 4))
        let indirect = [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 3, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)]

        let px = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                 instances: instances, bounds: bounds, materials: materials,
                                 batchOffsets: [0], batchCapacities: [1], indirectArgs: indirect,
                                 batches: [.init(batchBaseOffset: 0, batchIndex: 0, indexType: .uint32)],
                                 lights: [], clusterConfig: clusterCfg, projectionScale: SIMD2(proj[0][0], proj[1][1]))
        let center = 32 * 64 + 32
        XCTAssertGreaterThan(Int(px[center].z), 150, "Triangle referencing indices 69,997..69,999 must rasterize")
    }

    func testBloomAndAgXCreateSoftHaloAroundHDRHighlight() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(ProductionFramePipeline.Configuration(width: 64, height: 64, iblLUTSize: 32))
        let pipeline = try ProductionFramePipeline(device: device, configuration: config)
        let (verts, indices) = Self.quadGeometry(halfW: 0.25, halfH: 0.25)
        let view = Self.makeLookAt(eye: SIMD3(0, 0, 5), center: .zero, up: SIMD3(0, 1, 0))
        let proj = Self.makePerspective(fovYRadians: .pi / 3, aspect: 1, near: 0.1, far: 50)
        let camera = ProductionFramePipeline.CameraUniform(
            view: view, viewProjection: proj * view, eyeWorld: SIMD3(0, 0, 5),
            sunIntensity: 0, iblIntensity: 0)
        let materials: [ProductionFramePipeline.Material] = [.init(baseColor: .zero, emissive: SIMD3(12, 12, 12))]
        let instances: [ProductionFramePipeline.Instance] = [.init(model: matrix_identity_float4x4)]
        let bounds: [GPUCullPlan.InstanceBound] = [.init(center: .zero, radius: 1, batchIndex: 0)]
        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 4, clustersY: 4, clustersZ: 4))
        let indirect = [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)]

        let px = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                 instances: instances, bounds: bounds, materials: materials,
                                 batchOffsets: [0], batchCapacities: [1], indirectArgs: indirect,
                                 batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                 lights: [], clusterConfig: clusterCfg, projectionScale: SIMD2(proj[0][0], proj[1][1]))
        let center = 32 * 64 + 32
        let halo = 32 * 64 + 40 // 8 pixels away from center (outside the small quad, inside bloom blur radius)
        let corner = 2 * 64 + 2
        XCTAssertGreaterThan(Int(px[center].x), 200)
        XCTAssertGreaterThan(Int(px[halo].x), Int(px[corner].x) + 15,
                             "HDR emissive highlight must bloom into neighboring dark pixels")
    }

    func testDirectionalShadowPCFDarkensOccludedPixels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(ProductionFramePipeline.Configuration(width: 64, height: 64, shadowResolution: 512, iblLUTSize: 32))
        let pipeline = try ProductionFramePipeline(device: device, configuration: config)

        let (verts, indices) = Self.quadGeometry(halfW: 1, halfH: 1)
        let view = Self.makeLookAt(eye: SIMD3(0, 0, 6), center: .zero, up: SIMD3(0, 1, 0))
        let proj = Self.makePerspective(fovYRadians: .pi / 3, aspect: 1, near: 0.1, far: 50)
        let lightPos = SIMD3<Float>(4, 0, 5)
        let lightView = Self.makeLookAt(eye: lightPos, center: SIMD3(0, 0, -2), up: SIMD3(0, 1, 0))
        let lightProj = Self.makeOrtho(left: -5, right: 5, bottom: -5, top: 5, near: 0.1, far: 20)
        let lvp = lightProj * lightView

        let camera = ProductionFramePipeline.CameraUniform(
            view: view, viewProjection: proj * view, lightViewProjection: lvp,
            eyeWorld: SIMD3(0, 0, 6), shadowEnabled: true,
            sunDirection: simd_normalize(lightPos - SIMD3(0, 0, -2)), shadowBias: 0.005,
            sunColor: .one, sunIntensity: 4.0, iblIntensity: 0)

        let receiverModel = simd_float4x4(columns: ([4, 0, 0, 0], [0, 4, 0, 0], [0, 0, 1, 0], [0, 0, -2, 1]))
        // Caster sits off to the right-front (+1.5, 0, +0.5), casting its shadow left onto the receiver near (-0.8, 0, -2).
        let casterModel = simd_float4x4(columns: ([0.5, 0, 0, 0], [0, 1.5, 0, 0], [0, 0, 1, 0], [1.5, 0, 0.5, 1]))
        let materials: [ProductionFramePipeline.Material] = [.init(baseColor: SIMD3(0.8, 0.8, 0.8), metallic: 0, roughness: 0.8)]
        let instances: [ProductionFramePipeline.Instance] = [
            .init(model: receiverModel, materialIndex: 0),
            .init(model: casterModel, materialIndex: 0)
        ]
        let bounds: [GPUCullPlan.InstanceBound] = [
            .init(center: SIMD3(0, 0, -2), radius: 6, batchIndex: 0),
            .init(center: SIMD3(1.5, 0, 0.5), radius: 2, batchIndex: 0)
        ]
        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 4, clustersY: 4, clustersZ: 4))
        let indirect = [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)]

        let shadowDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 512, height: 512, mipmapped: false)
        shadowDesc.storageMode = .private
        shadowDesc.usage = [.renderTarget, .shaderRead]
        let shadowMap = try XCTUnwrap(device.makeTexture(descriptor: shadowDesc))

        let px = try Self.render(pipeline: pipeline, camera: camera, vertices: verts, indices: indices,
                                 instances: instances, bounds: bounds, materials: materials,
                                 batchOffsets: [0], batchCapacities: [2], indirectArgs: indirect,
                                 batches: [.init(batchBaseOffset: 0, batchIndex: 0)],
                                 lights: [], clusterConfig: clusterCfg, projectionScale: SIMD2(proj[0][0], proj[1][1]),
                                 shadowMap: shadowMap, renderShadows: true)
        // Find the darkest receiver pixel on the left half (shadowed) vs bright sunlit right-center pixel.
        let shadowBand = (12...36).map { Int(px[32 * 64 + $0].x) }.min() ?? 255
        let litSample = Int(px[12 * 64 + 32].x) // upper receiver row, well outside the caster's shadow
        XCTAssertGreaterThan(litSample, shadowBand + 80,
                             "Shadowed receiver region (\(shadowBand)) must be significantly darker than sunlit receiver (\(litSample))")
    }

    func testProductionPipelineRejectsOversizedBudget() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let tiny = try XCTUnwrap(ProductionFramePipeline.Configuration(
            width: 1280, height: 720, shadowResolution: 2_048, maximumLogicalBytes: 1_024))
        XCTAssertThrowsError(try ProductionFramePipeline(device: device, configuration: tiny))
    }

    func testSpatialAudioEngineProducesNonSilentManualRenderOutput() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AVAudioEngine()
        let env = AVAudioEnvironmentNode()
        let player = AVAudioPlayerNode()
        engine.attach(env)
        engine.attach(player)
        let mono = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        engine.connect(player, to: env, format: mono)
        engine.connect(env, to: engine.mainMixerNode, format: nil)
        env.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        player.position = AVAudio3DPoint(x: 2, y: 0, z: -1)
        player.renderingAlgorithm = .HRTFHQ

        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        try engine.start()
        defer { engine.stop() }

        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 512))
        pcm.frameLength = 512
        let samples = try XCTUnwrap(pcm.floatChannelData?[0])
        for i in 0..<512 {
            samples[i] = sinf(2 * Float.pi * 440 * Float(i) / 48_000) * 0.5
        }
        player.scheduleBuffer(pcm, at: nil, options: [], completionHandler: nil)
        player.play()

        let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512))
        let status = try engine.renderOffline(512, to: out)
        XCTAssertEqual(status, .success)
        let left = try XCTUnwrap(out.floatChannelData?[0])
        let right = try XCTUnwrap(out.floatChannelData?[1])
        let peakL = (0..<512).map { abs(left[$0]) }.max() ?? 0
        let peakR = (0..<512).map { abs(right[$0]) }.max() ?? 0
        XCTAssertGreaterThan(max(peakL, peakR), 0.01, "Spatial HRTF audio graph must emit non-silent PCM frames")
        // Verify stereo panning toward +X (right ear louder than left ear)
        XCTAssertGreaterThan(peakR, peakL * 1.05, "Source at +X must pan louder to the right channel")
    }
}
