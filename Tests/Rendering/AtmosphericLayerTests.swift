import AegisMetal
import Metal
import XCTest

final class AtmosphericLayerTests: XCTestCase {
    func testCloudOrderForwardScatteringAndWaterPath() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let library = try SurfaceShaderLibrary.makeLibrary(device: device, source: """
        kernel void evaluateLayers(device float4 *p [[buffer(0)]]) {
            float d=log(2.f);
            p[0]=float4(aegis::cloud_weights(float3(d),1,1),aegis::aerosol_phase(1,.5));
            p[1]=float4(aegis::cloud_weights(float3(d,0,0),.5,0),aegis::aerosol_phase(-1,.5));
            p[2]=float4(aegis::cloud_weights(float3(0),.3,1),aegis::aerosol_phase(.5,0));
            p[3]=float4(aegis::cloud_weights(float3(0,-1,0),1,1),aegis::aerosol_phase(1,1));
            p[4]=float4(aegis::water_transmission(1,1,float3(d,2*d,0)),0);
            p[5]=float4(aegis::water_transmission(sqrt(7.f)*.25f,0,float3(d,2*d,0)),0);
            p[6]=float4(aegis::water_transmission(0,0,float3(1)),0);
            p[7]=float4(aegis::water_transmission(1,1,float3(NAN)),0);
            p[8]=float4(aegis::cloud_weights(float3(d,2*d,0),1,.25),0);
            p[9]=float4(aegis::cloud_weights(float3(2*d,d,0),1,.25),0);
        }
        """)
        // Each d halves transmission at normal incidence. A grazing path
        // through sqrt(7)/4 m is 1 m at an air-to-water index ratio of 3/4.
        // Rows 8 and 9 exchange two densities at equal total optical depth.
        let expected: [SIMD4<Float>] = [
            [0.125,0.875,0.26516504,6], [0.25,0.75,0,0.22222222],
            [1,0,0,1], [1,0,0,28], [0.5,0.25,1,0], [0.5,0.25,1,0],
            [1,1,1,0], [1,1,1,0], [0.125,0.875,0.02392578125,0], [0.125,0.875,0.0341796875,0]
        ]
        let function = try XCTUnwrap(library.makeFunction(name: "evaluateLayers"))
        let state = try device.makeComputePipelineState(function: function)
        let buffer = try XCTUnwrap(device.makeBuffer(
            length: expected.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
        encoder.setComputePipelineState(state)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        let one = MTLSize(width: 1, height: 1, depth: 1)
        encoder.dispatchThreads(one, threadsPerThreadgroup: one)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let result = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: expected.count)
        for (i, value) in expected.enumerated() {
            for lane in 0..<4 {
                XCTAssertEqual(result[i][lane], value[lane], accuracy: 0.0001, "case \(i), lane \(lane)")
            }
        }
    }
}
