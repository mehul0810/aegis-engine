import AegisMetal
import Metal
import XCTest

final class MarketWeatherResponseTests: XCTestCase {
    func testClippedMistDrainageAndFoliageLoading() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let library = try SurfaceShaderLibrary.makeLibrary(device: device, source: """
        kernel void evaluateWeather(device float4 *p [[buffer(0)]]) {
            float3 x=float3(1,0,0), y=float3(0,1,0);
            p[0]=float4(aegis::mist_opacity(-2*x,2*x,1,.75),
                        aegis::mist_opacity(2*x,-2*x,1,.75),
                        aegis::mist_opacity(-2*x,0,1,.75),
                        aegis::mist_opacity(-2*x+.6*y,2*x+.6*y,1,.75));
            p[1]=float4(aegis::mist_opacity(-2*x,-1.1*x,1,.75),
                        aegis::mist_opacity(-2*x+y,2*x+y,1,.75),
                        aegis::mist_opacity(x,x,1,.75),
                        aegis::mist_opacity(-x,x,NAN,.75));
            p[2]=float4(aegis::drained_film(1,.2,.5,.25,.01,0),
                        aegis::drained_film(1,.2,.5,.25,.01,1));
            p[3]=float4(aegis::drained_film(1,0,1,0,.01,0),
                        aegis::drained_film(1,0,0,0,.01,NAN));
            p[4]=float4(aegis::wet_branch(float2(.3,-.6),.5,1,.2),0);
            p[5]=float4(aegis::wet_branch(float2(.3,-.6),0,1,.2),0);
            p[6]=float4(aegis::wet_branch(float2(.3,-.6),1,0,.2),0);
        }
        """)
        // A central chord integrates to 4R/3. Off-axis extinction scales
        // with the cube of the half-chord (0.8 R at impact parameter 0.6 R).
        let expected: [SIMD4<Float>] = [
            [0.63212056,0.63212056,0.39346934,0.40070421], .zero,
            [0.375,1,0.1875,0], .zero, [0.2,-0.05,-0.4,0], .zero, [0.3,0,-0.6,0]
        ]
        let function = try XCTUnwrap(library.makeFunction(name: "evaluateWeather"))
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
