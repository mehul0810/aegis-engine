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
            float3 x=float3(1,0,0), z=float3(0,0,1);
            p[9] = float4(aegis::planar_normal(y,x,-z,float3(0,.6,.8)),1);
            p[10] = float4(aegis::planar_normal(-x,z,y,float3(.6,0,.8)),1);
            p[11] = float4(aegis::planar_normal(y,y,z,x),1);
            p[12] = aegis::interior_exit(x,2*y,0,1);
            p[13] = aegis::interior_exit(.5,-x-y-z,0,1);
            p[14] = aegis::interior_exit(.5,0,0,1);
            p[15] = aegis::interior_exit(-x,y,0,1);
            p[16] = aegis::interior_exit(.5,float3(NAN),0,1);
            p[17] = aegis::interior_exit(.5,x+2*y,0,1);
            p[18] = float4(aegis::arc_wrap(float2(0,M_PI_F*.05),.1,M_PI_F),1);
            p[19] = float4(aegis::arc_wrap(float2(0,M_PI_F*.05+.1),.1,M_PI_F*.5),1);
            p[20] = float4(aegis::arc_wrap(float2(.1,.2),NAN,1),1);
            p[21] = float4(aegis::thin_wrap(0,1),1);
            p[22] = float4(aegis::patch_incident(y,y,2,1,.5),1);
            p[23] = float4(aegis::patch_incident(-y,y,2,1,1),1);
            p[24] = aegis::stationary_pair(float4(1),float4(1.1));
            p[25] = aegis::stationary_pair(float4(1),float4(.05));
            p[26] = aegis::stationary_pair(float4(1),float4(NAN));
            float3 l=float3(-.6,.8,0), r=float3(.6,.8,0);
            p[27] = float4(aegis::edge_bulge(x,l,r,.004),1);
            p[28] = float4(aegis::edge_bulge(-x,r,l,.004),1);
            p[29] = float4(aegis::edge_bulge(x,l,r,0),1);
            p[30] = float4(aegis::edge_bulge(x,y,-y,.004),1);
            p[32] = float4(aegis::iris_weights(0,.4,0),1);
            p[33] = float4(aegis::iris_weights(.92,.4,0),1);
            p[34] = float4(aegis::iris_weights(.62,.4,0),1);
            p[35] = float4(aegis::iris_weights(1,.4,.1),1);
            p[36] = float4(aegis::iris_weights(.5,NAN,0),1);
            p[37] = float4(aegis::fiber_lobes(.045,.4).x,aegis::fiber_lobes(-.21,.4).y,aegis::fiber_lobes(.10,0).x,aegis::fiber_lobes(-.10,0).x);
            p[38] = float4(aegis::fiber_lobes(NAN,.5),aegis::fiber_lobes(3,.4));
            p[31] = float4(aegis::edge_bulge(x,y,float3(NAN),.004),1);
            float3x3 frame=aegis::landmark_basis(z,z+2*y,z+y-3*x);
            p[39]=float4(frame*float3(1,2,3),1);
            p[40]=float4(aegis::landmark_basis(x,x,y)[0],1);
            p[41]=float4(aegis::landmark_basis(x,2*x,3*x)[1],1);
            p[42]=float4(aegis::landmark_basis(x,float3(NAN),y)[2],1);
        }
        """)
        let state = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name:"evaluate")))
        let output = try XCTUnwrap(device.makeBuffer(length: 43 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared))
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
        let p = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: 43)
        for (i, x) in [Float(1), 0, 0.3, 0, 1, 0.04, 1, 0, 0].enumerated() {
            XCTAssertEqual(p[i].x, x, accuracy: 0.0001)
        }
        XCTAssertEqual(p[4].y, 0)
        XCTAssertEqual(p[4].z, 0)
        let expected: [SIMD4<Float>] = [
            [0,0.8,-0.6,1], [-0.8,0,0.6,1], [0,1,0,1], [1,1,0,1],
            [0,0,0,1], .zero, .zero, .zero, [0.75,1,0.5,1],
            [-0.1,0.1,.pi/2,1], [-0.2,0.1,.pi/2,1], [0.1,0.2,0,1],
            [0.342105,0.212598,0.115044,1], [0.5,0.5,0.5,1], [0,0,0,1],
            [1.05,1.05,1.05,1], SIMD4(repeating: 1), SIMD4(repeating: 1),
            [0,0.004,0,1], [0,0.004,0,1], [0,0,0,1], [0,0,0,1], [0,0,0,1],
            [1,0,0,1], [0,1,0,1], [0,0,1,1], [0,0.5,0,1], [0,0,0,1], [1,1,0.5,0.5], .zero,
            [-2,1,3,1], [0,0,0,1], [0,0,0,1], [0,0,0,1]
        ]
        XCTAssertEqual(expected.count, 34)
        for (i, value) in expected.enumerated() {
            for lane in 0..<4 {
                XCTAssertEqual(p[9+i][lane], value[lane], accuracy: 0.0001)
            }
        }
    }
}
