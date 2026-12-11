import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum ProbeError: Error, CustomStringConvertible {
    case failure(String)
    var description: String { switch self { case .failure(let text): "HDR probe reference: \(text)" } }
}

// Deliberately fixed synthetic data and fixed integration budgets. This is an
// offscreen measurement, not an asset importer or a runtime IBL implementation.
private let probeWidth = 128
private let probeHeight = 64
let probeBytes = probeWidth * probeHeight * 8
private let probeBackground = SIMD3<Double>(repeating: 0.1)
private let probeAmplitude = SIMD3<Double>(12, 8, 4)
private let probeConstant = SIMD3<Double>(1.5, 0.75, 0.35)
let probeBase = SIMD3<Double>(0.8, 0.5, 0.2)
let probeExponent = 64.0

struct ProbeLobe {
    let axis: SIMD3<Double>
    let amplitude: SIMD3<Double>

    init(axis: SIMD3<Double>, amplitude: SIMD3<Double>) {
        self.axis = simd_normalize(axis)
        self.amplitude = amplitude
    }
}

enum ProbeFixture: String, CaseIterable {
    case forward, offAxis, constant, multiLobe

    var lobes: [ProbeLobe] {
        switch self {
        case .forward:
            return [ProbeLobe(axis: [0, 0, 1], amplitude: probeAmplitude)]
        case .offAxis:
            return [ProbeLobe(axis: [sqrt(0.75), 0, 0.5], amplitude: probeAmplitude)]
        case .constant:
            return []
        case .multiLobe:
            return [
                ProbeLobe(axis: [0.42, 0.57, 0.71], amplitude: [7, 2, 5]),
                ProbeLobe(axis: [-0.6, 0.3, 0.74], amplitude: [3, 6, 1]),
            ]
        }
    }

    var mean: SIMD3<Double> {
        self == .constant
            ? probeConstant
            : probeBackground + lobes.reduce(.zero) { $0 + $1.amplitude / (2 * (probeExponent + 1)) }
    }

    func radiance(lobeIntensities: [Double]) -> SIMD3<Double> {
        guard self != .constant, lobes.count == lobeIntensities.count else { return probeConstant }
        return zip(lobes, lobeIntensities).reduce(probeBackground) { result, item in
            result + item.0.amplitude * item.1
        }
    }

    func radiance(_ direction: SIMD3<Double>) -> SIMD3<Double> {
        if self == .constant { return probeConstant }
        let intensities = lobes.map { pow(max(0, simd_dot(direction, $0.axis)), probeExponent) }
        return radiance(lobeIntensities: intensities)
    }
}
struct ProbeMaterial {
    let label: String, metallic: Double, roughness: Double
}
let probeMaterials = [ProbeMaterial(label: "smooth dielectric", metallic: 0, roughness: 0.1),
                              ProbeMaterial(label: "polished metal", metallic: 1, roughness: 0.1),
                              ProbeMaterial(label: "rough metal", metallic: 1, roughness: 0.8)]
