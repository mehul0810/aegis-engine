import Foundation
import Metal
import simd
import AegisCore

private enum JitterError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let s): "Jitter reference failed: \(s)" } }
}

private struct JitterPattern: Equatable {
    let name: String
    let x: Double, y: Double, phaseX: Double, phaseY: Double
}
private let trainingPatterns = [JitterPattern(name: "train-a", x: 0.55, y: 0.43, phaseX: 0.19, phaseY: 0.31),
                                JitterPattern(name: "train-b", x: 0.90, y: 0.80, phaseX: 0.19, phaseY: 0.31)]
private let holdoutPatterns = [JitterPattern(name: "holdout-a", x: 0.71, y: 0.51, phaseX: 0.37, phaseY: 0.11),
                               JitterPattern(name: "holdout-b", x: 0.35, y: 0.94, phaseX: 0.07, phaseY: 0.23),
                               JitterPattern(name: "holdout-stripes", x: 0.67, y: 0, phaseX: 0.13, phaseY: 0.25)]
private let jitterSequence: [SIMD2<Float>] = [[-0.25, -0.25], [-0.25, 0.25], [0.25, -0.25], [0.25, 0.25]]
private let occluderPositions: [Float] = [-20,-8,4,16,28,40,52,64,76,88,100,112,140]

private struct JitterFrame {
    let center: Data, current: Data, output: Data, identity: Data, contribution: Data
    let gpuMS: Double, encodeMS: Double, wallMS: Double
}
private struct JitterSlot {
    let color: any MTLTexture, identity: any MTLTexture, depth: any MTLTexture
    var camera = SIMD2<Float>.zero, jitter = SIMD2<Float>.zero
}

// An isolated analytic plane, not the street renderer or its motion API.
private final class JitterHarness {
    let device: any MTLDevice, queue: any MTLCommandQueue
    let width: Int, height: Int
    private let generate: any MTLComputePipelineState, resolve: any MTLComputePipelineState
    private let center: any MTLTexture, output: any MTLTexture, contribution: any MTLTexture
    private var slots: [JitterSlot] = [], next = 0, ready = 0
    private var lastPattern: JitterPattern?
    private let centerBuffer: any MTLBuffer, currentBuffer: any MTLBuffer, outputBuffer: any MTLBuffer
    private let identityBuffer: any MTLBuffer, contributionBuffer: any MTLBuffer
    private let candidate: Bool

