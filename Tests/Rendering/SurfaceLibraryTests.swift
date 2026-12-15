import AegisMetal
import Foundation
import Metal
import XCTest

final class SurfaceLibraryTests: XCTestCase {
    func testFiniteStripMatchesDiffuseIntegralAndRejectsInvalidGeometry() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let library = try SurfaceShaderLibrary.makeLibrary(device: gpu, source: """
        kernel void stripProbe(device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            float3 n = float3(0,1,0);
            float3 center = n * (i == 1 ? 2.f : 1.f);
            float3 axis = float3(i == 3 ? 0.f : (i == 2 ? -.5f : .5f),0,0);
            float3 facing = i == 4 ? n : -n;
            float radius = i == 5 ? 0.f : .04f;
            if (i == 6) center.x = NAN;
            if (i == 7) center.x = 1.f;
            if (i >= 10 && i <= 20) {
                center = float3(float(i-10)*.05f,.10f,0);
                radius = .01f;
            }
            if (i >= 21) axis.x = i == 21 ? .00045f : .00055f;
            float3 base = (i == 8 || i == 9) ? float3(0) : float3(1);
            float f0 = i == 8 ? .04f : (i == 9 ? .08f : 0.f);
            out[i] = float4(aegis::strip_direct(base,0,1,f0,n,n,center,axis,facing,radius),1);
        }
        """)
        let function = try XCTUnwrap(library.makeFunction(name: "stripProbe"))
        let pipeline = try gpu.makeComputePipelineState(function: function)
        let buffer = try XCTUnwrap(gpu.makeBuffer(length: 23 * 16, options: .storageModeShared))
        let queue = try XCTUnwrap(gpu.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.dispatchThreads(.init(width: 23, height: 1, depth: 1),
                                threadsPerThreadgroup: .init(width: 23, height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let samples = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        // Independent midpoint integration of a one metre Lambertian line.
        for index in 0...1 {
            let h = Double(index + 1)
            var sum = 0.0
            for i in 0..<4096 {
                let x = (Double(i) + 0.5) / 4096 - 0.5
                let squared = h*h + x*x
                sum += h*h / (squared * (squared + 0.04*0.04))
            }
            let expected = Float(sum / (4096 * Double.pi))
            XCTAssertEqual(samples[index].x, expected, accuracy: expected * 0.003)
        }
        // A nearby receiver must not resolve the quadrature nodes as lamps.
        for index in 10...20 {
            let offset = Double(index-10) * 0.05
            var sum = 0.0
            for i in 0..<4096 {
                let x = (Double(i) + 0.5) / 4096 - 0.5 + offset
                let squared = 0.01 + x*x
                sum += 0.01 / (squared * (squared + 0.0001))
            }
            let expected = Float(sum / (4096 * Double.pi))
            XCTAssertEqual(samples[index].x, expected, accuracy: expected * 0.01, "offset \(offset)")
        }
        // Angular widths just below and above the spatial fallback threshold.
        let pointLimit = 1 / (Float.pi * 1.0016)
        for index in 21...22 {
            XCTAssertEqual(samples[index].x, pointLimit, accuracy: pointLimit * 0.003)
        }
        XCTAssertEqual(samples[0].x, samples[2].x, accuracy: 1e-6)
        for i in 3...6 { XCTAssertEqual(samples[i], SIMD4<Float>(0, 0, 0, 1)) }
        XCTAssertGreaterThan(samples[7].x, 0)
        XCTAssertLessThan(samples[7].x, samples[0].x)
        XCTAssertGreaterThan(samples[8].x, 0)
        XCTAssertEqual(samples[9].x, samples[8].x * 2, accuracy: 1e-6)
    }

    func testMaterialsUnderTwoLightDirections() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        for invalid in ["", "x\0y", String(repeating: "x", count: 262_145)] {
            XCTAssertThrowsError(try SurfaceShaderLibrary.makeLibrary(device: gpu, source: invalid))
        }
        let shader = """
        kernel void evaluate(device float4 *result [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            float3 n = float3(0,0,1), v = n;
            float3 l = normalize(i == 0 ? float3(.27,0,1) : float3(.06,.05,1));
            float3 key = i == 0 ? float3(1,.7,.43) : float3(.52,.72,1);
            auto concrete = aegis::surface(float3(.23),0,.78);
            auto asphalt = aegis::surface(float3(.042),0,.66,.93);
            auto metal = aegis::surface(float3(.58,.31,.09),1,.32,0,.8);
            float3 x = float3(1,0,0), y = float3(0,1,0);
            float wet = aegis::direct(asphalt,n,v,l).r;
            float dry = aegis::direct(concrete,n,v,l).r;
            float f = aegis::glass_fresnel(dot(n,l));
            float3 along = aegis::direct(metal,n,v,l,x);
            float3 across = aegis::direct(metal,n,v,l,y);
            float3 front=float3(0,0,1), back=float3(0,0,-1);
            result[6+i] = float4(
                aegis::aperture(front,back,float2(i==0?1:0),.1),
                aegis::aperture(front+float3(4,0,0),back,float2(1),.1),
                aegis::reflected_panel(front,i==0?back:front,float2(.4),.1),
                aegis::planar_film(float3(.1),float3(1),.02f,float(i)).x);
            float bad = i == 0 ? NAN : INFINITY;
            auto invalid = aegis::surface(float3(.4),0,bad);
            result[8+i] = float4(invalid.base, invalid.roughness);
            result[10+i] = aegis::pane(float3(1),1,bad) + float4(aegis::direct(metal,n,v,float3(bad)),0);
            result[14+i] = float4(aegis::aperture(front,back,float2(1),bad),
                aegis::reflected_panel(front,back,float2(1),bad),
                aegis::planar_film(float3(.25),float3(bad),.02,1).x,
                aegis::planar_film(float3(.25),float3(1),.02,bad).x);
            result[12+i] = aegis::pane(float3(1,.5,0), 1, float(i));
            result[i*3] = float4(dry, wet, f, aegis::glass_fresnel(.10));
            result[i*3+1] = float4(along*key, across.r*key.r);
            result[i*3+2] = float4(aegis::direct(concrete,n,v,-l),
                length(aegis::direct(metal,n,v,l,n) - aegis::material_direct(n,v,l,metal.base,1,.32)));
        }
        """
        let lib = try SurfaceShaderLibrary.makeLibrary(device: gpu, source: shader)
        let pipeline = try gpu.makeComputePipelineState(function: XCTUnwrap(lib.makeFunction(name: "evaluate")))
        let buffer = try XCTUnwrap(gpu.makeBuffer(length: 16 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared))
        let cmd = try XCTUnwrap(gpu.makeCommandQueue()?.makeCommandBuffer())
        let e = try XCTUnwrap(cmd.makeComputeCommandEncoder())
        e.setComputePipelineState(pipeline)
        e.setBuffer(buffer, offset: 0, index: 0)
        e.dispatchThreads(MTLSize(width: 2, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 2, height: 1, depth: 1))
        e.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)
        let results = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        for i in [0,3] {
            let scalar = results[i], brushed = results[i+1]
            print("dry, wet, pane, grazing", scalar, "conductor RGB and rotated red", brushed)
            for j in 0..<4 {
                XCTAssertTrue(scalar[j].isFinite && scalar[j] > 0)
                XCTAssertTrue(brushed[j].isFinite && brushed[j] > 0)
            }
            XCTAssertGreaterThan(abs(scalar.x - scalar.y), 0.001)
            XCTAssertEqual(scalar.z, 0.04, accuracy: 0.001)
            XCTAssertGreaterThan(scalar.w, 0.6)
            XCTAssertGreaterThan(abs(brushed.x - brushed.w), 0.001)
            XCTAssertEqual(results[i+2], .zero)
        }
        for i in 0...1 {
            XCTAssertEqual(results[14+i], SIMD4<Float>(0,0,0.25,0.25))
            XCTAssertEqual(results[8+i], SIMD4<Float>(0,0,0,1))
            XCTAssertEqual(results[10+i], .zero)
            XCTAssertEqual(results[12+i].x, 1.0/13, accuracy: 1e-6)
            XCTAssertEqual(results[12+i].y, 0.5/13, accuracy: 1e-6)
            XCTAssertEqual(results[12+i].w, i == 0 ? 1.0/13 : 1, accuracy: 1e-6)
        }
        XCTAssertGreaterThan(results[4].x, results[1].x)
        XCTAssertEqual(results[6], SIMD4<Float>(1,0,1,0.1))
        XCTAssertEqual(results[7].x,0)
        XCTAssertEqual(results[7].y,0)
        XCTAssertEqual(results[7].z,0)
        XCTAssertGreaterThan(results[7].w,0.9)
    }

