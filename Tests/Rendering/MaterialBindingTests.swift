import AegisMetal
import Foundation
import Metal
import XCTest

/// Opt-in #160 comparison. Immutable swatches belong to a generation and
/// remain leased by submissions until completion. No production selector.
final class MaterialBindingTests: XCTestCase {
    private typealias Table = MaterialTextureBindings

    func testDirectAndIndexedMaterialRows() throws {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_MATERIAL_BINDING"] == "1" else {
            throw XCTSkip("Opt-in argument buffer comparison")
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        guard device.hasUnifiedMemory else { throw XCTSkip("Requires shared textures on unified memory") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            vertex float4 cover(uint i [[vertex_id]]) {
                return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1);
            }
            fragment float4 directColor(texture2d<float> t [[texture(0)]]) {
                return t.read(uint2(0));
            }
            struct Materials { array<texture2d<float>, 16> colors [[id(0)]]; };
            fragment float4 indexedColor(float4 pixel [[position]], constant Materials &m [[buffer(0)]]) {
                return m.colors[uint(pixel.x) / 8].read(uint2(0));
            }
            """, options: nil)
        func pipeline(_ fragment: any MTLFunction) throws -> any MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "cover")
            desc.fragmentFunction = fragment
            desc.colorAttachments[0].pixelFormat = .rgba8Unorm
            return try device.makeRenderPipelineState(descriptor: desc)
        }
        let direct = try pipeline(XCTUnwrap(library.makeFunction(name: "directColor")))
        let function = device.argumentBuffersSupport == .tier2 ? library.makeFunction(name: "indexedColor") : nil
        let indexed = try function.map { try pipeline($0) }

        func texture(_ color: SIMD4<UInt8>) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                width: 1, height: 1, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = .shaderRead
            let result = try XCTUnwrap(device.makeTexture(descriptor: desc))
            withUnsafeBytes(of: color) {
                result.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                               withBytes: $0.baseAddress!, bytesPerRow: 4)
            }
            return result
        }
        let colors = (0..<16).map { SIMD4<UInt8>(UInt8($0 * 13), UInt8(240 - $0), 73, 255) }
        var nextColors = colors
        nextColors[7] = [255, 0, 19, 255]
        let targets = try (0..<2).map { _ in
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                width: 128, height: 64, mipmapped: false)
            desc.usage = .renderTarget
            desc.storageMode = .shared
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        func check(_ slot: Int, _ palette: [SIMD4<UInt8>]) {
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: 128 * 64)
            pixels.withUnsafeMutableBytes {
                targets[slot].getBytes($0.baseAddress!, bytesPerRow: 512,
                                       from: MTLRegionMake2D(0, 0, 128, 64), mipmapLevel: 0)
            }
            let mismatch = pixels.indices.first { pixels[$0] != palette[($0 % 128) / 8] }
            XCTAssertNil(mismatch)
        }

        func submit(_ table: Table, slot: Int, gate: (any MTLSharedEvent)? = nil)
            throws -> any MTLCommandBuffer {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            if let gate { command.encodeWaitForEvent(gate, value: 1) }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = targets[slot]
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            if let indexed, table.bindIndexed(to: encoder) {
                encoder.setRenderPipelineState(indexed)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            } else {
                encoder.setRenderPipelineState(direct)
                for (i, texture) in table.textures.enumerated() {
                    encoder.setScissorRect(.init(x: i * 8, y: 0, width: 8, height: 64))
                    encoder.setFragmentTexture(texture, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
            }
            encoder.endEncoding()
            command.commit()
            return command
        }

        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { if gate.signaledValue == 0 { gate.signaledValue = 1 } }
        var resident: Table? = try XCTUnwrap(Table(colors.map { try texture($0) }, device: device, preferIndexed: indexed != nil))
        weak var retired = resident
        var leases = [try XCTUnwrap(resident)]
        let first = try submit(leases[0], slot: 0, gate: gate)
        var textures = leases[0].textures
        XCTAssertNil(Table(Array(textures.prefix(15)), device: device, preferIndexed: indexed != nil))
        XCTAssertNil(Table(textures + [textures[0]], device: device, preferIndexed: indexed != nil))
        textures[7] = try texture(nextColors[7])
        for i in textures.indices { XCTAssertEqual(textures[i] === leases[0].textures[i], i != 7) }
        let replacement = try XCTUnwrap(Table(textures, device: device, preferIndexed: indexed != nil))
        resident = replacement
        leases.append(replacement)
        let second = try submit(replacement, slot: 1)
        XCTAssertNotNil(retired)
        XCTAssertNotEqual(first.status, .completed)
        XCTAssertNotEqual(second.status, .completed)
        let bytes = (targets + textures + [leases[0].textures[7]]).reduce(0) { $0 + $1.allocatedSize }
        let argumentBytes = leases.reduce(0) { $0 + $1.argumentBytes }
        XCTAssertLessThanOrEqual(bytes + argumentBytes, 4 * 1024 * 1024)
        gate.signaledValue = 1
        for command in [first, second] {
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
        }
        check(0, colors)
        check(1, nextColors)
        leases.removeAll()
        XCTAssertNil(retired)
        let baseline = try XCTUnwrap(Table(textures, device: device))
        XCTAssertFalse(baseline.isIndexed)
        let recovery = try submit(baseline, slot: 0)
        recovery.waitUntilCompleted()
        XCTAssertEqual(recovery.status, .completed)
        check(0, nextColors)
        guard device.argumentBuffersSupport == .tier2 else { throw XCTSkip("Direct fallback only") }
        XCTAssertTrue(replacement.isIndexed)
        print("Binding retained bytes direct resources \(bytes), two argument buffers \(argumentBytes)")
        var cpu = [[Double](), [Double]()], gpu = cpu
        for pass in -6..<30 {
            for slot in pass.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                let start = DispatchTime.now().uptimeNanoseconds
                let command = try submit(slot == 0 ? baseline : replacement, slot: slot)
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                if pass >= 0 {
                    cpu[slot].append(elapsed)
                    gpu[slot].append((command.gpuEndTime - command.gpuStartTime) * 1000)
                }
            }
        }
        for slot in 0...1 {
            check(slot, nextColors)
            XCTAssertTrue(gpu[slot].allSatisfy { $0 > 0 })
            let cpuTail = cpu[slot].sorted()[28], gpuTail = gpu[slot].sorted()[28]
            XCTAssertLessThan(cpuTail, 33.34)
            XCTAssertLessThan(gpuTail, 33.34)
            print("Binding \(slot == 0 ? "direct" : "indexed") p95 ms CPU \(cpuTail) GPU \(gpuTail)")
        }
    }
}