    init(width: Int, height: Int, candidate: Bool) throws {
        guard (128...1280).contains(width), width.isMultiple(of: 128), (1...720).contains(height),
              let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw JitterError.failed("invalid size or unavailable Metal device")
        }
        // Four (RGBA16F + R16U + R32F) slots, three extra targets, and
        // five bounded readbacks total 102 logical bytes per pixel per harness.
        let estimated = UInt64(width * height * 102)
        let workingSet = device.recommendedMaxWorkingSetSize
        guard estimated <= 128 * 1024 * 1024, UInt64(width * height * 8) <= device.maxBufferLength,
              workingSet == 0 || estimated <= workingSet / 4 else { throw JitterError.failed("resource budget") }
        self.device = device; self.queue = queue; self.width = width; self.height = height; self.candidate = candidate
        func texture(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private; d.hazardTrackingMode = .tracked
            guard let t = device.makeTexture(descriptor: d) else { throw JitterError.failed("texture allocation") }
            return t
        }
        center = try texture(.rgba16Float); output = try texture(.rgba16Float); contribution = try texture(.r16Uint)
        for _ in 0..<4 { slots.append(JitterSlot(color: try texture(.rgba16Float), identity: try texture(.r16Uint), depth: try texture(.r32Float))) }
        guard let a = device.makeBuffer(length: width * height * 8, options: .storageModeShared),
              let b = device.makeBuffer(length: width * height * 8, options: .storageModeShared),
              let c = device.makeBuffer(length: width * height * 8, options: .storageModeShared),
              let d = device.makeBuffer(length: width * height * 2, options: .storageModeShared),
              let e = device.makeBuffer(length: width * height * 2, options: .storageModeShared) else {
            throw JitterError.failed("readback allocation")
        }
        centerBuffer = a; currentBuffer = b; outputBuffer = c; identityBuffer = d; contributionBuffer = e
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        float square_wave(float p) { return (int(floor(p)) & 1) == 0 ? 1.0f : -1.0f; }
        half4 shade(float2 p, constant float4 *u) {
            float2 world = p + u[0].zw;
            float value = 0.5f + 0.45f * square_wave(world.x*u[1].z + u[2].x) * square_wave(world.y*u[1].w + u[2].y);
            return half4(half3(value), 1.0h);
        }
        bool occupied(float2 p, constant float4 *u) {
            return u[3].w > 0.5f && p.x >= u[2].z && p.x < u[2].z + u[2].w && p.y >= u[3].x && p.y < u[3].x + u[3].y;
        }
        kernel void generate_plane(texture2d<half, access::write> center [[texture(0)]],
                texture2d<half, access::write> current [[texture(1)]], texture2d<uint, access::write> identity [[texture(2)]],
                texture2d<float, access::write> depth [[texture(3)]], constant float4 *u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            if (any(id >= uint2(u[0].xy))) return;
            float2 p = float2(id) + 0.5f, jp = p + u[1].xy;
            center.write(occupied(p,u) ? half4(0.2h,0.2h,0.2h,1.0h) : shade(p,u), id);
            bool occluded = occupied(jp,u);
            current.write(occluded ? half4(0.2h,0.2h,0.2h,1.0h) : shade(jp,u), id);
            identity.write(uint4(occluded ? 2u : 1u), id); depth.write(float4(occluded ? 0.2f : 0.8f), id);
        }
        bool clear_neighborhood(texture2d<uint, access::read> ids, texture2d<float, access::read> dep,
                                int2 p, int2 size, uint wanted, float currentDepth) {
            if (any(p < 1) || any(p + 1 >= size) || wanted != 1u || !isfinite(currentDepth)) return false;
            for (int y=-1; y<=1; ++y) for (int x=-1; x<=1; ++x) {
                uint2 q = uint2(p + int2(x,y));
                float z = dep.read(q).r;
                if (ids.read(q).r != wanted || !isfinite(z) || abs(z-currentDepth) > 0.000001f) return false;
            }
            return true;
        }
        int2 coordinate(uint2 id, float2 pan, float4 old) { return int2(floor(float2(id) + pan - old.xy - old.zw + 0.5f)); }
        void add_sample(texture2d<half, access::read> color, texture2d<uint, access::read> ids,
                texture2d<float, access::read> dep, uint2 id, int2 size, float2 pan, float4 old,
                float currentDepth, thread uint &mask, thread float3 &sum, thread uint &count) {
            int2 q = coordinate(id, pan, old);
            if (!clear_neighborhood(ids, dep, q, size, 1u, currentDepth)) return;
            float2 rel = float2(q) + old.xy + old.zw - (float2(id) + pan);
            if (any(abs(rel) >= 0.5f)) return;
            uint quad = (rel.x >= 0.0f ? 1u : 0u) + (rel.y >= 0.0f ? 2u : 0u);
            uint bit = 1u << quad;
            if ((mask & bit) != 0u) return;
            float3 v = float3(color.read(uint2(q)).rgb);
            if (!all(isfinite(v))) return;
            sum += v; count += 1u; mask |= bit;
        }
        kernel void resolve_plane(texture2d<half, access::read> current [[texture(0)]],
                texture2d<uint, access::read> identity [[texture(1)]], texture2d<float, access::read> depth [[texture(2)]],
                texture2d<half, access::read> c0 [[texture(3)]], texture2d<uint, access::read> i0 [[texture(4)]], texture2d<float, access::read> d0 [[texture(5)]],
                texture2d<half, access::read> c1 [[texture(6)]], texture2d<uint, access::read> i1 [[texture(7)]], texture2d<float, access::read> d1 [[texture(8)]],
                texture2d<half, access::read> c2 [[texture(9)]], texture2d<uint, access::read> i2 [[texture(10)]], texture2d<float, access::read> d2 [[texture(11)]],
                texture2d<half, access::write> output [[texture(12)]], texture2d<uint, access::write> contribution [[texture(13)]],
                constant float4 *u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            int2 size = int2(u[0].xy); if (any(id >= uint2(size))) return;
            half4 now = current.read(id); uint priorCount = uint(u[3].z);
            if (u[6].w < 0.5f || priorCount == 0u || !all(isfinite(float4(now)))) {
                output.write(now,id); contribution.write(uint4(0),id); return;
            }
            float currentDepth = depth.read(id).r;
            int2 prior = coordinate(id,u[0].zw,u[4]);
            if (!clear_neighborhood(identity,depth,int2(id),size,1u,currentDepth) ||
                !clear_neighborhood(i0,d0,prior,size,1u,currentDepth)) {
                output.write(now,id); contribution.write(uint4(0),id); return;
            }
            uint quad = (u[1].x >= 0.0f ? 1u : 0u) + (u[1].y >= 0.0f ? 2u : 0u);
            uint mask = 1u << quad, count = 1u; float3 sum = float3(now.rgb);
            add_sample(c0,i0,d0,id,size,u[0].zw,u[4],currentDepth,mask,sum,count);
            if (priorCount > 1u) add_sample(c1,i1,d1,id,size,u[0].zw,u[5],currentDepth,mask,sum,count);
            if (priorCount > 2u) add_sample(c2,i2,d2,id,size,u[0].zw,float4(u[6].xyz, u[7].x),currentDepth,mask,sum,count);
            output.write(half4(half3(sum / float(count)), now.a),id);
            contribution.write(uint4(count-1u),id);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        guard let gen = library.makeFunction(name: "generate_plane"), let res = library.makeFunction(name: "resolve_plane") else {
            throw JitterError.failed("Metal kernels")
        }
        generate = try device.makeComputePipelineState(function: gen)
        resolve = try device.makeComputePipelineState(function: res)
    }

