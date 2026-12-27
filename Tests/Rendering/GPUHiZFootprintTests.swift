import Metal
import simd
import XCTest
@testable import AegisMetal

final class GPUHiZFootprintTests: XCTestCase {
    private typealias Bound = GPUCullPlan.InstanceBound
    private typealias Draw = MTLDrawIndexedPrimitivesIndirectArguments

    /// One full-capacity batch. Read the complete ID set, including a positive
    /// rejection control. A count alone cannot detect exchanged survivors.
    private struct Fixture {
        let queue: any MTLCommandQueue
        let pass: GPUCullPass
        let pyramid: HiZOcclusionPass
        let depth: any MTLTexture
        enum Library { case current, legacy, wrongDepthFunction }
        let library: Library

        init(_ w: Int, _ h: Int, library: Library = .current) throws {
            self.library = library
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
            queue = try XCTUnwrap(device.makeCommandQueue())
            let options = MTLCompileOptions()
            options.fastMathEnabled = false
            var source = try MetalShaderResources.Source.cullInstances.load()
            switch library {
            case .current: break
            case .legacy:
                // Deliberate no-ops. Accidentally using the legacy culler
                // would leave every batch empty, including the visible ID.
                source = source.replacingOccurrences(of: "aegis_cull_instances", with: "unused_cull")
                source += """

                kernel void aegis_cull_instances(uint id [[thread_position_in_grid]]) {}
                kernel void aegis_cull_instances_hiz(uint id [[thread_position_in_grid]]) {}
                """
            case .wrongDepthFunction:
                source = source.replacingOccurrences(of: "aegis_cull_instances_hiz_v2", with: "unused_depth")
                source += """

                vertex float4 aegis_cull_instances_hiz_v2(uint id [[vertex_id]]) { return float4(0); }
                """
            }
            pass = try GPUCullPass(device: device, library: device.makeLibrary(source: source, options: options))
            pyramid = try HiZOcclusionPass(device: device, width: w, height: h)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .depth32Float, width: w, height: h, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            depth = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }

