@testable import AegisMetal
import Metal
import simd
import XCTest

final class IrisLightingTests: XCTestCase {
    private struct Integral {
        var energy = 0.0
        var moment = 0.0
        var focused = 0.0

        mutating func add(_ point: SIMD2<Double>, _ weight: Double) {
            guard simd_length_squared(point) <= 0.93*0.93 else { return }
            energy += weight
            moment += weight * point.x
            if (-0.65625 ... -0.46875).contains(point.x), abs(point.y) < 0.21875 {
                focused += weight
            }
        }
    }

    // Independently send parallel rays through the cap. Weight by projected
    // area and transmission. No inverse solve or Jacobian from the shader.
    private func forward(_ depth: Double, _ light: SIMD3<Double>) -> Integral {
        let step: Double = 2.5 / 384
        let eta = 1.0 / 1.376
        let f0 = pow((1-eta)/(1+eta),2)
        var result = Integral()
        for y in 0..<384 {
            for x in 0..<384 {
                let p = (SIMD2(Double(x),Double(y)) + 0.5)*step - 1.25
                let z = depth*(1 - simd_length_squared(p)/1.5625)
                if z <= 0 { continue }
                let gradient = SIMD3(p*(2*depth/1.5625),1)
                let projected = simd_dot(gradient,light)
                if projected <= 0 { continue }
                let normal = simd_normalize(gradient)
                let cosine = simd_dot(normal,light)
                let tangent = (normal*cosine - light)*eta
                let ray = tangent - normal*sqrt(1 - simd_length_squared(tangent))
                let hit = p - SIMD2(ray.x,ray.y)*(z/ray.z)
                let transmission = (1-f0)*(1 - pow(1-cosine,5))
                result.add(hit,step*step*projected*transmission)
            }
        }
        return result
    }

    func testRefractedKeyMatchesForwardFluxCentroidAndFarSide() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let shaders = try MetalShaderResources.Source.street.load()
            + "\n#define AEGIS_PORTRAIT_WITH_STREET 1\n" + MetalShaderResources.Source.portrait.load()
        let library = try device.makeLibrary(source: shaders + """

        kernel void measure_iris(device float *out [[buffer(0)]], constant float4 &key [[buffer(1)]],
                                 uint i [[thread_position_in_grid]]) {
            float2 p = (float2(i % 64, i / 64) + .5f) / 32.f - 1.f;
            out[i] = iris_irradiance(p,key.xyz,key.w);
        }
        """, options: nil)
        let measure = try XCTUnwrap(library.makeFunction(name: "measure_iris"))
        let pipeline = try device.makeComputePipelineState(function: measure)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let buffer = try XCTUnwrap(device.makeBuffer(length: 4096*4, options: .storageModeShared))
        for depth in [0.50,0.64] {
            for degrees in [0.0,30,55,70] {
                let angle = degrees * .pi / 180
                let light = SIMD3(sin(angle),0,cos(angle))
                let expected = forward(depth,light)
                var key = SIMD4(SIMD3<Float>(light),Float(depth))
                let command = try XCTUnwrap(queue.makeCommandBuffer())
                let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
                encoder.setComputePipelineState(pipeline)
                encoder.setBuffer(buffer, offset: 0, index: 0)
                encoder.setBytes(&key, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                encoder.dispatchThreads(.init(width: 4096, height: 1, depth: 1),
                                        threadsPerThreadgroup: .init(width: 64, height: 1, depth: 1))
                encoder.endEncoding()
                command.commit()
                command.waitUntilCompleted()
                guard command.status == .completed else { return XCTFail("Iris readback failed") }
                let samples = buffer.contents().assumingMemoryBound(to: Float.self)
                var actual = Integral()
                for i in 0..<4096 {
                    let value = Double(samples[i])
                    guard (0...3).contains(value) else { return XCTFail("Invalid incident flux") }
                    let p = (SIMD2(Double(i%64),Double(i/64)) + 0.5)/32 - 1
                    actual.add(p,value/1024)
                }
                XCTAssertEqual(actual.energy,expected.energy,accuracy: expected.energy*0.03)
                XCTAssertEqual(actual.moment/actual.energy,expected.moment/expected.energy,accuracy: 0.01)
                XCTAssertEqual(actual.focused,expected.focused,accuracy: 0.014)
            }
        }
    }
}