    func cut() { ready = 0 }
    func draw(pattern: JitterPattern, camera: SIMD2<Float>, jitter: SIMD2<Float>,
              occluder: SIMD4<Float>? = nil, capture: Bool = true) throws -> JitterFrame {
        let box = occluder ?? .zero
        guard camera.x.isFinite, camera.y.isFinite, abs(camera.x)<=4096, abs(camera.y)<=4096,
              jitter.x.isFinite, jitter.y.isFinite, abs(jitter.x)<0.5, abs(jitter.y)<0.5,
              pattern.x.isFinite, pattern.y.isFinite, (0...2).contains(pattern.x), (0...2).contains(pattern.y),
              pattern.phaseX.isFinite, pattern.phaseY.isFinite, abs(pattern.phaseX)<=4096, abs(pattern.phaseY)<=4096,
              box.x.isFinite, box.y.isFinite, box.z.isFinite, box.w.isFinite, abs(box.x)<=4096, abs(box.y)<=4096,
              (0...4096).contains(box.z), (0...4096).contains(box.w), let command = queue.makeCommandBuffer() else {
            throw JitterError.failed("invalid frame")
        }
        if let lastPattern, lastPattern != pattern { ready = 0 }
        let start = ProcessInfo.processInfo.systemUptime
        let current = slots[next]
        let previous = (1...3).map { slots[(next + 4 - $0) % 4] }
        var u = [SIMD4<Float>](repeating: .zero, count: 8)
        u[0] = [Float(width),Float(height),camera.x,camera.y]
        u[1] = [jitter.x,jitter.y,Float(pattern.x),Float(pattern.y)]
        u[2] = [Float(pattern.phaseX),Float(pattern.phaseY),box.x,box.z]
        u[3] = [box.y,box.w,Float(ready),occluder == nil ? 0 : 1]
        for index in 0..<3 { u[4+index] = [previous[index].camera.x,previous[index].camera.y,previous[index].jitter.x,previous[index].jitter.y] }
        // u[6].w carries the candidate flag; keep the third jitter Y in u[7].x.
        u[7].x = u[6].w; u[6].w = candidate ? 1 : 0
        let bytes = u.count * MemoryLayout<SIMD4<Float>>.stride
        guard let gen = command.makeComputeCommandEncoder() else { throw JitterError.failed("generation encoder") }
        gen.setComputePipelineState(generate); gen.setTexture(center,index:0); gen.setTexture(current.color,index:1)
        gen.setTexture(current.identity,index:2); gen.setTexture(current.depth,index:3)
        u.withUnsafeBytes { gen.setBytes($0.baseAddress!, length: bytes, index: 0) }
        gen.dispatchThreads(.init(width:width,height:height,depth:1),threadsPerThreadgroup:.init(width:8,height:8,depth:1)); gen.endEncoding()
        guard let compute = command.makeComputeCommandEncoder() else { throw JitterError.failed("resolve encoder") }
        compute.setComputePipelineState(resolve); compute.setTexture(current.color,index:0); compute.setTexture(current.identity,index:1)
        compute.setTexture(current.depth,index:2)
        for index in 0..<3 {
            compute.setTexture(previous[index].color,index:3+index*3); compute.setTexture(previous[index].identity,index:4+index*3)
            compute.setTexture(previous[index].depth,index:5+index*3)
        }
        compute.setTexture(output,index:12); compute.setTexture(contribution,index:13)
        u.withUnsafeBytes { compute.setBytes($0.baseAddress!, length: bytes, index: 0) }
        compute.dispatchThreads(.init(width:width,height:height,depth:1),threadsPerThreadgroup:.init(width:8,height:8,depth:1)); compute.endEncoding()
        let encoded = ProcessInfo.processInfo.systemUptime
        if capture {
            guard let blit = command.makeBlitCommandEncoder() else { throw JitterError.failed("readback encoder") }
            func copy(_ t: any MTLTexture, _ b: any MTLBuffer, _ bytesPerPixel: Int) {
                blit.copy(from:t,sourceSlice:0,sourceLevel:0,sourceOrigin:.init(x:0,y:0,z:0),
                          sourceSize:.init(width:width,height:height,depth:1),to:b,destinationOffset:0,
                          destinationBytesPerRow:width*bytesPerPixel,destinationBytesPerImage:width*height*bytesPerPixel)
            }
            copy(center,centerBuffer,8); copy(current.color,currentBuffer,8); copy(output,outputBuffer,8)
            copy(current.identity,identityBuffer,2); copy(contribution,contributionBuffer,2); blit.endEncoding()
        }
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw JitterError.failed("GPU completion: \(String(describing: command.error))") }
        slots[next].camera = camera; slots[next].jitter = jitter; next = (next + 1) % 4; ready = min(3,ready+1)
        lastPattern = pattern
        let wall = (ProcessInfo.processInfo.systemUptime - start) * 1000
        func data(_ buffer: any MTLBuffer, _ bytes: Int) -> Data { capture ? Data(bytes:buffer.contents(),count:width*height*bytes) : Data() }
        return JitterFrame(center:data(centerBuffer,8),current:data(currentBuffer,8),output:data(outputBuffer,8),
                           identity:data(identityBuffer,2),contribution:data(contributionBuffer,2),
                           gpuMS:(command.gpuEndTime-command.gpuStartTime)*1000,encodeMS:(encoded-start)*1000,wallMS:wall)
    }
}

