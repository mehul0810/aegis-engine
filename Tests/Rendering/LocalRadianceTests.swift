import AegisMetal
import Metal
import XCTest

final class LocalRadianceTests: XCTestCase {
    func testMovingContactProbeTransitionMirrorAndExposure() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let library = try SurfaceShaderLibrary.makeLibrary(device: device, source: """
        kernel void localResponse(device float4 *p [[buffer(0)]]) {
            float3 a=float3(-1,0,0), b=float3(1,0,0), r=float3(0);
            p[0]=float4(aegis::ground_contact(r,a,b,.1,1),aegis::ground_contact(b,b,b,.1,1),
                        aegis::ground_contact(float3(0,-.5,0),a,b,.1,1),aegis::ground_contact(a,b,b,.1,1));
            p[1]=float4(aegis::probe_pair(float3(.5),r,b,.5,.5),aegis::camera_stops(4,1.f/64,200,10));
            p[2]=float4(aegis::planar_weight(.5,0,.1,.1),aegis::planar_weight(1.1,0,.1,.1),
                        aegis::planar_weight(.5,.2,.1,.1),aegis::planar_weight(.5,0,.1,.8));
            p[3]=float4(aegis::probe_pair(r,b,b,.7,0),aegis::camera_stops(0,1,100,12));
        }
        """)
        let expected: [SIMD4<Float>] = [[1,1,0.5,0], [0.5,0.25,0.25,1], [1,0,0,0], .zero]
        let function = try XCTUnwrap(library.makeFunction(name: "localResponse"))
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
