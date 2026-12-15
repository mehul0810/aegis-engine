import AegisAssets
import AegisCore
import AegisMetal
import Metal
import XCTest
import simd

final class CutoutPassTests: XCTestCase {
    func testGrilleAgainstDepthAndOpaqueControls() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory else { throw XCTSkip("Metal unavailable") }
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AlphaMaskV1/grille.gltf")
        let pack = try GLTFStaticMeshCompiler.compileMask(Data(contentsOf: path))
        let decoded = try StaticMaskPack.decode(pack)
        let mesh = decoded.mesh
        func pass(_ mesh: SceneMesh, _ cutoff: Double = 0) throws -> StaticCutoutPass {
            try StaticCutoutPass(device: device, mesh: mesh, cutoff: cutoff, factor: decoded.factor)
        }
        XCTAssertThrowsError(try pass(mesh, .nan))
        let cutout = try pass(mesh, decoded.cutoff)
        let opaque = try pass(mesh)
        func solid(_ color: SIMD3<Float>) throws -> StaticCutoutPass {
            let base = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [255, 255, 255, 255]))
            return try pass(XCTUnwrap(SceneMesh(vertices: mesh.vertices, indices: mesh.indices,
                linearColor: color, baseColor: base)))
        }
        let back = try solid([0,0,1]), front = try solid([1,0,0])
        let queue = try XCTUnwrap(device.makeCommandQueue())
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let layout = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 64, height: 64,
                                                                  mipmapped: false)
            layout.storageMode = .private
            layout.usage = .renderTarget
            return try XCTUnwrap(device.makeTexture(descriptor: layout))
        }
        let color = try target(.rgba8Unorm_srgb), depth = try target(.depth32Float)
        let result = try XCTUnwrap(device.makeBuffer(length: 64 * 64 * 4, options: .storageModeShared))
        XCTAssertLessThan(color.allocatedSize + depth.allocatedSize + result.allocatedSize, 4 << 20)
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = color
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.depthAttachment.texture = depth
        descriptor.depthAttachment.loadAction = .clear
        descriptor.depthAttachment.clearDepth = 1
        func transform(_ scale: Float, _ z: Float) -> simd_float4x4 {
            var matrix = simd_float4x4(diagonal: [scale,scale,1,1])
            matrix.columns.3.z = z
            return matrix
        }
        func draw(_ pass: StaticCutoutPass, _ size: Int, occluder: Bool = false,
                  capture: Bool = true) throws -> Double {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: descriptor))
            if occluder { XCTAssertTrue(front.encode(encoder, clipFromMesh: transform(0.5, 0.1))) }
            XCTAssertTrue(pass.encode(encoder, clipFromMesh: transform(Float(size) / 64, 0.4)))
            // Draw last so that the background leaks through every missing depth write.
            XCTAssertTrue(back.encode(encoder, clipFromMesh: transform(1, 0.8)))
            encoder.endEncoding()
            if capture {
                let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
                blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                          sourceSize: MTLSize(width: 64, height: 64, depth: 1),
                          to: result, destinationOffset: 0, destinationBytesPerRow: 256,
                          destinationBytesPerImage: 16384)
                blit.endEncoding()
            }
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return (command.gpuEndTime - command.gpuStartTime) * 1000
        }
        func pixels() -> [UInt32] {
            Array(UnsafeBufferPointer(start: result.contents().assumingMemoryBound(to: UInt32.self), count: 4096))
        }
        let blue: UInt32 = 0xffff0000
        for size in [64, 2] {
            _ = try draw(opaque, size)
            let reference = pixels()
            XCTAssertEqual(reference.filter { $0 != blue }.count, size * size)
            _ = try draw(cutout, size)
            let image = pixels()
            XCTAssertEqual(image.filter { $0 != blue }.count, size * size / 2)
            if size == 64 {
                let expected = reference.enumerated().map { ($0.offset % 64 / 16).isMultiple(of: 2) ? $0.element : blue }
                XCTAssertTrue(image == expected)
                _ = try draw(cutout, size, occluder: true)
                let covered = pixels()
                for i in image.indices where (16..<48).contains(i % 64) && (16..<48).contains(i / 64) {
                    XCTAssertEqual(covered[i], 0xff0000ff)
                }
            }
            if ProcessInfo.processInfo.environment["AEGIS_MEASURE_CUTOUT"] == "1" {
                for (label, variant) in [("opaque", opaque), ("mask", cutout)] {
                    for _ in 0..<5 { _ = try draw(variant, size, capture: false) }
                    let times = try (0..<30).map { _ in try draw(variant, size, capture: false) }
                    let p95 = times.sorted()[28]
                    XCTAssertGreaterThan(p95, 0)
                    XCTAssertLessThan(p95, 33.34)
                    print("Grille \(size) \(label) GPU p95 ms \(p95)")
                }
            }
        }
    }
}