private func red(_ d: Data, _ p: Int) -> Double {
    let i = p * 8
    return Double(Float(Float16(bitPattern: UInt16(d[i]) | UInt16(d[i+1]) << 8)))
}
private func uint16(_ d: Data, _ p: Int) -> UInt16 {
    UInt16(d[p*2]) | UInt16(d[p*2+1]) << 8
}
private let low = Double(Float(Float16(0.05)))
private let high = Double(Float(Float16(0.95)))
private func wave(_ t: Double) -> Double { Int(floor(t)).isMultiple(of:2) ? 1 : -1 }
private func primitive(_ t: Double) -> Double {
    let r = t - 2 * floor(t / 2)
    return r <= 1 ? r : 2-r
}
private func analyticAxis(_ center: Double, _ frequency: Double, _ phase: Double) -> Double {
    if frequency == 0 { return wave(phase) }
    return (primitive(frequency*(center+0.5)+phase) - primitive(frequency*(center-0.5)+phase)) / frequency
}
private func exactBox(_ x: Double, _ y: Double, _ p: JitterPattern) -> Double {
    (high+low)/2 + (high-low)/2 * analyticAxis(x,Double(Float(p.x)),Double(Float(p.phaseX))) *
        analyticAxis(y,Double(Float(p.y)),Double(Float(p.phaseY)))
}
private func point(_ x: Double, _ y: Double, _ p: JitterPattern) -> Double {
    (high+low)/2 + (high-low)/2 * wave(x*Double(Float(p.x))+Double(Float(p.phaseX))) *
        wave(y*Double(Float(p.y))+Double(Float(p.phaseY)))
}
private func onCheckerBoundary(_ x: Double, _ y: Double, _ p: JitterPattern) -> Bool {
    let tx = x*Double(Float(p.x))+Double(Float(p.phaseX)), ty = y*Double(Float(p.y))+Double(Float(p.phaseY))
    // Float32 shader arithmetic may choose either side of a measure-zero edge.
    return abs(tx-tx.rounded()) < 0.00003 || abs(ty-ty.rounded()) < 0.00003
}
private func midpointBox(_ x: Double, _ y: Double, _ p: JitterPattern, samples: Int) -> Double {
    var sx = 0.0, sy = 0.0
    let fx=Double(Float(p.x)), fy=Double(Float(p.y)), px=Double(Float(p.phaseX)), py=Double(Float(p.phaseY))
    for i in 0..<samples {
        let o = (Double(i) + 0.5) / Double(samples) - 0.5
        sx += wave((x+o)*fx+px); sy += wave((y+o)*fy+py)
    }
    return (high+low)/2 + (high-low)/2 * sx * sy / Double(samples*samples)
}
private func checkConvergence(_ p: JitterPattern) throws -> [Double] {
    var squares = [Double](repeating:0,count:3), maximum = 0.0
    let counts = [16,64,256]
    // Evaluate independent midpoint quadrature against the analytic integral.
    for i in 0..<128 {
        let x = Double(i % 16) + 0.5 + Double(i % 5)*0.125
        let y = Double(i / 16) + 0.5 + Double(i % 7)*0.125
        let truth = exactBox(x,y,p)
        for j in counts.indices {
            let e = midpointBox(x,y,p,samples:counts[j]) - truth
            squares[j] += e*e
            if j == 2 { maximum = max(maximum,abs(e)) }
        }
    }
    let rms = squares.map { sqrt($0/128) }
    guard rms[1] < rms[0], rms[2] < rms[1], maximum < 0.015 else {
        throw JitterError.failed("reference did not converge for \(p.name): \(rms), max \(maximum)")
    }
    print(String(format:"%@ exact box versus midpoint 16²/64²/256² RMS %.6f/%.6f/%.6f; 256² max %.6f.",
                 p.name,rms[0],rms[1],rms[2],maximum))
    return rms
}