    func testMatchedSRGBAndExtendedLinearResponses() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(gpu.makeCommandQueue())
        for x: Float in [0, .nan, .infinity, 0.9, 8.01] {
            XCTAssertNil(ToneMapPass.DisplayTarget(extendedLinearHeadroom: x))
        }
        for value: Float? in [nil, .nan, .infinity, 0.5, 1] {
            XCTAssertEqual(ToneMapPass.DisplayTarget.select(availableHeadroom: value).format, .bgra8Unorm_srgb)
        }
        XCTAssertEqual(ToneMapPass.DisplayTarget.select(availableHeadroom: 9).headroom, 8)
        XCTAssertEqual(ToneMapPass.DisplayTarget.select(availableHeadroom: 2).format, .rgba16Float)
        let fractional = try XCTUnwrap(ToneMapPass.DisplayTarget(extendedLinearHeadroom: 2.0015))
        XCTAssertLessThanOrEqual(fractional.headroom, 2.0015)
        XCTAssertGreaterThan(Float(Float16(fractional.headroom).nextUp), 2.0015)
        let samples: [Float16] = [0, 0.01, 0.18, 0.60, 1, 2, 4, 16, 65504, -.infinity, .nan]
        let color = SIMD4<Float16>(6,1,0.25,1)
        let count = samples.count + 1
        let region = MTLRegionMake2D(0, 0, count, 1)
        func texture(_ format: MTLPixelFormat) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: count,
                                                             height: 1, mipmapped: false)
            d.storageMode = .shared
            d.usage = [.shaderRead, .renderTarget]
            return try XCTUnwrap(gpu.makeTexture(descriptor: d))
        }
        let input = try texture(.rgba16Float)
        let sdr = try texture(.bgra8Unorm_srgb)
        let edr = try texture(.rgba16Float)
        (samples.map { SIMD4<Float16>(repeating:$0) } + [color]).withUnsafeBytes {
            input.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: $0.count)
        }
        for headroom: Float in [1, 4] {
            let target: ToneMapPass.DisplayTarget = headroom == 1 ? .sRGB :
                try XCTUnwrap(ToneMapPass.DisplayTarget(extendedLinearHeadroom: headroom))
            let pass = try ToneMapPass(device: gpu, display: target, exposure: XCTUnwrap(.init(stops: 0)))
            for stops: Float in [-1,0,1] {
                let cmd = try XCTUnwrap(queue.makeCommandBuffer())
                let output = headroom == 1 ? sdr : edr
                XCTAssertFalse(pass.encode(source: input, output: input, command: cmd))
                XCTAssertFalse(pass.encode(source: input, output: headroom == 1 ? edr : sdr, command: cmd))
                XCTAssertTrue(pass.encode(source: input, output: output, command: cmd,
                                          exposureOverride: try XCTUnwrap(.init(stops: stops))))
                cmd.commit()
                cmd.waitUntilCompleted()
                XCTAssertEqual(cmd.status, .completed)
                var data = Data(count: count * (headroom == 1 ? 4 : 8))
                data.withUnsafeMutableBytes {
                    output.getBytes($0.baseAddress!, bytesPerRow: $0.count, from: region, mipmapLevel: 0)
                }
                // A warm, emissive patch tests compression, chroma and BGRA ordering.
                let h = Double(headroom), peak = 6.0 * exp2(Double(stops))
                let mapped = h - 0.16*h*h/(peak-0.2*h)
                let preserve = 1.0/(1.0+0.12*(peak-mapped)/h)
                for (c,ratio) in [1.0,1.0/6,0.25/6].enumerated() {
                    let expectedColor = mapped * ((1-preserve)+ratio*preserve)
                    if headroom == 1 {
                        let code = 1.055*pow(expectedColor,1/2.4)-0.055
                        XCTAssertEqual(Double(data[4*samples.count+2-c]),code*255,accuracy:2)
                    } else {
                        let offset = 8*samples.count+2*c
                        let value = data.withUnsafeBytes { Float($0.loadUnaligned(fromByteOffset: offset, as: Float16.self)) }
                        XCTAssertEqual(value, Float(expectedColor), accuracy:0.001)
                    }
                }
                var previous: Float = -1
                for (i,sample) in samples.enumerated() {
                    let x = sample.isFinite ? Double(sample)*exp2(Double(stops)) : 0
                    let knee = 0.6 * Double(headroom), span = 0.4 * Double(headroom)
                    let above = max(x-knee,0)
                    let expected = min(knee,x) + above * span / (span + above)
                    if headroom == 1 {
                        let code = expected <= 0.0031308 ? expected*12.92 : 1.055*pow(expected,1/2.4)-0.055
                        XCTAssertEqual(Double(data[i*4]), code*255, accuracy: 2)
                    } else {
                        let actual = data.withUnsafeBytes { Float($0.loadUnaligned(fromByteOffset: i*8, as: Float16.self)) }
                        XCTAssertEqual(actual, Float(expected), accuracy: 0.001)
                        XCTAssertLessThanOrEqual(actual,headroom)
                        if sample.isFinite {
                            XCTAssertGreaterThan(actual,previous)
                            previous = actual
                        }
                    }
                }
            }
        }
    }

    func testAliasedPlacementTargetsRefusedThenRecover() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width:4, height:4, mipmapped:false)
        d.storageMode = .private
        d.usage = [.renderTarget,.shaderRead]
        let hd = MTLHeapDescriptor()
        hd.type = .placement
        hd.storageMode = .private
        hd.size = gpu.heapTextureSizeAndAlign(descriptor:d).size
        guard let heap = gpu.makeHeap(descriptor: hd),
              let src = heap.makeTexture(descriptor:d, offset:0),
              let dst = heap.makeTexture(descriptor:d, offset:0) else { throw XCTSkip("Placement unavailable") }
        let pass = try ToneMapPass(device:gpu,display:.select(availableHeadroom:4),exposure:XCTUnwrap(.init(stops:0)))
        let cmd = try XCTUnwrap(gpu.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertFalse(pass.encode(source:src,output:dst,command:cmd))
        let input = try XCTUnwrap(gpu.makeTexture(descriptor:d))
        let output = try XCTUnwrap(gpu.makeTexture(descriptor:d))
        let clear = MTLRenderPassDescriptor()
        clear.colorAttachments[0].texture = input
        clear.colorAttachments[0].loadAction = .clear
        clear.colorAttachments[0].storeAction = .store
        try XCTUnwrap(cmd.makeRenderCommandEncoder(descriptor:clear)).endEncoding()
        XCTAssertTrue(pass.encode(source:input,output:output,command:cmd))
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status,.completed)
    }
}
