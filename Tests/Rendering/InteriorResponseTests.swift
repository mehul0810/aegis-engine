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
            float2 mid=aegis::weighted_turn(M_PI_F,.5)*float2(2,0);
            p[43]=float4(mid,length(mid),1);
            p[44]=float4(aegis::weighted_turn(NAN,1)*x.xy,aegis::weighted_turn(-M_PI_F*.5,2)*x.xy);
            p[45]=float4(aegis::diffuse_wrap_rgb(0,float3(1,.25,0)),1);
            p[46]=float4(aegis::diffuse_wrap_rgb(-.5,float3(1,.25,0)),1);
            p[47]=float4(aegis::diffuse_wrap_rgb(1,float3(NAN)),1);
            float3 total=0;
            for (int j=0;j<128;j++)
                total+=aegis::diffuse_wrap_rgb((float(j)+.5)/64.-1.,float3(1,.25,0))/32.;
            p[48]=float4(total,1);
            p[49]=float4(aegis::radial_corrective(x,y,.5,.1),1);
            p[50]=float4(aegis::radial_corrective(x,-x,.5,1),1);
            p[51]=float4(aegis::radial_corrective(x,y,1,1),1);
            p[52]=float4(aegis::radial_corrective(x,y,NAN,1),1);
            p[53]=float4(M_PI_F*aegis::layered_ggx(1,float2(.5,1),.25),
                         M_PI_F*aegis::layered_ggx(.8,float2(1),0),
                         aegis::layered_ggx(0,float2(.5),1),aegis::layered_ggx(1,float2(NAN),0));
            p[54]=float4(aegis::diffuse_spread(x,y,float3(.25,.5,1)),1);
            p[55]=float4(aegis::diffuse_spread(x,float3(NAN),y),1);
            p[56]=float4(1000*aegis::covered_plane_shift(float3(.6,0,.8),1.2,.001),
                         aegis::covered_plane_shift(z,1.4,.002));
            p[57]=float4(aegis::covered_plane_shift(-z,1.4,.002),aegis::covered_plane_shift(z,NAN,.001));
            p[58]=aegis::limb_joint(6*x,y,float2(5));
            p[59]=aegis::limb_joint(6*x,x,float2(5));
            p[60]=aegis::limb_joint(6*x,y,float2(2));
            p[61]=aegis::limb_joint(6*x,y,float2(NAN));
            p[62]=float4(aegis::section_offset(2*y,3*x,.009),aegis::reflected_disc(1,.1,.02));
            p[63]=float4(aegis::section_offset(x,x,.02),aegis::reflected_disc(0,.1,.02));
            p[64]=float4(aegis::section_offset(x,float3(0),.02),aegis::reflected_disc(1,NAN,.01));
            p[65]=float4(aegis::section_offset(z,y,-1),aegis::reflected_disc(1,.1,0));
            p[66]=float4(aegis::film_coverage(.3,.3,.01),aegis::film_coverage(.4,.3,0),
                         aegis::film_coverage(0,0,.1),aegis::film_coverage(NAN,0,.1));
            p[67]=float4(aegis::drop_slope(float2(.111,0),.5,0),aegis::drop_slope(float2(.111,0),.5,.1));
            p[68]=float4(aegis::drop_slope(float2(NAN),.5,0),aegis::drop_slope(float2(.1),1,0));
            p[69]=float4(aegis::edge_sky(0,1),aegis::edge_sky(3,4),aegis::edge_sky(2,0),aegis::edge_sky(1,NAN));
            p[70]=float4(aegis::layer_density(float2(1),1),aegis::layer_density(float2(1,0),1),
                         aegis::layer_density(float2(-1,1),1),aegis::layer_density(float2(NAN),1));
            p[71]=float4(aegis::wind_offset(float2(1,-1),.5,M_PI_F*.5),aegis::wind_offset(float2(1),0,1));
            p[72]=float4(aegis::wind_offset(float2(1),1,NAN),aegis::layer_density(float2(1),0),aegis::layer_density(float2(-1),1));
            p[74]=float4(aegis::wave_gradient(float2(0),float2(2,-1),0,.25,0),
                         aegis::wave_gradient(float2(0),float2(2,-1),0,.25,2));
            p[75]=float4(aegis::hemisphere_diffuse(0,.5,float3(1,2,3),float3(.5)),0);
            p[76]=float4(aegis::wave_gradient(float2(NAN),float2(1),0,1,0),
                         aegis::hemisphere_diffuse(1,NAN,float3(1),float3(1)).xy);
            p[77]=float4(aegis::rain_fill(.6,.6,0,.1),aegis::rain_fill(1,0,1,.1));
            p[78]=float4(aegis::rain_fill(NAN,0,0,0),aegis::rain_fill(0,0,0,.2));
            p[79]=aegis::diffuse_blocker(y,2*y,1,float3(1,.5,.25));
            p[80]=aegis::diffuse_blocker(y,-y,1,float3(1));
            p[81]=aegis::diffuse_blocker(y,float3(0),1,float3(1));
            p[82]=aegis::diffuse_blocker(y,y,NAN,float3(1));
            p[83]=float4(aegis::ambient_cube(x-y,x,0,0,y,z,0),1);
            p[84]=float4(aegis::ambient_cube(0,x,x,y,y,z,z),0);
            p[85]=aegis::panel_hit(float3(1,0,2),-2*z,float2(2,1),2);
            p[86]=aegis::panel_hit(z,x,float2(1),10);
            p[87]=aegis::panel_hit(z,-z,float2(1),.9);
            p[88]=aegis::panel_hit(z+2*x,-z,float2(1),2);
            p[89]=float4(aegis::expose_sdr(float3(.5,.25,0),1,.5),1);
            p[90]=float4(aegis::expose_sdr(float3(.2),-1,.6),1);
            p[92]=float4(aegis::fiber_lobe(y,x,y,y,.5,.25),
                aegis::fiber_lobe(y,x,y,y+z,.5,.25),
                aegis::fiber_lobe(y,x,y,y+x,.5,.25),
                aegis::fiber_lobe(y,-x,y,y+x,.5,.25));
            p[93]=float4(aegis::fiber_lobe(y,y,y,y,.5,.25),
                aegis::fiber_lobe(y,x,-y,y,.5,.25),
                aegis::fiber_lobe(y,x,y,-y,.5,.25),
                aegis::fiber_lobe(y,x,y,y,NAN,.25));
            p[94]=aegis::deposit_layer(float4(x,.4),float4(y,.8),.5,0,.1);
            p[95]=aegis::deposit_layer(float4(x,.4),float4(y,.8),1,1,.1);
            p[96]=float4(aegis::height_normal(z,x,y,float2(1,0)),1);
            p[97]=float4(aegis::height_normal(z,x,x,float2(1)),1);
            p[99]=aegis::layered_diffuse(0,1,float2(1,0),0);
            p[100]=aegis::layered_diffuse(.5,.5,float2(0,1),1);
            p[101]=aegis::layered_diffuse(-1,0,float2(NAN),1);
            p[102]=aegis::layered_diffuse(1,0,float2(0,1),0);
            p[98]=float4(aegis::opening_irradiance(-z,z,float2(1),1).x,
                        aegis::opening_irradiance(z,z,float2(1),1));
            p[91]=float4(aegis::expose_sdr(float3(NAN),0,.6),0);
            p[73]=float4(aegis::layer_density(float2(-3.e38f,3.e38f),1),0,0,0);
        }
        """)
        let state = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name:"evaluate")))
        let output = try XCTUnwrap(device.makeBuffer(length: 103 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared))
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
        let p = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: 103)
        for (i, width) in [Float(0.43),0.25,0.16].enumerated() {
            XCTAssertEqual(p[99][i], width/((1+width)*(1+width)), accuracy: 0.00001)
        }
        XCTAssertEqual(p[100].x, 0.5)
        XCTAssertEqual(p[100].w, 0.025, accuracy: 0.00001)
        XCTAssertEqual(p[101], .zero)
        XCTAssertEqual(p[102], SIMD4(repeating: 1))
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
            [-2,1,3,1], [0,0,0,1], [0,0,0,1], [0,0,0,1],
            [0,2,2,1], [1,0,0,-1], [0.25,0.16,0,1], [0.125,0,0,1],
            [0,0,0,1], [1,1,1,1],
            [0.07071068,0.07071068,0,1], [0,0,0,1], [0,0,0,1], [0,0,0,1], [12.25,1,0,0],
            [0.75,0.5,0,1], [1,0,0,1], [0.17264973,0,0,0], .zero,
            [3,4,0,1], .zero, .zero, .zero,
            [0,0.009,0,1], .zero, .zero, [0,0,-0.05,0],
            [0.5,1,0,0], [0.04782433,0,0,0], .zero, [0.5,0.8,1,1],
            [0.36787944,0.63212056,0.81606028,0], [0.1625,-0.1625,0,0], [0,0,0,1], [0.5,0,0,0],
            [0.5,-0.25,0,0], [0.5,0.75,1,0], .zero,
            [0.6,0.5,0,0], .zero, [0.25,0.125,0.0625,0.75],
            [0,0,0,1], [0,0,0,1], [0,0,0,1],
            [0.5,0.5,0,1], .zero, [0.5,0,2,1], .zero, .zero, .zero,
            [0.75,0.375,0,1], [0.1,0.1,0.1,1], .zero
        ]
        // tan(22.5 degrees) is sqrt(2) - 1 for these 45 degree views.
        let slope = Float(2).squareRoot() - 1
        for (lane, width) in [Float(0.5),0.25,0.25].enumerated() {
            let denominator = 1 + slope*slope/(width*width)
            XCTAssertEqual(p[92][lane+1],1/(denominator*denominator),accuracy:0.0001)
        }
        XCTAssertEqual(p[92].x,1,accuracy:0.0001)
        XCTAssertEqual(p[93],.zero)
        let reference: [SIMD4<Float>] = [
            [0.5,0.5,0,0.63245553], [0,0.72,0,0.1], [-0.70710678,0,0.70710678,1],
            [0,0,1,1], [4/(4+Float.pi),0,0,0]
        ]
        for (index,value) in reference.enumerated() {
            for lane in 0..<4 { XCTAssertEqual(p[index+94][lane],value[lane],accuracy:0.0001) }
        }
        XCTAssertEqual(expected.count, 83)
        for (i, value) in expected.enumerated() {
            for lane in 0..<4 {
                XCTAssertEqual(p[9+i][lane], value[lane], accuracy: 0.0001)
            }
        }
    }
}