private struct JitterTrial {
    let pattern: JitterPattern
    let centerRMS: Double, jitterRMS: Double, resolvedRMS: Double
    let centerChange: Double, jitterChange: Double, resolvedChange: Double
    let samples: Int, contributing: Int, changed: Int, boundaryTies: Int, frameRMS: [[Double]]
    let trace: Data
}
private func boundedJitterTraceBytes(size: Int, frames: Int) throws -> Int {
    guard (1...128).contains(size), (1...24).contains(frames) else { throw JitterError.failed("trace dimensions") }
    let bytes=frames*size*size*32
    guard bytes<=16*1024*1024 else { throw JitterError.failed("trace bound") }
    return bytes
}
private func runTrial(_ pattern: JitterPattern, retainTrace: Bool) throws -> JitterTrial {
    let size=128, frames=24, pixels=size*size
    let candidate = try JitterHarness(width:size,height:size,candidate:true)
    let baseline = try JitterHarness(width:size,height:size,candidate:false)
    // 3 RGBA16F + 2 R16U + one Float32 reference, 32 bytes per pixel/frame.
    let traceBytes = try boundedJitterTraceBytes(size:size,frames:frames)
    var trace = Data(); if retainTrace { trace.reserveCapacity(traceBytes) }
    var error = [Double](repeating:0,count:3), variation = [Double](repeating:0,count:3)
    var previousErrors: [[Double]]?, frameRMS = [[Double]]()
    var samples = 0, contributing = 0, changed = 0, boundaryTies = 0
    for index in 0..<frames {
        let camera = SIMD2<Float>(Float(index)*0.5,0), jitter = jitterSequence[index%4]
        let frame = try candidate.draw(pattern:pattern,camera:camera,jitter:jitter)
        let control = try baseline.draw(pattern:pattern,camera:camera,jitter:jitter)
        guard frame.center == control.center, frame.current == control.current, frame.identity == control.identity,
              control.current == control.output, control.contribution.allSatisfy({$0 == 0}) else {
            throw JitterError.failed("unmatched no-history control: \(pattern.name)")
        }
        var frameErrors = [[Double]](repeating:[Double](repeating:0,count:pixels),count:3)
        var exactBits = [UInt32](); if retainTrace { exactBits.reserveCapacity(pixels) }
        for y in 0..<size { for x in 0..<size {
            let p=y*size+x, truth=exactBox(Double(x)+0.5+Double(camera.x),Double(y)+0.5,pattern)
            let v=[red(frame.center,p),red(frame.current,p),red(frame.output,p)]
            let expectedCenter=point(Double(x)+0.5+Double(camera.x),Double(y)+0.5,pattern)
            let expectedJitter=point(Double(x)+0.5+Double(camera.x+jitter.x),Double(y)+0.5+Double(jitter.y),pattern)
            let centerTie=onCheckerBoundary(Double(x)+0.5+Double(camera.x),Double(y)+0.5,pattern)
            let jitterTie=onCheckerBoundary(Double(x)+0.5+Double(camera.x+jitter.x),Double(y)+0.5+Double(jitter.y),pattern)
            if abs(v[0]-expectedCenter)>=0.001 && centerTie { boundaryTies+=1 }
            if abs(v[1]-expectedJitter)>=0.001 && jitterTie { boundaryTies+=1 }
            let validCenter=abs(v[0]-expectedCenter)<0.001 || (centerTie && (v[0]==low || v[0]==high))
            let validJitter=abs(v[1]-expectedJitter)<0.001 || (jitterTie && (v[1]==low || v[1]==high))
            guard validCenter, validJitter,
                  v.allSatisfy({$0.isFinite}), uint16(frame.identity,p)==1 else {
                throw JitterError.failed("GPU/analytic point mismatch at \(x),\(y) frame \(index) for \(pattern.name): center \(v[0])/\(expectedCenter), jitter \(v[1])/\(expectedJitter)")
            }
            let used=Int(uint16(frame.contribution,p))
            guard (0...3).contains(used) else { throw JitterError.failed("invalid history contribution") }
            if used==0 && frame.current[(p*8)..<(p*8+8)] != frame.output[(p*8)..<(p*8+8)] {
                throw JitterError.failed("zero-history pixel blended")
            }
            for i in 0..<3 { frameErrors[i][p]=v[i]-truth }
            if retainTrace { exactBits.append(Float(truth).bitPattern.littleEndian) }
        }}
        if retainTrace {
            trace.append(frame.center); trace.append(frame.current); trace.append(frame.output)
            trace.append(frame.identity); trace.append(frame.contribution)
            exactBits.withUnsafeBytes { trace.append(contentsOf:$0) }
        }
        var perFrame = [Double](repeating:0,count:3), frameSamples=0
        if let old=previousErrors, index>=4 {
            for y in 2..<(size-2) { for x in 2..<(size-2) {
                let p=y*size+x, used=Int(uint16(frame.contribution,p))
                if used>0 { contributing+=1 }
                if frame.current[(p*8)..<(p*8+8)] != frame.output[(p*8)..<(p*8+8)] { changed+=1 }
                for i in 0..<3 {
                    let e=frameErrors[i][p]
                    perFrame[i]+=e*e; error[i]+=e*e
                    // Exactly +0.5 world-pixel pan: interpolate previous error
                    // at the same world location for every compared path.
                    variation[i]+=abs(e-(old[i][p]+old[i][p+1])*0.5)
                }
                samples+=1; frameSamples+=1
            }}
            frameRMS.append(perFrame.map { sqrt($0/Double(frameSamples)) })
        }
        previousErrors=frameErrors
    }
    guard samples>1000, contributing>samples/2, changed>samples/20,
          !retainTrace || trace.count==traceBytes else {
        throw JitterError.failed("insufficient history coverage \(pattern.name): \(contributing)/\(changed)/\(samples)")
    }
    let rms=error.map {sqrt($0/Double(samples))}, change=variation.map {$0/Double(samples)}
    let trial=JitterTrial(pattern:pattern,centerRMS:rms[0],jitterRMS:rms[1],resolvedRMS:rms[2],
                          centerChange:change[0],jitterChange:change[1],resolvedChange:change[2],
                          samples:samples,contributing:contributing,changed:changed,boundaryTies:boundaryTies,
                          frameRMS:frameRMS,trace:trace)
    print(String(format:"%@: %d samples, history %d, changed %d; RMS center/jitter/resolve %.6f/%.6f/%.6f; motion-compensated error change %.6f/%.6f/%.6f.",
                 pattern.name,samples,contributing,changed,rms[0],rms[1],rms[2],change[0],change[1],change[2]))
    print("\(pattern.name): \(boundaryTies) CPU/GPU point ties on mathematically discontinuous checker edges; all remain in quality metrics.")
    return trial
}