private struct ProbeUniform {
    let mean: SIMD4<Float>
    let base: SIMD4<Float>
    let diffuse: SIMD4<Float>
}
struct ProbeFrame {
    let data: Data
    let gpuMS: Double
    let cpuMS: Double
    let waitMS: Double
}
private func probeShaderSource() throws -> String {
    // The executable and the AegisMetal resource bundle are siblings in a
    // SwiftPM build. Use the bundled source, not a second baseline equation.
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
        throw ProbeError.failure("benchmark executable path unavailable")
    }
    let bundle = executable.deletingLastPathComponent().appendingPathComponent("AegisEngine_AegisMetal.bundle")
    guard let url = Bundle(url: bundle)?.url(forResource: "Street", withExtension: "metal", subdirectory: "Geometry") else {
        throw ProbeError.failure("AegisMetal shader bundle unavailable beside benchmark")
    }
    return try String(contentsOf: url, encoding: .utf8)
}
func makeProbe(device: any MTLDevice, fixture: ProbeFixture) throws -> any MTLTexture {
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: probeWidth, height: probeHeight, mipmapped: false)
    desc.storageMode = .shared; desc.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: desc) else { throw ProbeError.failure("probe allocation") }
    var pixels = [UInt16](); pixels.reserveCapacity(probeWidth * probeHeight * 4)
    for y in 0..<probeHeight { for x in 0..<probeWidth {
        let theta = Double.pi * (Double(y) + 0.5) / Double(probeHeight)
        let phi = 2 * Double.pi * ((Double(x) + 0.5) / Double(probeWidth) - 0.5)
        let direction = SIMD3<Double>(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
        let color = fixture.radiance(direction)
        for value in [color.x, color.y, color.z, 1] { pixels.append(Float16(value).bitPattern) }
    }}
    pixels.withUnsafeBytes { raw in
        if let ptr = raw.baseAddress {
            texture.replace(region: MTLRegionMake2D(0, 0, probeWidth, probeHeight), mipmapLevel: 0,
                            withBytes: ptr, bytesPerRow: probeWidth * 8)
        }
    }
    return texture
}
final class ProbeHarness {
    let device: any MTLDevice, queue: any MTLCommandQueue
    let baseline: any MTLRenderPipelineState, image: any MTLRenderPipelineState
    let texture: any MTLTexture
    let readback: (any MTLBuffer)?
    let width: Int, height: Int
    init(device: any MTLDevice, width: Int, height: Int, readback: Bool) throws {
        guard (width == 384 && height == 128) || (width == 1280 && height == 720) || (width == 3840 && height == 2160),
              let queue = device.makeCommandQueue() else { throw ProbeError.failure("invalid bounded dimensions or queue") }
        self.device = device; self.queue = queue; self.width = width; self.height = height
        let bytes = UInt64(width * height * 8 * (readback ? 2 : 1) + 3 * probeBytes)
        guard bytes <= 128 * 1024 * 1024, UInt64(width * height * 8) <= device.maxBufferLength,
              device.recommendedMaxWorkingSetSize == 0 || bytes <= device.recommendedMaxWorkingSetSize / 4 else { throw ProbeError.failure("bounded allocation budget") }
        let source = try probeShaderSource() + """

        struct IBLProbeUniform { float4 mean; float4 base; float4 diffuse; };
        struct IBLOut { float4 position [[position]]; float2 uv; };
        vertex IBLOut ibl_probe_vertex(uint vid [[vertex_id]]) {
            const float2 position[3] = {float2(-1,-1),float2(3,-1),float2(-1,3)};
            IBLOut o; o.position=float4(position[vid],0,1); o.uv=position[vid]*0.5+0.5; return o;
        }
        static float2 ibl_factors(float x) {
            return x < (1.0f/3.0f) ? float2(0.0f,0.1f) : (x < (2.0f/3.0f) ? float2(1.0f,0.1f) : float2(1.0f,0.8f));
        }
        fragment float4 ibl_probe_baseline(IBLOut in [[stage_in]], constant IBLProbeUniform& settings [[buffer(0)]]) {
            float2 factors=ibl_factors(in.uv.x);
            return float4(material_environment(float3(0,0,1),float3(0,0,1),settings.base.rgb,
                                              factors.x,factors.y,settings.mean.rgb,settings.mean.rgb),1);
        }
        static float3 ibl_sample(texture2d<float> map, float3 direction) {
            constexpr sampler s(coord::normalized, s_address::repeat, t_address::clamp_to_edge, filter::linear);
            const float invTau=0.15915494309189535f, invPi=0.3183098861837907f;
            float2 uv=float2(atan2(direction.z,direction.x)*invTau+0.5f,acos(clamp(direction.y,-1.0f,1.0f))*invPi);
            return map.sample(s,uv,level(0.0f)).rgb;
        }
        static float2 ibl_sequence(uint i, uint count) {
            return float2((float(i)+0.5f)/float(count),float(reverse_bits(i))*2.3283064365386963e-10f);
        }
        fragment float4 ibl_probe_image(IBLOut in [[stage_in]], constant IBLProbeUniform& settings [[buffer(0)]],
                                       texture2d<float> map [[texture(0)]]) {
            const float tau=6.283185307179586f;
            float2 factors=ibl_factors(in.uv.x); float metallic=factors.x, roughness=factors.y;
            float3 base=settings.base.rgb, f0=mix(float3(0.04f),base,metallic), sum=float3(0);
            float alpha=roughness*roughness, a2=alpha*alpha;
            // V=N=(0,0,1): GGX NDF importance sampling, with the same
            // correlated visibility and Schlick Fresnel used by material_direct.
            // 64 deterministic samples alias the held-out multi-lobe rough-metal
            // fixture; 128 resolves it without relaxing the image oracle.
            for (uint i=0;i<128;++i) {
                float2 xi=ibl_sequence(i,128); float phi=tau*xi.y;
                float ch=sqrt((1.0f-xi.x)/(1.0f+(a2-1.0f)*xi.x));
                float sh=sqrt(max(0.0f,1.0f-ch*ch)); float3 h=float3(sh*cos(phi),sh*sin(phi),ch);
                float3 l=2.0f*ch*h-float3(0,0,1); float nl=l.z;
                if (nl>0) {
                    float gl=nl+sqrt(a2+(1.0f-a2)*nl*nl), gv=2.0f;
                    float3 f=f0+(1.0f-f0)*pow(1.0f-ch,5.0f);
                    sum += ibl_sample(map,l)*f*(4.0f*nl/(gl*gv));
                }
            }
            // The normal is fixed for these swatches. Its cosine-weighted
            // irradiance is precomputed once, not a general diffuse probe map.
            float3 diffuse=settings.diffuse.rgb*(1.0f-f0)*base*(1.0f-metallic);
            return float4(sum/128.0f+diffuse,1);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        func pipeline(_ fragment: String) throws -> any MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor(); p.vertexFunction = library.makeFunction(name: "ibl_probe_vertex")
            p.fragmentFunction = library.makeFunction(name: fragment); p.colorAttachments[0].pixelFormat = .rgba16Float
            guard p.vertexFunction != nil, p.fragmentFunction != nil else { throw ProbeError.failure("shader function") }
            return try device.makeRenderPipelineState(descriptor: p)
        }
        baseline = try pipeline("ibl_probe_baseline"); image = try pipeline("ibl_probe_image")
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget; desc.storageMode = .private
        guard let texture = device.makeTexture(descriptor: desc) else { throw ProbeError.failure("target") }
        self.texture = texture
        if readback {
            guard let buffer = device.makeBuffer(length: width * height * 8, options: .storageModeShared) else { throw ProbeError.failure("readback") }
            self.readback = buffer
        } else { self.readback = nil }
    }
    func draw(fixture: ProbeFixture, probe: any MTLTexture, diffuse: SIMD3<Double>, imageBased: Bool) throws -> ProbeFrame {
        let begin = ProcessInfo.processInfo.systemUptime
        guard let command = queue.makeCommandBuffer() else { throw ProbeError.failure("command") }
        let pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw ProbeError.failure("encoder") }
        encoder.setRenderPipelineState(imageBased ? image : baseline)
        let m = fixture.mean
        var uniform = ProbeUniform(mean: SIMD4(Float(m.x),Float(m.y),Float(m.z),0), base: SIMD4(0.8,0.5,0.2,0),
                                   diffuse: SIMD4(Float(diffuse.x),Float(diffuse.y),Float(diffuse.z),0))
        encoder.setFragmentBytes(&uniform, length: MemoryLayout<ProbeUniform>.stride, index: 0)
        if imageBased { encoder.setFragmentTexture(probe, index: 0) }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); encoder.endEncoding()
        let encoded = ProcessInfo.processInfo.systemUptime
        if let readback {
            guard let blit = command.makeBlitCommandEncoder() else { throw ProbeError.failure("blit") }
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x:0,y:0,z:0),
                      sourceSize: MTLSize(width:width,height:height,depth:1), to: readback, destinationOffset: 0,
                      destinationBytesPerRow: width*8, destinationBytesPerImage: width*height*8)
            blit.endEncoding()
        }
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw ProbeError.failure("GPU completion") }
        let completed = ProcessInfo.processInfo.systemUptime
        return ProbeFrame(data: readback.map { Data(bytes:$0.contents(),count:width*height*8) } ?? Data(),
                          gpuMS:(command.gpuEndTime-command.gpuStartTime)*1000, cpuMS:(encoded-begin)*1000,
                          waitMS:(completed-encoded)*1000)
    }
}

// Independent Double-precision quadrature over the analytic environment. The
// azimuth uses a base-three sequence rather than the shader's bit reversal.
func probeRadical3(_ n: Int) -> Double {
    var value = n, factor = 1.0 / 3.0, result = 0.0
    while value > 0 { result += Double(value % 3) * factor; value /= 3; factor /= 3 }
    return result
}
// Precompute the incident cosine-weighted irradiance divided by pi for the
// fixed swatch normal. Directional Fresnel variation is deliberately omitted.
func probeDiffuseIrradiance(_ fixture: ProbeFixture, count: Int) -> SIMD3<Double> {
    var sum=SIMD3<Double>.zero
    for i in 0..<count {
        let u=(Double(i)+0.5)/Double(count),phi=2*Double.pi*probeRadical3(i+1),r=sqrt(u)
        sum += fixture.radiance(SIMD3<Double>(r*cos(phi),r*sin(phi),sqrt(1-u)))
    }
    return sum/Double(count)
}
private func probeOracle(_ fixture: ProbeFixture, _ material: ProbeMaterial, count: Int) -> SIMD3<Double> {
    let metallic = material.metallic, roughness = material.roughness
    let f0 = SIMD3<Double>(repeating: 0.04) * (1 - metallic) + probeBase * metallic
    let alpha = roughness * roughness, a2 = alpha * alpha
    var specular = SIMD3<Double>.zero, diffuse = SIMD3<Double>.zero
    for i in 0..<count {
        let u = (Double(i) + 0.5) / Double(count), phi = 2 * Double.pi * probeRadical3(i+1)
        let cosine = sqrt((1-u) / (1+(a2-1)*u)), sine = sqrt(max(0,1-cosine*cosine))
        let h = SIMD3<Double>(sine*cos(phi),sine*sin(phi),cosine)
        let l = 2*cosine*h - SIMD3<Double>(0,0,1), nl = l.z
        if nl > 0 {
            let gl = nl + sqrt(a2+(1-a2)*nl*nl)
            let f = f0 + (SIMD3<Double>(repeating:1)-f0)*pow(1-cosine,5)
            specular += fixture.radiance(l) * f * (4*nl/(2*gl))
        }
        let radius = sqrt(u)
        let diffuseDirection = SIMD3<Double>(radius*cos(phi), radius*sin(phi), sqrt(1-u))
        let vh = sqrt(max(0,(1+diffuseDirection.z)*0.5))
        let fresnel = f0 + (SIMD3<Double>(repeating:1)-f0)*pow(1-vh,5)
        diffuse += fixture.radiance(diffuseDirection) * (SIMD3<Double>(repeating:1)-fresnel) * probeBase * (1-metallic)
    }
    return (specular + diffuse) / Double(count)
}
private func probeBaselineOracle(_ fixture: ProbeFixture, _ material: ProbeMaterial) -> SIMD3<Double> {
    let f0 = SIMD3<Double>(repeating:0.04)*(1-material.metallic) + probeBase*material.metallic
    return fixture.mean * (probeBase*(1-material.metallic)*(SIMD3<Double>(repeating:1)-f0)+f0)
}
func probePixel(_ data: Data, material: Int) -> SIMD3<Double> {
    let x = (2*material+1)*384/6, y = 64, offset = (y*384+x)*8
    func channel(_ c: Int) -> Double {
        let i = offset+c*2, bits = UInt16(data[i]) | UInt16(data[i+1]) << 8
        return Double(Float16(bitPattern:bits))
    }
    return [channel(0),channel(1),channel(2)]
}
func probeDistance(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
    max(abs(a.x-b.x), max(abs(a.y-b.y),abs(a.z-b.z)))
}
private func probeWithinReference(_ value: SIMD3<Double>, _ reference: SIMD3<Double>) -> Bool {
    // Absolute tolerance handles dim channels; relative tolerance handles HDR.
    (0..<3).allSatisfy { abs(value[$0]-reference[$0]) <= max(0.02,abs(reference[$0])*0.05) }
}
func probePPM(_ data: Data) throws -> Data {
    guard data.count == 384 * 128 * 8 else { throw ProbeError.failure("invalid evidence frame") }
    var output = Data("P6\n384 128\n255\n".utf8)
    output.reserveCapacity(output.count+384*128*3)
    for p in 0..<(384*128) { for channel in 0..<3 {
        let i=p*8+channel*2,bits=UInt16(data[i]) | UInt16(data[i+1])<<8
        let hdr=Double(Float16(bitPattern:bits))
        guard hdr.isFinite, hdr >= 0 else { throw ProbeError.failure("non-finite or negative evidence pixel") }
        let linear=hdr/(1+hdr)
        let srgb=linear<=0.0031308 ? 12.92*linear : 1.055*pow(linear,1/2.4)-0.055
        output.append(UInt8(max(0,min(255,Int((srgb*255).rounded())))))
    }}
    return output
}
private func probeTiming(_ device: any MTLDevice, _ probe: any MTLTexture, diffuse: SIMD3<Double>, width: Int, height: Int) throws {
    let runner = try ProbeHarness(device:device,width:width,height:height,readback:false)
    var bg=[Double](),ig=[Double](),bc=[Double](),ic=[Double](),bw=[Double](),iw=[Double]()
    // Alternating order, bounded warm-up and measurement count; command wait is
    // intentional for this offscreen comparison and is not presentation pacing.
    for pair in 0..<40 {
        for imageBased in (pair.isMultiple(of:2) ? [false,true] : [true,false]) {
            let result = try runner.draw(fixture:.forward,probe:probe,diffuse:diffuse,imageBased:imageBased)
            if pair >= 8 {
                if imageBased { ig.append(result.gpuMS);ic.append(result.cpuMS);iw.append(result.waitMS) }
                else { bg.append(result.gpuMS);bc.append(result.cpuMS);bw.append(result.waitMS) }
            }
        }
    }
    func stats(_ data:[Double]) throws -> String {
        guard let v=FrameStatistics(milliseconds:data) else { throw ProbeError.failure("timing samples") }
        return String(format:"%.3f/%.3f/%.3f/%.3f",v.medianMilliseconds,v.p95Milliseconds,v.p99Milliseconds,v.maxMilliseconds)
    }
    print("\(width)x\(height) full-screen three-swatch offscreen, 8 warmups + 32 alternating pairs, p50/p95/p99/max ms:")
    print("  GPU baseline/image \(try stats(bg)) / \(try stats(ig)); CPU encode \(try stats(bc)) / \(try stats(ic)); CPU wait \(try stats(bw)) / \(try stats(iw)).")
}

func runProbeReference(evidenceDirectory: URL? = nil) throws {
    let names=ProbeFixture.allCases.flatMap { ["probe-\($0.rawValue)-baseline.ppm","probe-\($0.rawValue)-image.ppm"] }
    if let directory=evidenceDirectory {
        var isDirectory:ObjCBool=false
        guard directory.path.utf8.count<=4096,FileManager.default.fileExists(atPath:directory.path,isDirectory:&isDirectory),
              isDirectory.boolValue,names.allSatisfy({ !FileManager.default.fileExists(atPath:directory.appendingPathComponent($0).path) }) else {
            throw ProbeError.failure("evidence directory must exist and not contain output names")
        }
    }
    guard let device=MTLCreateSystemDefaultDevice() else { throw ProbeError.failure("Metal device unavailable") }
    let textures=try Dictionary(uniqueKeysWithValues:ProbeFixture.allCases.map { ($0,try makeProbe(device:device,fixture:$0)) })
    let bakeStart=ProcessInfo.processInfo.systemUptime
    let irradiance=Dictionary(uniqueKeysWithValues:ProbeFixture.allCases.map { ($0,probeDiffuseIrradiance($0,count:8192)) })
    let bakeMS=(ProcessInfo.processInfo.systemUptime-bakeStart)*1000
    let harness=try ProbeHarness(device:device,width:384,height:128,readback:true)
    var captures=[ProbeFixture:(ProbeFrame,ProbeFrame)]()
    for fixture in ProbeFixture.allCases {
        guard let texture=textures[fixture] else { throw ProbeError.failure("fixture") }
        guard let diffuse=irradiance[fixture] else { throw ProbeError.failure("irradiance") }
        let a=try harness.draw(fixture:fixture,probe:texture,diffuse:diffuse,imageBased:false)
        let b=try harness.draw(fixture:fixture,probe:texture,diffuse:diffuse,imageBased:true)
        captures[fixture]=(a,b)
        if let directory=evidenceDirectory {
            try probePPM(a.data).write(to:directory.appendingPathComponent("probe-\(fixture.rawValue)-baseline.ppm"),options:.withoutOverwriting)
            try probePPM(b.data).write(to:directory.appendingPathComponent("probe-\(fixture.rawValue)-image.ppm"),options:.withoutOverwriting)
        }
        print("\(fixture.rawValue) probe, linear HDR; material order smooth dielectric / polished metal / rough metal:")
        for (i,material) in probeMaterials.enumerated() {
            let baseline=probePixel(a.data,material:i),image=probePixel(b.data,material:i)
            let cpu=probeOracle(fixture,material,count:65536),coarse=probeOracle(fixture,material,count:8192)
            let referenceError=probeDistance(cpu,coarse), imageError=probeDistance(image,cpu)
            print("  \(material.label): current \(baseline), image \(image), CPU \(cpu), max error \(imageError), CPU convergence \(referenceError).")
            guard baseline.x.isFinite,baseline.y.isFinite,baseline.z.isFinite,image.x.isFinite,image.y.isFinite,image.z.isFinite,
                  probeDistance(baseline,probeBaselineOracle(fixture,material)) < 0.01,referenceError < 0.03,
                  probeWithinReference(image,cpu) else {
                throw ProbeError.failure("finite, baseline, CPU convergence or image-reference accuracy control")
            }
        }
    }
    guard let on=captures[.forward],let off=captures[.offAxis],let constant=captures[.constant] else { throw ProbeError.failure("captures") }
    let smoothOn=probePixel(on.1.data,material:1),smoothOff=probePixel(off.1.data,material:1)
    let roughOn=probePixel(on.1.data,material:2),roughOff=probePixel(off.1.data,material:2)
    let baseOn=probePixel(on.0.data,material:1),baseOff=probePixel(off.0.data,material:1)
    let dielectric=probePixel(on.1.data,material:0)
    guard smoothOn.x>1,smoothOn.x>roughOn.x*2,smoothOn.x>smoothOff.x*5,
          roughOff.x>smoothOff.x,dielectric.x>0,probeDistance(baseOn,baseOff)<0.001 else {
        throw ProbeError.failure("direction, roughness, HDR or baseline controls")
    }
    for (i,material) in probeMaterials.enumerated() {
        let value=probePixel(constant.1.data,material:i),oracle=probeOracle(.constant,material,count:65536)
        guard probeDistance(value,oracle)<0.05 else { throw ProbeError.failure("constant environment control") }
    }
    print("Device \(device.name). Each 128x64 RGBA16Float probe is \(probeBytes) logical bytes; three test probes use \(3*probeBytes), excluding driver alignment and color targets.")
    print(String(format:"Precomputing three fixed-normal 8,192-sample diffuse irradiance values took %.3f ms CPU; one mean/base/diffuse uniform is 48 bytes.",bakeMS))
    print("Image candidate uses 128 GGX specular samples per fragment and fixed-normal precomputed diffuse; no mip hierarchy or temporal filtering.")
    guard let forward=textures[.forward] else { throw ProbeError.failure("forward texture") }
    guard let forwardDiffuse=irradiance[.forward] else { throw ProbeError.failure("forward irradiance") }
    try probeTiming(device,forward,diffuse:forwardDiffuse,width:1280,height:720)
    try probeTiming(device,forward,diffuse:forwardDiffuse,width:3840,height:2160)
    print("HDR probe reference passed: synthetic offscreen swatches only; no presentation, production IBL, or 4K frame-rate claim.")
}
