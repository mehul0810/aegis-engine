import AegisMetal
import Metal
import XCTest

final class InteriorResponseTests: XCTestCase {
    func testInteriorReferenceAndInvalidInputs() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let library = try SurfaceShaderLibrary.makeLibrary(device: device, source: """
        kernel void evaluate(device float4 *p [[buffer(0)]]) {
            float3 y = float3(0,1,0);
            p[0] = float4(aegis::tile_relief(.15,.3,.001,.002,.003),1);
            p[1] = float4(aegis::tile_relief(0,.3,.001,.002,.003),1);
            p[2] = float4(aegis::patch_return(y,y,-y,1,1,.6,1),1);
            p[3] = float4(aegis::patch_return(y,-y,-y,1,1,.6,1),1);
            p[4] = float4(aegis::sphere_shadow(2*y,.1,y,.3),aegis::sphere_shadow(y,.1,2*y,.3),
                          aegis::sphere_shadow(y,.1,float3(NAN),.3),1);
            p[5] = float4(aegis::sheet_radiance(1,0,1,.01,1,1.5),1);
            p[6] = float4(aegis::sheet_radiance(1,0,1,.01,0,1.5),1);
            p[7] = float4(aegis::sheet_radiance(1,0,1,.01,1,NAN),1);
            p[8] = float4(aegis::sheet_radiance(1,0,1,.01,0,1),1);
        }
        """)
        let state = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name:"evaluate")))
        let output = try XCTUnwrap(device.makeBuffer(length: 144, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
        encoder.setComputePipelineState(state)
        encoder.setBuffer(output, offset: 0, index: 0)
        let one = MTLSize(width: 1, height: 1, depth: 1)
        encoder.dispatchThreads(one, threadsPerThreadgroup: one)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let p = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: 9)
        for (i, x) in [Float(1), 0, 0.3, 0, 1, 0.04, 1, 0, 0].enumerated() {
            XCTAssertEqual(p[i].x, x, accuracy: 0.0001)
        }
        XCTAssertEqual(p[4].y, 0)
        XCTAssertEqual(p[4].z, 0)
    }
}