private struct OcclusionResult {
    let revealed: Int, covered: Int, invalidCopied: Int
    let trace: Data, cut: JitterFrame
}
private func occlusionAndCut(retainTrace: Bool) throws -> OcclusionResult {
    let size=128, count=size*size
    let harness=try JitterHarness(width:size,height:size,candidate:true)
    var trace=Data()
    if retainTrace { trace.reserveCapacity(occluderPositions.count*count*20) }
    var old: JitterFrame?, oldCamera=SIMD2<Float>.zero, oldJitter=SIMD2<Float>.zero
    var revealed=0, covered=0, invalidCopied=0
    for (index,x) in occluderPositions.enumerated() {
        let camera=SIMD2<Float>(Float(index)*0.5,0), jitter=jitterSequence[index%4]
        let frame=try harness.draw(pattern:trainingPatterns[0],camera:camera,jitter:jitter,
                                   occluder:[x,40,18,48])
        if retainTrace { trace.append(frame.current); trace.append(frame.output); trace.append(frame.identity); trace.append(frame.contribution) }
        for y in 0..<size { for x in 0..<size {
            let p=y*size+x, id=uint16(frame.identity,p), used=uint16(frame.contribution,p)
            let same=frame.current[(p*8)..<(p*8+8)] == frame.output[(p*8)..<(p*8+8)]
            guard id==1 || id==2 else { throw JitterError.failed("invalid synthetic identity") }
            if used==0 {
                guard same else { throw JitterError.failed("zero-history occlusion sample blended") }
                invalidCopied+=1
            }
            if id==2 {
                guard used==0 && same else { throw JitterError.failed("unsupported foreground blended") }
                covered+=1
            }
            if let old, id==1 {
                let qx=Int(floor(Float(x)+camera.x-oldCamera.x-oldJitter.x+0.5))
                let qy=Int(floor(Float(y)+camera.y-oldCamera.y-oldJitter.y+0.5))
                if (0..<size).contains(qx), (0..<size).contains(qy), uint16(old.identity,qy*size+qx)==2 {
                    guard used==0 && same else { throw JitterError.failed("moving-camera reveal blended") }
                    revealed+=1
                }
            }
        }}
        old=frame; oldCamera=camera; oldJitter=jitter
    }
    guard revealed>100, covered>100, invalidCopied>1000,
          !retainTrace || trace.count==occluderPositions.count*count*20 else { throw JitterError.failed("insufficient occlusion coverage") }
    harness.cut()
    let cut=try harness.draw(pattern:trainingPatterns[0],camera:[30,3],jitter:[0.25,-0.25])
    guard cut.current==cut.output, cut.contribution.allSatisfy({$0==0}) else { throw JitterError.failed("cut reused prior history") }
    print("Moving-camera occluder: \(revealed) revealed and \(covered) covered samples rejected; \(invalidCopied) zero-history outputs copied. First post-cut frame is byte-identical to current.")
    return OcclusionResult(revealed:revealed,covered:covered,invalidCopied:invalidCopied,trace:trace,cut:cut)
}

