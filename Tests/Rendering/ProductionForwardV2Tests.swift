import AegisCore
@testable import AegisMetal
import Metal
import simd
import XCTest

final class ProductionForwardV2Tests: XCTestCase {
    private static func makePerspective(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let f = 1 / tan(fovY * 0.5), q = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(f / aspect, 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, q, -1), SIMD4(0, 0, q * near, 0)
        ))
    }

    private static func makeLookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(center - eye)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        return simd_float4x4(columns: (
            SIMD4(s.x, u.x, -f.x, 0), SIMD4(s.y, u.y, -f.y, 0), SIMD4(s.z, u.z, -f.z, 0),
            SIMD4(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)
        ))
    }

    private static func buf<T>(_ device: any MTLDevice, _ array: [T]) -> any MTLBuffer {
        if array.isEmpty { return device.makeBuffer(length: 16, options: .storageModeShared)! }
        return array.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)!
        }
    }

    private static func makeArrayTex(_ device: any MTLDevice, format: MTLPixelFormat, slices: [[UInt8]]) -> any MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray; d.pixelFormat = format
        d.width = 2; d.height = 2; d.arrayLength = slices.count
        d.usage = .shaderRead; d.storageMode = .shared
        let t = device.makeTexture(descriptor: d)!
        for (i, px) in slices.enumerated() {
            px.withUnsafeBytes {
                t.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, slice: i,
                          withBytes: $0.baseAddress!, bytesPerRow: 8, bytesPerImage: 16)
            }
        }
        return t
    }

    func testTangentSpaceBuilderHandlesValidAndDegenerateUVs() throws {
        let positions: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)]
        let normals: [SIMD3<Float>] = [SIMD3(0, 0, 1), SIMD3(0, 0, 1), SIMD3(0, 0, 1)]
        let uvs: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 1)]
        let tangents = try XCTUnwrap(TangentSpaceBuilder.generate(
            positions: positions, normals: normals, uvs: uvs, indices: [0, 1, 2]))
        XCTAssertEqual(tangents.count, 3)
        for t in tangents {
            XCTAssertEqual(simd_length(SIMD3(t.x, t.y, t.z)), 1.0, accuracy: 0.001)
            XCTAssertTrue(abs(t.w) == 1.0)
        }
        // Degenerate UVs still produce finite orthonormal tangents.
        let deg = try XCTUnwrap(TangentSpaceBuilder.generate(
            positions: positions, normals: normals, uvs: [.zero, .zero, .zero], indices: [0, 1, 2]))
        XCTAssertTrue(deg.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
    }

    func testV2TextureArraysMRTVelocityAndProbeGI() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let w = 64, h = 64
        let pass = try ProductionForwardV2Pass(device: device, width: w, height: h, iblLUTSize: 32, iblSampleCount: 16)

        // Build green albedo array slice 0, flat normal slice 0, ORM slice 0 (AO=1, rough=0.8, metal=0).
        let greenTex = Self.makeArrayTex(device, format: .rgba8Unorm_srgb, slices: [
            (0..<4).flatMap { _ in [UInt8(20), 230, 30, 255] }
        ])
        let normTex = Self.makeArrayTex(device, format: .rgba8Unorm, slices: [
            (0..<4).flatMap { _ in [UInt8(128), 128, 255, 255] }
        ])
        let ormTex = Self.makeArrayTex(device, format: .rgba8Unorm, slices: [
            (0..<4).flatMap { _ in [UInt8(255), 204, 0, 255] }
        ])

        let verts: [ProductionForwardV2Pass.Vertex] = [
            .init(position: SIMD3(-2, -2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(0, 0)),
            .init(position: SIMD3(2, -2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(1, 0)),
            .init(position: SIMD3(2, 2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(1, 1)),
            .init(position: SIMD3(-2, 2, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(0, 1)),
        ]
        let indices: [UInt32] = [0, 1, 2, 0, 2, 3]
        let prevModel = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [0.5, 0, 0, 1]))
        let instances = [ProductionForwardV2Pass.Instance(model: matrix_identity_float4x4, previousModel: prevModel)]
        let materials = [ProductionForwardV2Pass.Material(
            baseColor: .one, metallic: 1, roughness: 1, ao: 1,
            albedoSlice: 0, normalSlice: 0, ormSlice: 0)]
        let bounds = [GPUCullPlan.InstanceBound(center: .zero, radius: 3, batchIndex: 0)]
        let probeGrid = try XCTUnwrap(IrradianceProbeGrid(
            origin: SIMD3(-4, -4, -4), spacing: SIMD3(8, 8, 8), countX: 2, countY: 2, countZ: 2,
            fill: .constantAmbient(SIMD3(1.5, 1.5, 1.5))))
        let probeBuf = try XCTUnwrap(ProductionForwardV2Pass.makeProbeBuffer(device: device, grid: probeGrid))
        let probeUniform = ProductionForwardV2Pass.ProbeGridUniform(grid: probeGrid)

        let view = Self.makeLookAt(eye: SIMD3(0, 0, 4), center: .zero, up: SIMD3(0, 1, 0))
        let proj = Self.makePerspective(fovY: .pi / 3, aspect: 1, near: 0.1, far: 50)
        let camera = ProductionForwardV2Pass.Camera(
            view: view, viewProjection: proj * view, eyeWorld: SIMD3(0, 0, 4),
            viewportWidth: w, viewportHeight: h, probeGIEnabled: true, sunIntensity: 0, iblIntensity: 1.0)

        let clusterCfg = try XCTUnwrap(ClusteredLightGrid.Configuration(clustersX: 4, clustersY: 4, clustersZ: 4))
        let grid = try XCTUnwrap(ClusteredLightGrid.build(configuration: clusterCfg, lights: [], projectionScale: SIMD2(proj[0][0], proj[1][1])))
        let cParams = ProductionFramePipeline.ClusterGridParams(configuration: clusterCfg, width: w, height: h)
        let cullPlan = try XCTUnwrap(GPUCullPlan(instanceCount: 1, batchCount: 1, maximumBytes: 65_536))

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
        outDesc.usage = [.renderTarget, .shaderRead]; outDesc.storageMode = .shared
        let outTex = try XCTUnwrap(device.makeTexture(descriptor: outDesc))
        let velReadback = try XCTUnwrap(device.makeBuffer(length: w * h * 4, options: .storageModeShared))

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(pass.encodeFrame(
            command: cmd, camera: camera, frustum: .init(viewProjection: proj * view),
            cullPlan: cullPlan, vertexBuffer: Self.buf(device, verts), indexBuffer: Self.buf(device, indices),
            instancesBuffer: Self.buf(device, instances), materialsBuffer: Self.buf(device, materials),
            boundsBuffer: Self.buf(device, bounds), batchBaseOffsetsBuffer: Self.buf(device, [UInt32(0)]),
            batchCapacitiesBuffer: Self.buf(device, [UInt32(1)]),
            visibleIndicesBuffer: device.makeBuffer(length: 16, options: .storageModeShared)!,
            batchCountsBuffer: device.makeBuffer(length: 16, options: .storageModeShared)!,
            indirectArgsBuffer: Self.buf(device, [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)]),
            batches: [.init(batchBaseOffset: 0, batchIndex: 0)], probeGrid: probeUniform,
            probeSHBuffer: probeBuf, clusterParams: cParams, clusterRangesBuffer: Self.buf(device, grid.ranges),
            clusterLightIndicesBuffer: Self.buf(device, grid.lightIndices),
            localLightsBuffer: device.makeBuffer(length: 64, options: .storageModeShared)!,
            albedoArray: greenTex, normalArray: normTex, ormArray: ormTex, output: outTex))

        let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
        blit.copy(from: pass.velocityTexture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: velReadback, destinationOffset: 0, destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
        blit.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes {
            outTex.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        let centerIdx = (32 * w + 32) * 4 // BGRA
        XCTAssertGreaterThan(Int(rgba[centerIdx + 1]), Int(rgba[centerIdx + 2]) + 80,
                             "Green albedo texture array + probe GI must tint center pixel green")

        let velPtr = velReadback.contents().bindMemory(to: Float16.self, capacity: w * h * 2)
        let centerVX = Float(velPtr[(32 * w + 32) * 2])
        XCTAssertGreaterThan(centerVX, 1.0, "Object shifted +0.5m in previous frame must produce positive screen-space X velocity")
    }

    func testHiZOcclusionCullsInstanceStrictlyBehindOccluder() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal device unavailable") }
        let shaderURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Shaders/Compute/CullInstances.metal")
        let cullLib = try device.makeLibrary(source: try String(contentsOf: shaderURL, encoding: .utf8), options: nil)
        let cullPass = try GPUCullPass(device: device, library: cullLib)
        let hizPass = try HiZOcclusionPass(device: device, width: 16, height: 16)

        // Fill depth with a solid close wall at depth 0.2 across the entire viewport.
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 16, height: 16, mipmapped: false)
        depthDesc.usage = .shaderRead; depthDesc.storageMode = .shared
        let depthTex = try XCTUnwrap(device.makeTexture(descriptor: depthDesc))
        [Float](repeating: 0.2, count: 16 * 16).withUnsafeBytes {
            depthTex.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0,
                             withBytes: $0.baseAddress!, bytesPerRow: 16 * 4)
        }

        let proj = Self.makePerspective(fovY: .pi / 3, aspect: 1, near: 0.1, far: 50)
        let view = matrix_identity_float4x4
        let vp = proj * view
        let plan = try XCTUnwrap(GPUCullPlan(instanceCount: 2, batchCount: 1, maximumBytes: 65_536))
        // Instance 0 is very close (depth < 0.2), instance 1 is far behind wall (depth > 0.2).
        let bounds: [GPUCullPlan.InstanceBound] = [
            .init(center: SIMD3(0, 0, -0.11), radius: 0.01, batchIndex: 0),
            .init(center: SIMD3(0, 0, -20.0), radius: 0.5, batchIndex: 0)
        ]
        let indirectBuf = Self.buf(device, [MTLDrawIndexedPrimitivesIndirectArguments(indexCount: 6, instanceCount: 0, indexStart: 0, baseVertex: 0, baseInstance: 0)])

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(hizPass.encode(depthSource: depthTex, command: cmd))
        XCTAssertTrue(cullPass.encodeHiZ(
            command: cmd, plan: plan, frustum: .init(viewProjection: vp),
            hiz: .init(viewProjection: vp, viewportWidth: 16, viewportHeight: 16, maxMipLevel: hizPass.mipLevels - 1),
            hiZPyramid: hizPass.pyramidTexture, boundsBuffer: Self.buf(device, bounds),
            batchBaseOffsetsBuffer: Self.buf(device, [UInt32(0)]),
            batchCapacitiesBuffer: Self.buf(device, [UInt32(2)]),
            visibleIndicesBuffer: device.makeBuffer(length: 16, options: .storageModeShared)!,
            batchCountsBuffer: device.makeBuffer(length: 16, options: .storageModeShared)!,
            indirectArgsBuffer: indirectBuf))
        cmd.commit(); cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)

        let surviving = indirectBuf.contents().bindMemory(to: MTLDrawIndexedPrimitivesIndirectArguments.self, capacity: 1)[0].instanceCount
        XCTAssertEqual(surviving, 1, "Hi-Z occlusion culling must drop the far instance behind the 0.2 depth wall")
    }

    func testProductionMetalLibraryLoaderVerifiesAndLoads() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        guard let path = ProcessInfo.processInfo.environment["AEGIS_TEST_PRODUCTION_METALLIB"] else {
            throw XCTSkip("Use Scripts/verify-macos.py --phase tests to build the production library")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let pass = try ProductionForwardV2Pass(device: device, width: 32, height: 32, precompiledDirectory: directory)
        guard pass.usedPrecompiledLibrary else { return XCTFail("Expected this build's Metal library") }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("ProductionPipeline.json")
        let valid = try MetalShaderResources.readOwnedRegularFile(directory.appendingPathComponent(url.lastPathComponent),
            maximumBytes: ProductionMetalLibraryLoader.maximumManifestBytes, missingReason: .manifestMissing)
        let library = scratch.appendingPathComponent("ProductionPipeline.metallib")
        let bytes = try MetalShaderResources.readOwnedRegularFile(directory.appendingPathComponent(library.lastPathComponent),
            maximumBytes: ProductionMetalLibraryLoader.maximumLibraryBytes, missingReason: .libraryMissing)
        try bytes.write(to: library)
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        for target in ["unrelated", "air64-apple-ios14.0", "air64-apple-macos14..0",
                       "air64-apple-macos14.0-beta", "air64-apple-macos999.0"] {
            var wrongTarget = manifest
            wrongTarget["target"] = target
            try JSONSerialization.data(withJSONObject: wrongTarget).write(to: url)
            XCTAssertThrowsError(try ProductionMetalLibraryLoader.loadVerified(device: device, directory: scratch))
        }
        var sources = try XCTUnwrap(manifest["sourcesSHA256"] as? [String: String])
        sources["Shaders/Compute/CullInstances.metal"] = String(repeating: "a", count: 64)
        manifest["sourcesSHA256"] = sources
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
        XCTAssertThrowsError(try ProductionMetalLibraryLoader.loadVerified(device: device, directory: scratch))
        let fallback = try ProductionForwardV2Pass(device: device, width: 32, height: 32,
                                                    precompiledDirectory: scratch)
        XCTAssertFalse(fallback.usedPrecompiledLibrary)
        try Data(repeating: 0, count: ProductionMetalLibraryLoader.maximumManifestBytes + 1).write(to: url)
        XCTAssertThrowsError(try ProductionMetalLibraryLoader.loadVerified(device: device, directory: scratch)) {
            guard case ProductionMetalLibraryLoader.LoadError.sizeExceeded = $0 else {
                return XCTFail("Expected manifest size rejection")
            }
        }
        try valid.write(to: url)
        var damaged = bytes
        damaged[0] ^= 1
        try damaged.write(to: library)
        XCTAssertThrowsError(try ProductionMetalLibraryLoader.loadVerified(device: device, directory: scratch))
        try FileManager.default.removeItem(at: library)
        try FileManager.default.createSymbolicLink(at: library,
            withDestinationURL: directory.appendingPathComponent("ProductionPipeline.metallib"))
        XCTAssertThrowsError(try ProductionMetalLibraryLoader.loadVerified(device: device, directory: scratch))
        try FileManager.default.removeItem(at: library)
        try bytes.write(to: library)
        let restored = try ProductionMetalLibraryLoader.loadVerified(device: device, directory: scratch)
        XCTAssertTrue(restored.library.functionNames.contains("aegis_cull_instances_hiz_v2"))
    }
}