        func survivors(_ pixels: [Float], _ bounds: [Bound],
                       matrix: simd_float4x4 = matrix_identity_float4x4,
                       lastLevel: Int? = nil, checkDenial: Bool = false) throws -> [Int] {
            let device = queue.device
            func buffer<T>(_ array: [T]) throws -> any MTLBuffer {
                try array.withUnsafeBytes { raw in
                    try XCTUnwrap(device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared))
                }
            }
            let w = depth.width, h = depth.height, count = bounds.count
            let plan = try XCTUnwrap(GPUCullPlan(instanceCount: count, batchCount: 1, maximumBytes: 1 << 20))
            precondition(pixels.count == w * h)
            pixels.withUnsafeBytes { raw in
                depth.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                              withBytes: raw.baseAddress!, bytesPerRow: w * MemoryLayout<Float>.stride)
            }
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let visible = try buffer([UInt32](repeating: .max, count: count))
            let counters = try buffer([UInt32.max])
            let indirect = try buffer([Draw(indexCount: 6, instanceCount: .max, indexStart: 0,
                                            baseVertex: 0, baseInstance: 0)])
            let input = try buffer(bounds), offsets = try buffer([UInt32(0)])
            let capacities = try buffer([UInt32(count)])
            func encode(_ view: simd_float4x4, _ level: Int, _ width: Int? = nil, _ height: Int? = nil) -> Bool {
                pass.encodeHiZ(command: command, plan: plan, frustum: .init(viewProjection: matrix),
                    hiz: .init(viewProjection: view, viewportWidth: width ?? w, viewportHeight: height ?? h, maxMipLevel: level),
                    hiZPyramid: pyramid.pyramidTexture, boundsBuffer: input,
                    batchBaseOffsetsBuffer: offsets, batchCapacitiesBuffer: capacities,
                    visibleIndicesBuffer: visible, batchCountsBuffer: counters, indirectArgsBuffer: indirect,
                    activeLODMask: 1)
            }
            if checkDenial {
                var invalid = matrix
                invalid[0][0] = .nan
                XCTAssertFalse(encode(invalid, 0))
                XCTAssertFalse(encode(matrix, pyramid.mipLevels))
                XCTAssertFalse(encode(matrix, -1))
                XCTAssertFalse(encode(matrix, 0, 0, h))
                XCTAssertFalse(encode(matrix, 0, w, 0))
                XCTAssertThrowsError(try HiZOcclusionPass(device: device, width: w, height: h,
                                                          maximumBytes: pyramid.logicalTextureBytes - 1))
            }
            XCTAssertTrue(pyramid.encode(depthSource: depth, command: command))
            let encoded = encode(matrix, lastLevel ?? (pyramid.mipLevels - 1))
            XCTAssertEqual(encoded, library == .current)
            if !encoded {
                XCTAssertTrue(pass.encode(command: command, plan: plan, frustum: .init(viewProjection: matrix),
                    boundsBuffer: input, batchBaseOffsetsBuffer: offsets, batchCapacitiesBuffer: capacities,
                    visibleIndicesBuffer: visible, batchCountsBuffer: counters, indirectArgsBuffer: indirect,
                    activeLODMask: 1))
            }
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let draw = indirect.contents().load(as: Draw.self)
            XCTAssertEqual(draw.indexCount, 6)
            XCTAssertEqual(draw.instanceCount, counters.contents().load(as: UInt32.self))
            XCTAssertLessThanOrEqual(draw.instanceCount, UInt32(count))
            let ids = visible.contents().assumingMemoryBound(to: UInt32.self)
            return (0..<min(count, Int(draw.instanceCount))).map { Int(ids[$0]) }.sorted()
        }
    }

    func testUnavailableDepthKernelsKeepCurrentFrustum() throws {
        let view = simd_float4x4(columns: (
            [0.3, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [16_777_224, 0, 0, 1]))
        let bounds = [-55_924_080, -55_928_176].map {
            Bound(center: [Float($0), 0, 0.8], radius: 0.25, batchIndex: 0)
        }
        for library in [Fixture.Library.legacy, .wrongDepthFunction] {
            let f = try Fixture(16, 16, library: library)
            XCTAssertEqual(try f.survivors([Float](repeating: 0.1, count: 256), bounds, matrix: view), [0])
        }
    }

    func testPyramidMustNotAliasResetOrOutputBuffers() throws {
        let f = try Fixture(1, 1)
        let device = f.queue.device
        let plan = try XCTUnwrap(GPUCullPlan(instanceCount: 1, batchCount: 1, maximumBytes: 4096))
        let stride = max(device.minimumLinearTextureAlignment(for: .r32Float), 256)
        func make() throws -> any MTLBuffer {
            try XCTUnwrap(device.makeBuffer(length: stride, options: .storageModeShared))
        }
        let indices = try make(), counts = try make(), draws = try make()
        let input = try make(), offsets = try make(), capacities = try make()
        input.contents().storeBytes(of: Bound(center: [0, 0, 0.8], radius: 0.1, batchIndex: 0), as: Bound.self)
        offsets.contents().storeBytes(of: UInt32(0), as: UInt32.self)
        capacities.contents().storeBytes(of: UInt32(1), as: UInt32.self)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float,
            width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let view = matrix_identity_float4x4
        func admit(_ source: any MTLTexture) throws -> Bool {
            let command = try XCTUnwrap(f.queue.makeCommandBuffer())
            // Only probe admission. Never submit an aliased command.
            return f.pass.encodeHiZ(command: command, plan: plan, frustum: .init(viewProjection: view),
                hiz: .init(viewProjection: view, viewportWidth: 1, viewportHeight: 1, maxMipLevel: 0),
                hiZPyramid: source, boundsBuffer: input, batchBaseOffsetsBuffer: offsets,
                batchCapacitiesBuffer: capacities, visibleIndicesBuffer: indices, batchCountsBuffer: counts,
                indirectArgsBuffer: draws)
        }
        for output in [counts, indices, draws] {
            let alias = try XCTUnwrap(output.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: stride))
            XCTAssertFalse(try admit(alias))
            XCTAssertFalse(try admit(XCTUnwrap(alias.makeTextureView(pixelFormat: .r32Float))))
        }
        let standalone = try make()
        XCTAssertTrue(try admit(XCTUnwrap(standalone.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: stride))))
    }

    func testSinglePixelHoleAtOddTrailingCorner() throws {
        let f = try Fixture(35, 29)
        let sphere = Bound(center: [0.9, -0.88, 0.8], radius: 0.12, batchIndex: 0)
        let witness = SIMD2<Float>(2 * 34.5 / 35 - 1, 1 - 2 * 28.5 / 29)
        XCTAssertLessThan(simd_distance(witness, [0.9, -0.88]), 0.12)
        var depth = [Float](repeating: 0.1, count: 35 * 29)
        depth[depth.count - 1] = 1
        XCTAssertEqual(try f.survivors(depth, [sphere]), [0])
        depth[depth.count - 1] = 0.1
        XCTAssertEqual(try f.survivors(depth, [sphere]), [])
    }

    func testMalformedParametersCannotAliasOnePixelOrLevelZero() throws {
        let f = try Fixture(1, 1)
        let bound = Bound(center: [0, 0, 0.8], radius: 0.1, batchIndex: 0)
        XCTAssertEqual(try f.survivors([0.1], [bound], checkDenial: true), [])
        XCTAssertEqual(try f.survivors([1], [bound]), [0])
    }

    func testPartialCoverageAndStrictNearestDepth() throws {
        let f = try Fixture(16, 16)
        // Pixel (8.5, 7.5) lies under the object but across a mip-cell
        // boundary from (7.5, 7.5). The nearest depth is approximately 0.64375.
        let a = Bound(center: [-0.0625, 0.0625, 0.8], radius: 0.15625, batchIndex: 0)
        let samples = [a,
            Bound(center: [-0.72, 0, 0.9], radius: 0.02, batchIndex: 0),
            Bound(center: [0, 0, 0.03], radius: 0.1, batchIndex: 0),
            Bound(center: [0, 0, 0.1], radius: 0.05, batchIndex: 0, lodMask: 2),
            Bound(center: [2, 0, 0.1], radius: 0.05, batchIndex: 0)]
        func wall(_ z: Float) -> [Float] { [Float](repeating: z, count: 256) }
        let seam: [Float] = (0..<256).map { $0 % 16 < 8 ? 0.2 : 1 }
        XCTAssertEqual(try f.survivors(seam, samples, checkDenial: true), [0, 2])
        XCTAssertEqual(try f.survivors(wall(0.7), samples), [0, 2])
        XCTAssertEqual(try f.survivors(wall(0.64375), samples), [0, 2])
        XCTAssertEqual(try f.survivors(wall(0.2), samples), [2])
        XCTAssertEqual(try f.survivors(seam, samples, lastLevel: 0), [0, 2])
        for z: Float in [1, .nan, .infinity, -0.1] {
            var opening = wall(0.2)
            opening[7 * 16 + 8] = z
            XCTAssertEqual(try f.survivors(opening, samples), [0, 2])
        }
        XCTAssertEqual(try f.survivors(wall(0.2), samples), [2])
    }

    func testCancelledPlaneDistanceNearFrustumEdge() throws {
        var view = matrix_identity_float4x4
        view[0].x = 0.3
        view[3].x = 16_777_224
        let x: Float = -55_924_080
        let clip = Double(view[0].x) * Double(x) + Double(view[3].x)
        XCTAssertTrue((-1...1).contains(clip))
        let planes = GPUCullPlan.FrustumPlanes(viewProjection: view)
        XCTAssertTrue(planes.intersectsSphere(center: [x, 0, 0.5], radius: 0.25))
        let f = try Fixture(16, 16)
        let bounds = [x, x - 4096].map { Bound(center: [$0, 0, 0.5], radius: 0.25, batchIndex: 0) }
        XCTAssertEqual(try f.survivors([Float](repeating: 1, count: 256), bounds, matrix: view), [0])
    }

    func testFarPlaneUsesUncombinedProjectionScale() throws {
        // The clip calculation rounds Z to W. Subtracting row 2 from row 3
        // first and normalizing moves the effective far plane by over a metre.
        let q: Float = 1_000 / (0.01 - 1_000)
        let view = simd_float4x4(columns: (
            [16, 0, 0, 0], [0, 16, 0, 0], [0, 0, q, -1], [0, 0, q * 0.01, 0]))
        let center = SIMD3<Float>(0, 0, -999.5)
        let clip = view * SIMD4(center, 1)
        XCTAssertEqual(clip.z, clip.w)
        let planes = GPUCullPlan.FrustumPlanes(viewProjection: view)
        XCTAssertTrue(planes.intersectsSphere(center: center, radius: 0.7))
        XCTAssertFalse(planes.intersectsSphere(center: [0, 0, -4096], radius: 0.7))
        let f = try Fixture(16, 16)
        let bounds = [Bound(center: center, radius: 0.7, batchIndex: 0),
                      Bound(center: [0, 0, -4096], radius: 0.7, batchIndex: 0)]
        XCTAssertEqual(try f.survivors([Float](repeating: 1, count: 256), bounds, matrix: view), [0])
    }

    func testPixelWitnessesAcrossOddBordersAndRotatedPerspectives() throws {
        let projection = simd_float4x4(columns: (
            [0.81, 0, 0, 0], [0, 1.31, 0, 0], [0.28, -0.19, -1.01, -1], [0, 0, -0.101, 0]))
        let rotation = simd_float4x4(simd_quatf(angle: 1.47, axis: simd_normalize(SIMD3(2, 3, -1))))
        var total = 0
        for (w, h) in [(35, 29), (1, 63), (66, 1)] {
            let f = try Fixture(w, h)
            for matrix in [matrix_identity_float4x4, projection, projection * rotation] {
                // Unproject one clear pixel center at a time into a sphere
                // containing that point. This witness needs no mip calculation.
                let inverse = matrix.inverse
                func point(_ u: Float, _ v: Float) -> SIMD3<Float> {
                    let clip = SIMD4<Float>(2 * u / Float(w) - 1, 1 - 2 * v / Float(h), 0.82, 1)
                    let p = inverse * clip
                    return SIMD3(p.x, p.y, p.z) / p.w
                }
                var depths = [Float](repeating: 0.1, count: w * h)
                var spheres = [Bound]()
                for y in 0..<h {
                    for x in 0..<w where (x + 2 * y) % 3 == 0 || x == w - 1 || y == h - 1 {
                        depths[y * w + x] = 1
                        let u = Float(x) + 0.5, v = Float(y) + 0.5
                        let p = point(u, v)
                        let dx: Float = w == 1 ? 0 : x % 2 == 0 ? 0.71 : -0.73
                        let dy: Float = h == 1 ? 0 : y % 2 == 0 ? -0.64 : 0.63
                        let c = point(u + dx, v + dy)
                        let r = simd_distance(p, c) * 1.05
                        XCTAssertGreaterThan(r, 0)
                        spheres.append(Bound(center: c, radius: r, batchIndex: 0))
                    }
                }
                let indices = try f.survivors(depths, spheres, matrix: matrix)
                XCTAssertEqual(indices.count, spheres.count, "\(w) by \(h)")
                XCTAssertTrue(indices.elementsEqual(0..<spheres.count))
                total += indices.count
                let hidden = Bound(center: point(Float(w) * 0.5, Float(h) * 0.5), radius: 0.02, batchIndex: 0)
                XCTAssertEqual(try f.survivors([Float](repeating: 0.1, count: w * h), [hidden], matrix: matrix), [])
            }
        }
        XCTAssertGreaterThan(total, 1_000)
    }
}