private struct TimingResult {
    let baseGPU: FrameStatistics, candidateGPU: FrameStatistics, baseCPU: FrameStatistics, candidateCPU: FrameStatistics
    let baseWait: FrameStatistics, candidateWait: FrameStatistics
}
private func timings() throws -> TimingResult {
    let width=1280, height=720
    let base=try JitterHarness(width:width,height:height,candidate:false)
    let candidate=try JitterHarness(width:width,height:height,candidate:true)
    var bg=[Double](),cg=[Double](),bc=[Double](),cc=[Double](),bw=[Double](),cw=[Double]()
    for index in 0..<130 {
        let pair=index.isMultiple(of:2) ? [(base,false),(candidate,true)] : [(candidate,true),(base,false)]
        for (harness,enabled) in pair {
            let frame=try harness.draw(pattern:trainingPatterns[0],camera:[Float(index)*0.5,0],jitter:jitterSequence[index%4],capture:false)
            if index>=10 {
                if enabled { cg.append(frame.gpuMS); cc.append(frame.encodeMS); cw.append(frame.wallMS) }
                else { bg.append(frame.gpuMS); bc.append(frame.encodeMS); bw.append(frame.wallMS) }
            }
        }
    }
    guard let bgs=FrameStatistics(milliseconds:bg), let cgs=FrameStatistics(milliseconds:cg),
          let bcs=FrameStatistics(milliseconds:bc), let ccs=FrameStatistics(milliseconds:cc),
          let bws=FrameStatistics(milliseconds:bw), let cws=FrameStatistics(milliseconds:cw) else {
        throw JitterError.failed("timing data")
    }
    print(String(format:"1280×720 internal and output, 10 warmup + 120 alternating pairs: no history → candidate GPU p50/p95 %.4f/%.4f → %.4f/%.4f ms; CPU encode %.4f/%.4f → %.4f/%.4f ms; CPU+wait %.4f/%.4f → %.4f/%.4f ms.",
                 bgs.medianMilliseconds,bgs.p95Milliseconds,cgs.medianMilliseconds,cgs.p95Milliseconds,
                 bcs.medianMilliseconds,bcs.p95Milliseconds,ccs.medianMilliseconds,ccs.p95Milliseconds,
                 bws.medianMilliseconds,bws.p95Milliseconds,cws.medianMilliseconds,cws.p95Milliseconds))
    print("Three raw-color/identity/depth histories add 42 logical bytes/pixel: 38,707,200 bytes at 1280×720 before overhead. Each timing harness allocates the same four slots, 74 bytes/pixel of textures plus 28 bytes/pixel of readback buffers; both harnesses are resident.")
    return TimingResult(baseGPU:bgs,candidateGPU:cgs,baseCPU:bcs,candidateCPU:ccs,baseWait:bws,candidateWait:cws)
}

private func checkInvalidInputs() throws {
    func reject(_ operation: () throws -> Void) throws {
        do { try operation() } catch JitterError.failed { return }
        throw JitterError.failed("invalid input was accepted")
    }
    try reject { _ = try JitterHarness(width:127,height:128,candidate:true) }
    try reject { _ = try JitterHarness(width:1408,height:128,candidate:true) }
    try reject { _ = try JitterHarness(width:128,height:721,candidate:true) }
    let harness=try JitterHarness(width:128,height:128,candidate:true)
    try reject { _ = try harness.draw(pattern:trainingPatterns[0],camera:[.nan,0],jitter:.zero) }
    try reject { _ = try harness.draw(pattern:trainingPatterns[0],camera:.zero,jitter:[0.5,0]) }
    try reject { _ = try harness.draw(pattern:trainingPatterns[0],camera:.zero,jitter:.zero,occluder:[0,0,-1,4]) }
    _ = try harness.draw(pattern:trainingPatterns[0],camera:.zero,jitter:jitterSequence[0])
    _ = try harness.draw(pattern:trainingPatterns[0],camera:[0.5,0],jitter:jitterSequence[1])
    let materialChange=try harness.draw(pattern:trainingPatterns[1],camera:[1,0],jitter:jitterSequence[2])
    guard materialChange.current==materialChange.output, materialChange.contribution.allSatisfy({$0==0}) else {
        throw JitterError.failed("changed synthetic material reused stale history")
    }
    print("Invalid dimensions, nonfinite camera, out-of-pixel jitter and invalid occluder rejected; a material change clears history.")
}

