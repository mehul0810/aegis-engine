// Run on macOS with a trusted Metal prefix produced by cook_landscape.py.
// This compiles and executes shader code. Never pass untrusted source.
import Foundation
import Metal

func fail(_ reason: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(code)
}

guard CommandLine.arguments.count == 2 else {
    fail("Usage: swift Scripts/test-landscape-response.swift <trusted cooked Metal file>")
}
let path = URL(fileURLWithPath: CommandLine.arguments[1])
let limit = 128 * 1024
guard (try? path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
      let file = try? FileHandle(forReadingFrom: path),
      let data = try? file.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit,
      let prefix = String(data: data, encoding: .utf8) else {
    fail("Expected a readable, nonempty UTF-8 Metal file up to 128 KiB")
}
guard let device = MTLCreateSystemDefaultDevice() else {
    fail("Unsupported: no Metal device available for the landscape probe", code: 77)
}

let probe = """

using namespace metal;
kernel void landscape_response(device float4 *output [[buffer(0)]], uint id [[thread_position_in_grid]]) {
    using namespace aegis_land;
    device float4 *row = output + id * 10;
    // Above the maximum snow line. Both walls still need exposed rock.
    float3 p=float3(214.+float(id)*3.3,11000.,-635.+float(id)*5.);
    float4 base=float4(.4,.34,.32,.72);
    float4 alpine=float4(.66,0.,0.,1.), farm=float4(.34,1.,.07,0.);
    float3 up=float3(0,1,0), span=float3(3.,.1,2.);
    auto x=contour_ground(base,p,float3(1,0,0),span,alpine,1.,0.,true,3.4);
    auto z=contour_ground(base,p,float3(0,0,1),span,alpine,1.,0.,true,3.4);
    auto top=contour_ground(base,p,up,span,alpine,1.,0.,true,3.4);
    row[0]=float4(x.surface.r,z.surface.r,top.surface.b,abs(length(x.normal)-1.));
    row[1]=contour_ground(base,p,up,span,alpine,1.,0.,false,0.).surface;
    float2 q=float2(-55.+float(id)*3.5,-55.);
    float3 g=float3(q.x,34.,q.y), s=float3(.09,.01,.09);
    auto crops=contour_ground(base,g,up,s,farm,3.,0.,false,3.4);
    auto wet=contour_ground(base,g,up,s,farm,33.99,0.,false,3.4);
    auto sand=contour_ground(base,g,up,s,farm,33.,0.,false,3.4);
    row[2]=float4(crops.surface.y,wet.surface.x,sand.surface.x,wet.surface.w);
    row[3]=float4(surf_detail(q,.1,0.,0.,2.,.19,.9,.73).z,
                  surf_detail(q,8.,0.,0.,2.,.19,.9,.73).z,
                  surf_detail(q,8.,1.,1.,2.,.19,.9,.73).z,
                  length(surf_detail(q,8.,1.,1.,2.,-.1,.9,.73)));
    float3 sky=float3(.42), ground=float3(.26);
    float4 open=float4(0.,0.,0.,1.), wall=float4(.1,.03,.01,.52);
    row[4]=float4(street_irradiance(sky,ground,open,open,0.,1.).x,
                  street_irradiance(sky,ground,wall,wall,0.,1.));
    float2 mass=float2(.86,.47), sun=float2(.38,.1);
    row[5]=float4(cloud_column(mass,q,sun,0.),cloud_column(mass,q,sun,1.));
    row[6]=float4(aerial(sky,ground,1.,0.,.5).x,aerial(sky,ground,0.,0.,.5).x,
                  leaf_cluster(sky,up,up,g,.1,0.).g,leaf_cluster(sky,-up,up,g,.1,0.).g);
    row[7]=patched_surface(base,q,-.1,1.,1.);
    float4 dry=patched_surface(base,q,.01,0.,1.);
    float4 rain=patched_surface(base,q,.01,1.,1.);
    row[8]=float4(dry.x,rain.x,dry.w,rain.w);
    row[9]=float4(film_return(ground,sky,0.,1.,.1,.01).x,
                  film_return(ground,sky,1.,1.,.1,.01).x,
                  film_return(ground,sky,0.,1.,.1,2.).x,
                  film_return(ground,sky,0.,0.,.1,.01).x);
}
"""

let state: MTLComputePipelineState
do {
    let options = MTLCompileOptions()
    if #available(macOS 15, *) {
        options.mathMode = .safe
        options.mathFloatingPointFunctions = .precise
    } else {
        options.fastMathEnabled = false
    }
    let library = try device.makeLibrary(source: prefix + probe, options: options)
    guard let function = library.makeFunction(name: "landscape_response") else { fail("Missing kernel") }
    state = try device.makeComputePipelineState(function: function)
} catch {
    fail("Shader compilation failed: \(error)")
}
let count = 64, stride = 10
typealias Pixel = SIMD4<Float>
guard let buffer = device.makeBuffer(length: count * stride * MemoryLayout<Pixel>.stride,
                                    options: .storageModeShared),
      let queue = device.makeCommandQueue(), let command = queue.makeCommandBuffer(),
      let encoder = command.makeComputeCommandEncoder() else { fail("Cannot encode landscape probe") }
encoder.setComputePipelineState(state)
encoder.setBuffer(buffer, offset: 0, index: 0)
encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
encoder.endEncoding()
command.commit()
command.waitUntilCompleted()
guard command.status == .completed else { fail("Metal landscape probe did not complete") }

let ptr = buffer.contents().bindMemory(to: Pixel.self, capacity: count * stride)
var sum = Array(repeating: Pixel.zero, count: stride)
var minCrop: Float = 1, maxCrop: Float = 0
for i in 0..<count {
    let row = ptr.advanced(by: i * stride)
    for j in 0..<stride {
        guard (0..<4).allSatisfy({ row[j][$0].isFinite }) else { fail("Nonfinite sample \(i), row \(j)") }
        sum[j] += row[j]
    }
    guard row[0].w < 0.0001 else { fail("Cliff normals must remain unit length") }
    guard row[1] == Pixel(0.4,0.34,0.32,0.72), row[7] == row[1] else { fail("Invalid input changed base") }
    minCrop = min(minCrop, row[2].x)
    maxCrop = max(maxCrop, row[2].x)
    guard row[3].y == 0, row[3].w == 0 else { fail("Unexpected deep or invalid foam") }
    guard row[4].x == 0.42, row[4].x > row[4].y, row[4].y > row[4].w else { fail("Wall sky and bounce") }
    guard row[5].x > row[5].z, row[5].z > 0, row[5].x <= 1 else { fail("Storm transmission") }
    guard row[6].x > row[6].y else { fail("Missing forward scatter") }
    guard row[9].x > row[9].y, row[9].z == 0.26, row[9].w == row[9].z else { fail("Water film return") }
}
let mean = sum.map { $0 / Float(count) }
guard mean[0].z > max(mean[0].x, mean[0].y) + 0.3 else { fail("Snow coverage on ledges") }
guard maxCrop - minCrop > 0.1, mean[2].y < mean[2].z else { fail("Crop variation or damp shoreline") }
guard mean[3].x > 0.1, mean[3].z > 0.1 else { fail("Missing breakers or riffles") }
guard mean[6].z > mean[6].w else { fail("Unlit crown") }
guard mean[8].x > mean[8].y, mean[8].z > mean[8].w else { fail("Wet asphalt") }
print("Passed \(count) landscape probes on \(device.name). Mean shore, deep and rapid foam",
      mean[3].x, mean[3].y, mean[3].z)