func runJitterReference(evidenceDirectory: URL? = nil) throws {
    let patterns=trainingPatterns+holdoutPatterns
    let names=patterns.map { "\($0.name).bin" } + ["occlusion.bin","cut-current.rgba16f","cut-output.rgba16f","cut-contribution.r16u","manifest.json"]
    if let dir=evidenceDirectory {
        var isDirectory: ObjCBool=false
        guard dir.path.utf8.count<=4096, FileManager.default.fileExists(atPath:dir.path,isDirectory:&isDirectory),
              isDirectory.boolValue, names.allSatisfy({!FileManager.default.fileExists(atPath:dir.appendingPathComponent($0).path)}) else {
            throw JitterError.failed("evidence directory must exist and output names must be unused")
        }
    }
    try checkInvalidInputs()
    var records=[[String:Any]]()
    for (index,pattern) in patterns.enumerated() {
        let convergence=try checkConvergence(pattern)
        let trial=try runTrial(pattern,retainTrace:evidenceDirectory != nil)
        let wins=trial.frameRMS.filter {$0[2]<min($0[0],$0[1])}.count
        if index>=trainingPatterns.count {
            guard trial.resolvedRMS < min(trial.centerRMS,trial.jitterRMS)*0.90,
                  trial.resolvedChange < min(trial.centerChange,trial.jitterChange)*0.90,
                  wins==trial.frameRMS.count else { throw JitterError.failed("holdout did not improve: \(pattern.name)") }
        }
        var record:[String:Any]=[:]
        record["name"]=pattern.name; record["frequency"]=[pattern.x,pattern.y]; record["phase"]=[pattern.phaseX,pattern.phaseY]
        record["effectiveFrequency"]=[Double(Float(pattern.x)),Double(Float(pattern.y))]
        record["effectivePhase"]=[Double(Float(pattern.phaseX)),Double(Float(pattern.phaseY))]
        record["samples"]=trial.samples; record["contributing"]=trial.contributing; record["changed"]=trial.changed
        record["pointBoundaryTies"]=trial.boundaryTies
        record["centerRMS"]=trial.centerRMS; record["jitterRMS"]=trial.jitterRMS; record["resolvedRMS"]=trial.resolvedRMS
        record["centerErrorChange"]=trial.centerChange; record["jitterErrorChange"]=trial.jitterChange
        record["resolvedErrorChange"]=trial.resolvedChange; record["frameRMS"]=trial.frameRMS; record["convergenceRMS"]=convergence
        records.append(record)
        if let dir=evidenceDirectory { try trial.trace.write(to:dir.appendingPathComponent("\(pattern.name).bin"),options:.withoutOverwriting) }
    }
    let occlusion=try occlusionAndCut(retainTrace:evidenceDirectory != nil)
    let timing=try timings()
    if let dir=evidenceDirectory {
        let outputs:[(String,Data)]=[("occlusion.bin",occlusion.trace),("cut-current.rgba16f",occlusion.cut.current),
            ("cut-output.rgba16f",occlusion.cut.output),("cut-contribution.r16u",occlusion.cut.contribution)]
        for (name,data) in outputs { try data.write(to:dir.appendingPathComponent(name),options:.withoutOverwriting) }
        var manifest:[String:Any]=[:]
        manifest["internalRenderSize"]=[128,128]; manifest["resolvedOutputSize"]=[128,128]
        manifest["displayOutput"]="none"; manifest["frames"]=24; manifest["measuredFrames"]=Array(4...23)
        manifest["cameraStepPixels"]=[0.5,0]; manifest["jitter"]=[[-0.25,-0.25],[-0.25,0.25],[0.25,-0.25],[0.25,0.25]]
        manifest["historyFrames"]=3; manifest["traceFrameBytes"]=128*128*32
        manifest["frozenMetalSourceSHA256"]="9445b463cd1d5a6c0c3ed1c6656dee5458ebf7b87264626c45310220b0359182"
        manifest["traceLayout"]=["center RGBA16Float","current RGBA16Float","output RGBA16Float","identity R16Uint","contribution R16Uint","analytic reference R32Float"]
        manifest["traceByteOrder"]="little-endian"; manifest["patterns"]=records
        manifest["occlusionFrames"]=occluderPositions.count; manifest["occluderPositionsX"]=occluderPositions
        manifest["occluderYWidthHeight"]=[40,18,48]; manifest["occlusionFrameBytes"]=128*128*20
        manifest["occlusionLayout"]=["current RGBA16Float","output RGBA16Float","identity R16Uint","contribution R16Uint"]
        manifest["revealedRejected"]=occlusion.revealed; manifest["coveredRejected"]=occlusion.covered; manifest["invalidCopied"]=occlusion.invalidCopied
        manifest["timingInternalRenderSize"]=[1280,720]; manifest["timingResolvedOutputSize"]=[1280,720]
        manifest["extraHistoryBytesPerPixel"]=42; manifest["extraHistoryBytesAt1280x720"]=38_707_200
        manifest["textureBytesPerHarnessAt1280x720"]=68_198_400; manifest["readbackBytesPerHarnessAt1280x720"]=25_804_800
        manifest["baselineGPUms"]=[timing.baseGPU.medianMilliseconds,timing.baseGPU.p95Milliseconds]
        manifest["candidateGPUms"]=[timing.candidateGPU.medianMilliseconds,timing.candidateGPU.p95Milliseconds]
        let json=try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys])
        try json.write(to:dir.appendingPathComponent("manifest.json"),options:.withoutOverwriting)
    }
    print("Analytic-plane jitter reference passed only its bounded synthetic controls; it is not StreetRenderer, production TAA, MetalFX, or a presentation result.")
}
