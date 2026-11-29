import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum StreetTemporalError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let s): "Street temporal reference failed: \(s)" } }
}
private let streetShifts: [SIMD2<Float>] = [[-0.25,-0.25],[-0.25,0.25],[0.25,-0.25],[0.25,0.25]]
private struct StreetTemporalFrame {
    let raw: Data, output: Data, motion: Data, identity: Data, contribution: Data
    let metadata: StreetMotionFrame?
    let gpuMS: Double, cpuMS: Double, wallMS: Double
}
private struct StreetTemporalTargets {
    let width: Int, height: Int
    let color: any MTLTexture, depth: any MTLTexture, history: any MTLTexture
    let output: any MTLTexture, contribution: any MTLTexture
    let rawBuffer: any MTLBuffer, outputBuffer: any MTLBuffer, motionBuffer: any MTLBuffer
    let identityBuffer: any MTLBuffer, contributionBuffer: any MTLBuffer
}

// One previous raw frame only. This is a serial, benchmark-owned reference,
// not a runtime temporal renderer, upscaler or consumer API.
private final class StreetTemporalHarness {
    let renderer: StreetRenderer, probe: StreetMotionDiagnostic
    private var targets: StreetTemporalTargets
    private let pipeline: any MTLComputePipelineState
    private let enabled: Bool
    private var ready = false

    init(layout: StreetLayout, material: StreetFrontageMaterial, width: Int = 128, height: Int = 128,
         enabled: Bool) throws {
        guard (128...1280).contains(width), width.isMultiple(of: 128), (1...720).contains(height) else {
            throw StreetTemporalError.failed("invalid target size")
        }
        guard let device=MTLCreateSystemDefaultDevice() else { throw StreetTemporalError.failed("Metal device unavailable") }
        try Self.checkBudget(device,width:width,height:height)
        renderer = try StreetRenderer(device:device,color: ToneMapPass.sceneFormat, layout: layout, frontageMaterial: material,
                                      enableMotionDiagnostics: true)
        probe = try renderer.makeMotionDiagnostic(width: width, height: height, validateStaticHistory: true,
                                                   historySampling: .conservativeSubpixel)
        targets = try Self.allocate(renderer.device, width: width, height: height)
        self.enabled = enabled
        let shader = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void street_temporal(texture2d<half,access::read> current [[texture(0)]],
                texture2d<float,access::read> motion [[texture(1)]], texture2d<half,access::read> prior [[texture(2)]],
                texture2d<half,access::write> output [[texture(3)]], texture2d<uint,access::write> used [[texture(4)]],
                constant float4 *u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            int2 size=int2(u[0].xy); if (any(id>=uint2(size))) return;
            half4 now=current.read(id); float4 v=motion.read(id);
            if (u[1].x<0.5f || u[1].y<0.5f || v.z!=1.0f || v.w!=1.0f || !all(isfinite(v)) || !all(isfinite(float4(now)))) {
                output.write(now,id); used.write(uint4(0),id); return;
            }
            float2 samplePosition=float2(id)+v.xy;
            float2 target=samplePosition+u[0].zw;
            int2 q=int2(floor(target+0.5f)), first=int2(floor(samplePosition));
            // The diagnostic checked depth at these four centers; all 16
            // surrounding identities were also required to match.
            if (any(q<0) || any(q>=size) || any(q<first) || any(q>first+1)) {
                output.write(now,id); used.write(uint4(0),id); return;
            }
            float2 oldOffset=float2(q)-target, currentOffset=-u[0].zw;
            if (any(abs(oldOffset)>=0.5f) || all((oldOffset>=0.0f)==(currentOffset>=0.0f))) {
                output.write(now,id); used.write(uint4(0),id); return;
            }
            half4 old=prior.read(uint2(q));
            if (!all(isfinite(float4(old)))) { output.write(now,id); used.write(uint4(0),id); return; }
            output.write(half4(half3((float3(now.rgb)+float3(old.rgb))*0.5f),now.a),id);
            used.write(uint4(1),id);
        }
        """
        let library = try renderer.device.makeLibrary(source: shader, options: nil)
        guard let function = library.makeFunction(name: "street_temporal") else { throw StreetTemporalError.failed("compute function") }
        pipeline = try renderer.device.makeComputePipelineState(function: function)
    }
    private static func checkBudget(_ device: any MTLDevice, width: Int, height: Int) throws {
        guard (128...1280).contains(width), width.isMultiple(of: 128), (1...720).contains(height) else {
            throw StreetTemporalError.failed("invalid target size")
        }
        // 58 texture bytes/pixel including the diagnostic, plus 36 readback bytes.
        let estimate = UInt64(width*height*94), recommendation = device.recommendedMaxWorkingSetSize
        guard estimate <= 128*1024*1024, UInt64(width*height*16) <= device.maxBufferLength,
              recommendation == 0 || estimate <= recommendation/4 else { throw StreetTemporalError.failed("resource budget") }
    }
    private static func allocate(_ device: any MTLDevice, width: Int, height: Int) throws -> StreetTemporalTargets {
        try checkBudget(device,width:width,height:height)
        func texture(_ format: MTLPixelFormat, usage: MTLTextureUsage) throws -> any MTLTexture {
            let d=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:width,height:height,mipmapped:false)
            d.usage=usage; d.storageMode = .private; d.hazardTrackingMode = .tracked
            guard let t=device.makeTexture(descriptor:d) else { throw StreetTemporalError.failed("texture allocation") }
            return t
        }
        func buffer(_ bytes: Int) throws -> any MTLBuffer {
            guard let b=device.makeBuffer(length:width*height*bytes,options:.storageModeShared) else { throw StreetTemporalError.failed("readback allocation") }
            return b
        }
        return try StreetTemporalTargets(width:width,height:height,color:texture(.rgba16Float,usage:[.renderTarget,.shaderRead]),
            depth:texture(StreetRenderer.depthFormat,usage:.renderTarget),history:texture(.rgba16Float,usage:.shaderRead),
            output:texture(.rgba16Float,usage:.shaderWrite),contribution:texture(.r16Uint,usage:.shaderWrite),
            rawBuffer:buffer(8),outputBuffer:buffer(8),motionBuffer:buffer(16),identityBuffer:buffer(2),contributionBuffer:buffer(2))
    }
    func cut() { probe.cameraCut(); ready = false }
    func resize(width: Int, height: Int) throws {
        let next = try Self.allocate(renderer.device,width:width,height:height)
        try probe.resize(width:width,height:height)
        targets = next; ready = false
    }
    func draw(_ scene: SceneSnapshot, shift: SIMD2<Float>, capture: Bool = true, usePublicPath: Bool = false) throws -> StreetTemporalFrame {
        guard !usePublicPath || shift == .zero else { throw StreetTemporalError.failed("public path cannot apply a shift") }
        let start=ProcessInfo.processInfo.systemUptime, t=targets
        guard let command=renderer.queue.makeCommandBuffer() else { throw StreetTemporalError.failed("command") }
        let pass=MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture=t.color; pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store; pass.colorAttachments[0].clearColor=StreetRenderer.sky
        pass.depthAttachment.texture=t.depth; pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare; pass.depthAttachment.clearDepth=1
        let aspect=Float(t.width)/Float(t.height)
        let encoded = usePublicPath
            ? renderer.encode(scene:scene,aspect:aspect,pass:pass,command:command,motionDiagnostic:probe)
            : renderer.encodeJitterReference(scene:scene,aspect:aspect,pass:pass,command:command,motionDiagnostic:probe,rasterShiftPixels:shift)
        guard encoded else { ready=false; throw StreetTemporalError.failed("street render encode") }
        guard let compute=command.makeComputeCommandEncoder() else { ready=false; throw StreetTemporalError.failed("compute encoder") }
        compute.setComputePipelineState(pipeline); compute.setTexture(t.color,index:0); compute.setTexture(probe.texture,index:1)
        compute.setTexture(t.history,index:2); compute.setTexture(t.output,index:3); compute.setTexture(t.contribution,index:4)
        let uniforms:[SIMD4<Float>]=[[Float(t.width),Float(t.height),shift.x,shift.y],[ready ? 1:0,enabled ? 1:0,0,0]]
        uniforms.withUnsafeBytes { compute.setBytes($0.baseAddress!,length:$0.count,index:0) }
        compute.dispatchThreads(.init(width:t.width,height:t.height,depth:1),threadsPerThreadgroup:.init(width:8,height:8,depth:1))
        compute.endEncoding()
        guard let blit=command.makeBlitCommandEncoder() else { ready=false; throw StreetTemporalError.failed("blit encoder") }
        let size=MTLSize(width:t.width,height:t.height,depth:1), origin=MTLOrigin(x:0,y:0,z:0)
        if enabled {
            blit.copy(from:t.color,sourceSlice:0,sourceLevel:0,sourceOrigin:origin,sourceSize:size,
                      to:t.history,destinationSlice:0,destinationLevel:0,destinationOrigin:origin)
        }
        if capture {
            func copy(_ texture: any MTLTexture, _ buffer: any MTLBuffer, _ bpp: Int) {
                blit.copy(from:texture,sourceSlice:0,sourceLevel:0,sourceOrigin:origin,sourceSize:size,
                          to:buffer,destinationOffset:0,destinationBytesPerRow:t.width*bpp,destinationBytesPerImage:t.width*t.height*bpp)
            }
            copy(t.color,t.rawBuffer,8); copy(t.output,t.outputBuffer,8); copy(probe.texture,t.motionBuffer,16)
            copy(t.contribution,t.contributionBuffer,2)
        }
        blit.endEncoding()
        let encodedTime=ProcessInfo.processInfo.systemUptime
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed, probe.finishPending() else { ready=false; throw StreetTemporalError.failed("render completion") }
        ready=true
        let wall=(ProcessInfo.processInfo.systemUptime-start)*1000
        var identity=Data()
        if capture {
            guard let source=probe.completedIdentityTexture, let command=renderer.queue.makeCommandBuffer(),
                  let blit=command.makeBlitCommandEncoder() else { throw StreetTemporalError.failed("identity readback") }
            blit.copy(from:source,sourceSlice:0,sourceLevel:0,sourceOrigin:origin,sourceSize:size,
                      to:t.identityBuffer,destinationOffset:0,destinationBytesPerRow:t.width*2,destinationBytesPerImage:t.width*t.height*2)
            blit.endEncoding(); command.commit(); command.waitUntilCompleted()
            guard command.status == .completed else { throw StreetTemporalError.failed("identity completion") }
            identity=Data(bytes:t.identityBuffer.contents(),count:t.width*t.height*2)
        }
        func data(_ b: any MTLBuffer,_ n: Int) -> Data { capture ? Data(bytes:b.contents(),count:t.width*t.height*n) : Data() }
        return StreetTemporalFrame(raw:data(t.rawBuffer,8),output:data(t.outputBuffer,8),motion:data(t.motionBuffer,16),identity:identity,
                                   contribution:data(t.contributionBuffer,2),metadata:probe.completedFrame,
                                   gpuMS:(command.gpuEndTime-command.gpuStartTime)*1000,cpuMS:(encodedTime-start)*1000,wallMS:wall)
    }
}

// Same target size, shader, textures and implicit mip policy for every sample.
// An RGBA32Float ping-pong sum avoids reading every intermediate frame to CPU.
private final class StreetSampleMean {
    let renderer: StreetRenderer, probe: StreetMotionDiagnostic
    let width=128, height=128
    private let color: any MTLTexture, depth: any MTLTexture, sums: [any MTLTexture], result: any MTLBuffer
    private let pipeline: any MTLComputePipelineState
    init(layout: StreetLayout, material: StreetFrontageMaterial) throws {
        renderer=try StreetRenderer(color:ToneMapPass.sceneFormat,layout:layout,frontageMaterial:material,enableMotionDiagnostics:true)
        probe=try renderer.makeMotionDiagnostic(width:width,height:height)
        let device=renderer.device, size=128
        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let d=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:size,height:size,mipmapped:false)
            d.usage=usage; d.storageMode = .private; d.hazardTrackingMode = .tracked
            guard let t=device.makeTexture(descriptor:d) else { throw StreetTemporalError.failed("mean texture") }
            return t
        }
        color=try texture(.rgba16Float,[.renderTarget,.shaderRead]); depth=try texture(StreetRenderer.depthFormat,.renderTarget)
        sums=try [texture(.rgba32Float,[.shaderRead,.shaderWrite]),texture(.rgba32Float,[.shaderRead,.shaderWrite])]
        guard let b=renderer.device.makeBuffer(length:width*height*16,options:.storageModeShared) else { throw StreetTemporalError.failed("mean readback") }
        result=b
        let shader="""
        #include <metal_stdlib>
        using namespace metal;
        kernel void street_mean(texture2d<half,access::read> current [[texture(0)]],
            texture2d<float,access::read> prior [[texture(1)]], texture2d<float,access::write> result [[texture(2)]],
            constant uint &first [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            if (id.x>=128u || id.y>=128u) return;
            float4 value=float4(current.read(id));
            result.write(first==1u ? value : value+prior.read(id),id);
        }
        """
        let library=try renderer.device.makeLibrary(source:shader,options:nil)
        guard let f=library.makeFunction(name:"street_mean") else { throw StreetTemporalError.failed("mean function") }
        pipeline=try renderer.device.makeComputePipelineState(function:f)
    }
    func mean(_ scene: SceneSnapshot, grid: Int) throws -> (Data, StreetMotionFrame) {
        guard [4,8,16].contains(grid) else { throw StreetTemporalError.failed("invalid reference grid") }
        var lastFrame: StreetMotionFrame?
        for i in 0..<(grid*grid) {
            let x=i%grid,y=i/grid
            let shift=SIMD2<Float>((Float(x)+0.5)/Float(grid)-0.5,(Float(y)+0.5)/Float(grid)-0.5)
            guard let command=renderer.queue.makeCommandBuffer() else { throw StreetTemporalError.failed("mean command") }
            let pass=MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture=color; pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store; pass.colorAttachments[0].clearColor=StreetRenderer.sky
            pass.depthAttachment.texture=depth; pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare; pass.depthAttachment.clearDepth=1
            guard renderer.encodeJitterReference(scene:scene,aspect:1,pass:pass,command:command,motionDiagnostic:probe,rasterShiftPixels:shift),
                  let compute=command.makeComputeCommandEncoder() else { throw StreetTemporalError.failed("mean encode") }
            compute.setComputePipelineState(pipeline); compute.setTexture(color,index:0)
            compute.setTexture(sums[1-(i%2)],index:1); compute.setTexture(sums[i%2],index:2)
            var first: UInt32=i==0 ? 1:0
            compute.setBytes(&first,length:MemoryLayout<UInt32>.stride,index:0)
            compute.dispatchThreads(.init(width:width,height:height,depth:1),threadsPerThreadgroup:.init(width:8,height:8,depth:1))
            compute.endEncoding()
            if i==grid*grid-1 {
                guard let blit=command.makeBlitCommandEncoder() else { throw StreetTemporalError.failed("mean blit") }
                blit.copy(from:sums[i%2],sourceSlice:0,sourceLevel:0,sourceOrigin:.init(x:0,y:0,z:0),
                          sourceSize:.init(width:width,height:height,depth:1),to:result,destinationOffset:0,
                          destinationBytesPerRow:width*16,destinationBytesPerImage:width*height*16)
                blit.endEncoding()
            }
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed, probe.finishPending(), let frame=probe.completedFrame else {
                throw StreetTemporalError.failed("mean completion")
            }
            lastFrame=frame
        }
        guard let lastFrame else { throw StreetTemporalError.failed("missing mean frame") }
        return (Data(bytes:result.contents(),count:width*height*16),lastFrame)
    }
}

private func streetHalf(_ data: Data, _ pixel: Int, _ channel: Int) -> Float {
    let i=pixel*8+channel*2
    return Float(Float16(bitPattern:UInt16(data[i]) | UInt16(data[i+1])<<8))
}
private func streetFloat(_ data: Data, _ pixel: Int, _ channel: Int) -> Float {
    let i=pixel*16+channel*4
    let bits=UInt32(data[i]) | UInt32(data[i+1])<<8 | UInt32(data[i+2])<<16 | UInt32(data[i+3])<<24
    return Float(bitPattern:bits)
}
private func streetUInt(_ data: Data, _ pixel: Int) -> UInt16 {
    UInt16(data[pixel*2]) | UInt16(data[pixel*2+1])<<8
}
private func streetRGB(_ data: Data, _ pixel: Int) -> SIMD3<Double> {
    SIMD3(Double(streetHalf(data,pixel,0)),Double(streetHalf(data,pixel,1)),Double(streetHalf(data,pixel,2)))
}
private func streetMeanRGB(_ data: Data, _ pixel: Int, grid: Int) -> SIMD3<Double> {
    let divisor=Double(grid*grid)
    return SIMD3(Double(streetFloat(data,pixel,0))/divisor,Double(streetFloat(data,pixel,1))/divisor,
                 Double(streetFloat(data,pixel,2))/divisor)
}
private func streetSample(_ values: [SIMD3<Double>], _ x: Double, _ y: Double, size: Int) -> SIMD3<Double>? {
    guard x.isFinite,y.isFinite else { return nil }
    let ix=Int(floor(x)),iy=Int(floor(y))
    guard ix>=0,iy>=0,ix+1<size,iy+1<size else { return nil }
    let fx=x-Double(ix),fy=y-Double(iy)
    let top=values[iy*size+ix]*(1-fx)+values[iy*size+ix+1]*fx
    let bottom=values[(iy+1)*size+ix]*(1-fx)+values[(iy+1)*size+ix+1]*fx
    return top*(1-fy)+bottom*fy
}

private func streetFixture(blockX: Int, blockY: Int, heading: Float) throws -> (StreetLayout, StreetFrontageMaterial, SceneSnapshot) {
    var base=[UInt8](), map=[UInt8]()
    for y in 0..<64 { for x in 0..<64 {
        let value: UInt8=((x/blockX+y/blockY)%2==0) ? 230:25
        base += [value,value,value,255]; map += [0,220,0,255]
    }}
    guard let color=SceneMesh.BaseColor(width:64,height:64,rgba:base),
          let data=SceneMesh.LinearTexture(width:64,height:64,rgba:map),
          let factors=SceneMesh.MetallicRoughness(metallic:1,roughness:1),
          let material=StreetFrontageMaterial(buildingIndex:0,baseColor:color,metallicRoughnessMap:data,factors:factors,metersPerTile:2) else {
        throw StreetTemporalError.failed("fixture material")
    }
    let building=Bounds([9,-12],[16,12])
    let layout=StreetLayout(footprint:Bounds([-25,-44],[25,16]),buildings:[building],
                            playerStart:[2,0],carStart:[-20,14],goal:[0,-32])
    var scene=StreetSimulation(layout:layout).snapshot
    scene.player.heading=heading; scene.car.position=[-20,14]
    return (layout,material,scene)
}
private func selectedWall(_ id: Data, size: Int) throws -> UInt16 {
    var counts:[UInt16:Int]=[:]
    for p in 0..<(size*size) {
        let value=streetUInt(id,p)
        if value != 0 && (Int(value)-1)%6==2 { counts[value,default:0]+=1 }
    }
    guard let result=counts.max(by:{$0.value<$1.value})?.key else { throw StreetTemporalError.failed("selected wall unavailable") }
    return result
}
private func meanDifference(_ a: Data, gridA: Int, _ b: Data, gridB: Int,
                            frame: StreetTemporalFrame, wall: UInt16) throws -> (Int,Double) {
    let size=128
    var count=0,error=0.0
    for p in 0..<(size*size) where streetUInt(frame.identity,p)==wall && streetFloat(frame.motion,p,3)==1 {
        let d=streetMeanRGB(a,p,grid:gridA)-streetMeanRGB(b,p,grid:gridB)
        guard d.x.isFinite,d.y.isFinite,d.z.isFinite else { throw StreetTemporalError.failed("non-finite reference") }
        error += simd_dot(d,d); count += 1
    }
    guard count>100 else { throw StreetTemporalError.failed("insufficient convergence coverage \(count)") }
    return (count,sqrt(error/Double(count*3)))
}

private struct StreetTrial {
    let name: String, wallIdentity: UInt16, eligible: Int, used: Int, changed: Int, variationSamples: Int
    let jitterRMS: Double, resolveRMS: Double, jitterChange: Double, resolveChange: Double
    let frameRMS: [[Double]], convergence: [[Double]], trace: Data
    let currentMatrices: [[Float]], referenceMatrices: [[Float]]
    let anchorMotion: SIMD2<Float>?
    let convergenceData: [(String,Data)]
}
private func matrixValues(_ matrix: simd_float4x4) -> [Float] {
    var values=[Float](); values.reserveCapacity(16)
    for column in 0..<4 { for row in 0..<4 { values.append(matrix[column][row]) } }
    return values
}
private func unshift(_ matrix: simd_float4x4, shift: SIMD2<Float>, size: Float) -> simd_float4x4 {
    var undo=matrix_identity_float4x4
    undo.columns.3.x = -2*shift.x/size; undo.columns.3.y = 2*shift.y/size
    return undo*matrix
}
private func matricesMatch(_ frame: StreetMotionFrame?, shift: SIMD2<Float>, _ reference: StreetMotionFrame, grid: Int) -> Bool {
    guard let frame else { return false }
    let last=Float(0.5)-0.5/Float(grid)
    let a=unshift(frame.currentViewProjection,shift:shift,size:128)
    let b=unshift(reference.currentViewProjection,shift:[last,last],size:128)
    for col in 0..<4 { for row in 0..<4 {
        if !a[col][row].isFinite || !b[col][row].isFinite || abs(a[col][row]-b[col][row])>0.00001 { return false }
    }}
    return true
}
private func referenceTraceBudget(size: Int, frames: Int) throws -> Int {
    guard (1...128).contains(size),(1...12).contains(frames) else { throw StreetTemporalError.failed("trace dimensions") }
    let bytes=size*size*frames*52
    guard bytes<=16*1024*1024 else { throw StreetTemporalError.failed("trace budget") }
    return bytes
}
private func runStreetTrial(name: String, blockX: Int, blockY: Int, heading: Float, retainTrace: Bool) throws -> StreetTrial {
    let size=128, frames=12
    let (layout,material,initial)=try streetFixture(blockX:blockX,blockY:blockY,heading:heading)
    let candidate=try StreetTemporalHarness(layout:layout,material:material,enabled:true)
    let baseline=try StreetTemporalHarness(layout:layout,material:material,enabled:false)
    let reference=try StreetSampleMean(layout:layout,material:material)
    let traceBytes=try referenceTraceBudget(size:size,frames:frames)
    var trace=Data(), convergenceData=[(String,Data)]()
    if retainTrace { trace.reserveCapacity(traceBytes) }
    var scene=initial, wall: UInt16?
    var previousErrors: ([SIMD3<Double>],[SIMD3<Double>])?, previousIdentity: Data?, previousShift=SIMD2<Float>.zero
    var eligible=0,used=0,changed=0,variationSamples=0,rawError=0.0,outError=0.0,rawVariation=0.0,outVariation=0.0
    var anchorMotion: SIMD2<Float>?
    var frameRMS=[[Double]](),convergence=[[Double]](),currentMatrices=[[Float]](),referenceMatrices=[[Float]]()
    for index in 0..<frames {
        if index>0 { scene.player.position.y += 0.053309 }
        let shift=streetShifts[index%4]
        let frame=try candidate.draw(scene,shift:shift), control=try baseline.draw(scene,shift:shift)
        guard frame.raw==control.raw,frame.motion==control.motion,frame.identity==control.identity,
              control.raw==control.output,control.contribution.allSatisfy({$0==0}) else {
            throw StreetTemporalError.failed("matched jitter-only controls: \(name)")
        }
        if wall==nil { wall=try selectedWall(frame.identity,size:size) }
        guard let wall,let metadata=frame.metadata else { throw StreetTemporalError.failed("wall identity or camera metadata") }
        if index==0 {
            guard metadata.status == .noPrevious(.initial) else { throw StreetTemporalError.failed("initial camera state") }
        } else {
            guard metadata.status == .paired else { throw StreetTemporalError.failed("unpaired camera state") }
        }
        if name=="front-holdout" && index==1 {
            let anchor=67*size+73
            guard streetUInt(frame.identity,anchor)==wall,streetFloat(frame.motion,anchor,2)==1 else {
                throw StreetTemporalError.failed("original holdout anchor unavailable")
            }
            let x=streetFloat(frame.motion,anchor,0)-previousShift.x+shift.x
            let y=streetFloat(frame.motion,anchor,1)-previousShift.y+shift.y
            guard x.isFinite,y.isFinite,abs(abs(x)-0.5)<0.01,abs(y)<0.01 else {
                throw StreetTemporalError.failed("original holdout displacement \(x),\(y)")
            }
            anchorMotion=[x,y]
        }
        let (g16,refFrame)=try reference.mean(scene,grid:16)
        guard matricesMatch(frame.metadata,shift:shift,refFrame,grid:16) else { throw StreetTemporalError.failed("camera matrix mismatch") }
        currentMatrices.append(matrixValues(metadata.currentViewProjection))
        referenceMatrices.append(matrixValues(refFrame.currentViewProjection))
        if index==3 || index==9 {
            let (g4,f4)=try reference.mean(scene,grid:4), (g8,f8)=try reference.mean(scene,grid:8)
            guard matricesMatch(frame.metadata,shift:shift,f4,grid:4),matricesMatch(frame.metadata,shift:shift,f8,grid:8) else {
                throw StreetTemporalError.failed("reference camera mismatch")
            }
            let a=try meanDifference(g4,gridA:4,g8,gridB:8,frame:frame,wall:wall)
            let b=try meanDifference(g8,gridA:8,g16,gridB:16,frame:frame,wall:wall)
            guard b.1<a.1 else { throw StreetTemporalError.failed("reference did not converge for \(name) at frame \(index): \(a.1),\(b.1)") }
            convergence.append([Double(index),Double(a.0),a.1,b.1])
            if retainTrace { convergenceData.append(("\(name)-\(index)-grid4.rgba32f",g4)); convergenceData.append(("\(name)-\(index)-grid8.rgba32f",g8)) }
        }
        if retainTrace {
            trace.append(frame.raw); trace.append(frame.output); trace.append(frame.motion)
            trace.append(frame.identity); trace.append(frame.contribution); trace.append(g16)
        }
        var errors0=[SIMD3<Double>](),errors1=[SIMD3<Double>]()
        errors0.reserveCapacity(size*size); errors1.reserveCapacity(size*size)
        for p in 0..<(size*size) {
            let r=streetRGB(frame.raw,p),o=streetRGB(frame.output,p),truth=streetMeanRGB(g16,p,grid:16)
            guard r.x.isFinite,r.y.isFinite,r.z.isFinite,o.x.isFinite,o.y.isFinite,o.z.isFinite,
                  truth.x.isFinite,truth.y.isFinite,truth.z.isFinite else { throw StreetTemporalError.failed("non-finite color") }
            errors0.append(r-truth); errors1.append(o-truth)
            let b=streetFloat(frame.motion,p,2),a=streetFloat(frame.motion,p,3),c=streetUInt(frame.contribution,p)
            guard (b==0 || b==1),(a==0 || a==1),a<=b,c<=1 else { throw StreetTemporalError.failed("invalid diagnostic flags") }
            if b != 1 || a != 1 {
                guard c==0,frame.raw[(p*8)..<(p*8+8)]==frame.output[(p*8)..<(p*8+8)] else {
                    throw StreetTemporalError.failed("invalid history blended")
                }
            }
        }
        var per0=0.0,per1=0.0,perCount=0
        if index>=2 {
            for y in 0..<size { for x in 0..<size {
                let p=y*size+x
                guard streetUInt(frame.identity,p)==wall,streetFloat(frame.motion,p,3)==1 else { continue }
                let e0=errors0[p],e1=errors1[p]
                rawError+=simd_dot(e0,e0); outError+=simd_dot(e1,e1); eligible+=1
                per0+=simd_dot(e0,e0); per1+=simd_dot(e1,e1); perCount+=1
                if streetUInt(frame.contribution,p)==1 { used+=1 }
                if frame.raw[(p*8)..<(p*8+8)] != frame.output[(p*8)..<(p*8+8)] { changed+=1 }
                if let old=previousErrors,let oldIDs=previousIdentity {
                    let px=Double(x)+Double(streetFloat(frame.motion,p,0)-previousShift.x+shift.x)
                    let py=Double(y)+Double(streetFloat(frame.motion,p,1)-previousShift.y+shift.y)
                    guard px.isFinite,py.isFinite else { throw StreetTemporalError.failed("non-finite motion") }
                    let ix=Int(floor(px)),iy=Int(floor(py))
                    if ix>=0,iy>=0,ix+1<size,iy+1<size,
                       streetUInt(oldIDs,iy*size+ix)==wall,streetUInt(oldIDs,iy*size+ix+1)==wall,
                       streetUInt(oldIDs,(iy+1)*size+ix)==wall,streetUInt(oldIDs,(iy+1)*size+ix+1)==wall,
                       let eOld0=streetSample(old.0,px,py,size:size),let eOld1=streetSample(old.1,px,py,size:size) {
                        let d0=e0-eOld0,d1=e1-eOld1
                        rawVariation+=abs(d0.x)+abs(d0.y)+abs(d0.z)
                        outVariation+=abs(d1.x)+abs(d1.y)+abs(d1.z)
                        variationSamples+=1
                    }
                }
            }}
            guard perCount>100 else { throw StreetTemporalError.failed("insufficient wall samples at \(name) frame \(index)") }
            frameRMS.append([sqrt(per0/Double(perCount*3)),sqrt(per1/Double(perCount*3))])
        }
        previousErrors=(errors0,errors1); previousIdentity=frame.identity; previousShift=shift
    }
    guard let wall,eligible>1000,used>100,changed>20,variationSamples>1000,convergence.count==2,
          name != "front-holdout" || anchorMotion != nil,
          !retainTrace || trace.count==traceBytes else {
        throw StreetTemporalError.failed("coverage \(name): eligible \(eligible), used \(used), changed \(changed), variation \(variationSamples)")
    }
    let trial=StreetTrial(name:name,wallIdentity:wall,eligible:eligible,used:used,changed:changed,variationSamples:variationSamples,
                          jitterRMS:sqrt(rawError/Double(eligible*3)),resolveRMS:sqrt(outError/Double(eligible*3)),
                          jitterChange:rawVariation/Double(variationSamples*3),resolveChange:outVariation/Double(variationSamples*3),
                          frameRMS:frameRMS,convergence:convergence,trace:trace,currentMatrices:currentMatrices,
                          referenceMatrices:referenceMatrices,anchorMotion:anchorMotion,convergenceData:convergenceData)
    print(String(format:"%@: %d wall samples, history %d, changed %d; jitter-only/resolve RMS %.6f/%.6f; motion-compensated error change %.6f/%.6f (%d samples).",
                 name,eligible,used,changed,trial.jitterRMS,trial.resolveRMS,trial.jitterChange,trial.resolveChange,variationSamples))
    print("\(name) reference convergence [frame, samples, 4→8 RMS, 8→16 RMS]: \(convergence)")
    if let anchorMotion { print("\(name) frame 1 unjittered anchor (73,67) motion: \(anchorMotion.x), \(anchorMotion.y) pixels.") }
    return trial
}

private func checkStreetShiftAndDefault() throws {
    let (layout,material,scene)=try streetFixture(blockX:2,blockY:4,heading:.pi/2)
    let harness=try StreetTemporalHarness(layout:layout,material:material,enabled:true)
    let publicFrame=try harness.draw(scene,shift:.zero,usePublicPath:true)
    harness.cut()
    let zero=try harness.draw(scene,shift:.zero)
    guard publicFrame.raw==zero.raw,zero.raw==zero.output,zero.motion.allSatisfy({$0==0}) else {
        throw StreetTemporalError.failed("zero-shift public-path parity")
    }
    let shifted=try harness.draw(scene,shift:[0.25,-0.25])
    var count=0,maximum: Float=0
    for p in 0..<(128*128) where streetFloat(shifted.motion,p,2)==1 {
        let dx=streetFloat(shifted.motion,p,0),dy=streetFloat(shifted.motion,p,1)
        guard dx.isFinite,dy.isFinite else { throw StreetTemporalError.failed("non-finite shifted motion") }
        maximum=max(maximum,abs(dx+0.25),abs(dy-0.25)); count+=1
    }
    guard count>100,maximum<0.01,shifted.raw != zero.raw else { throw StreetTemporalError.failed("jitter sign or magnitude: \(count), \(maximum)") }
    do {
        _=try harness.draw(scene,shift:[.nan,0])
        throw StreetTemporalError.failed("non-finite shift was accepted")
    } catch StreetTemporalError.failed(let message) where message=="street render encode" { }
    print("Zero-shift public rendering matches byte-for-byte; \(count) static vectors match the expected jitter sign (max error \(maximum) px); non-finite shift rejected.")
}
private struct StreetOcclusion {
    let revealed: Int,covered: Int,copied: Int,trace: Data,cut: StreetTemporalFrame,resize: StreetTemporalFrame
}
private func checkStreetOcclusion(retainTrace: Bool) throws -> StreetOcclusion {
    let size=128, (layout,material,initial)=try streetFixture(blockX:2,blockY:4,heading:.pi/2)
    let candidate=try StreetTemporalHarness(layout:layout,material:material,enabled:true)
    let noCar=try StreetTemporalHarness(layout:layout,material:material,enabled:false)
    let positions: [Float]=[-6,-4,-2,0,2,4,6,100]
    var scene=initial,previous: StreetTemporalFrame?,previousClear: StreetTemporalFrame?
    var revealed=0,covered=0,copied=0,trace=Data()
    if retainTrace { trace.reserveCapacity(positions.count*size*size*38) }
    for (index,z) in positions.enumerated() {
        if index>0 { scene.player.position.y += 0.053309 }
        scene.car.position=[6,z]; var clear=scene; clear.car.position=[-20,14]
        let shift=streetShifts[index%4]
        let frame=try candidate.draw(scene,shift:shift), control=try noCar.draw(clear,shift:shift)
        if retainTrace {
            trace.append(frame.raw); trace.append(frame.output); trace.append(frame.motion)
            trace.append(frame.identity); trace.append(frame.contribution); trace.append(control.identity)
        }
        for p in 0..<(size*size) {
            let b=streetFloat(frame.motion,p,2),a=streetFloat(frame.motion,p,3),use=streetUInt(frame.contribution,p)
            let same=frame.raw[(p*8)..<(p*8+8)]==frame.output[(p*8)..<(p*8+8)]
            if b != 1 || a != 1 {
                guard use==0 && same else { throw StreetTemporalError.failed("occlusion invalid history blended") }
                copied+=1
            }
            let id=streetUInt(frame.identity,p),clearID=streetUInt(control.identity,p)
            if id==0 && clearID != 0 {
                guard b==0,a==0,use==0,same else { throw StreetTemporalError.failed("unsupported car blended") }
                covered+=1
            }
            if let previous,let previousClear,b==1,id != 0 {
                let vx=streetFloat(frame.motion,p,0),vy=streetFloat(frame.motion,p,1)
                guard vx.isFinite,vy.isFinite else { throw StreetTemporalError.failed("occlusion non-finite motion") }
                let x=Int(floor(Float(p%size)+vx+shift.x+0.5)),y=Int(floor(Float(p/size)+vy+shift.y+0.5))
                if (0..<size).contains(x),(0..<size).contains(y) {
                    let q=y*size+x
                    if streetUInt(previous.identity,q)==0 && streetUInt(previousClear.identity,q)==id {
                        guard a==0,use==0,same else { throw StreetTemporalError.failed("moving-camera reveal blended") }
                        revealed+=1
                    }
                }
            }
        }
        previous=frame; previousClear=control
    }
    guard revealed>50,covered>50,copied>1000,!retainTrace || trace.count==positions.count*size*size*38 else {
        throw StreetTemporalError.failed("occlusion coverage \(revealed)/\(covered)/\(copied)")
    }
    candidate.cut()
    let cut=try candidate.draw(scene,shift:streetShifts[0])
    guard cut.raw==cut.output,cut.motion.allSatisfy({$0==0}),cut.contribution.allSatisfy({$0==0}) else {
        throw StreetTemporalError.failed("post-cut history")
    }
    try candidate.resize(width:256,height:128)
    let resize=try candidate.draw(scene,shift:streetShifts[1])
    guard resize.raw==resize.output,resize.motion.allSatisfy({$0==0}),resize.contribution.allSatisfy({$0==0}) else {
        throw StreetTemporalError.failed("post-resize history")
    }
    print("Moving-camera car: \(revealed) newly revealed, \(covered) covered, \(copied) invalid samples copied; first post-cut and post-resize outputs exactly match current.")
    return StreetOcclusion(revealed:revealed,covered:covered,copied:copied,trace:trace,cut:cut,resize:resize)
}
private struct StreetTemporalTiming {
    let baseGPU: FrameStatistics,candidateGPU: FrameStatistics,baseCPU: FrameStatistics,candidateCPU: FrameStatistics
    let baseWait: FrameStatistics,candidateWait: FrameStatistics
}
private func streetTemporalTiming() throws -> StreetTemporalTiming {
    let (layout,material,initial)=try streetFixture(blockX:2,blockY:4,heading:.pi/2)
    let base=try StreetTemporalHarness(layout:layout,material:material,width:1280,height:720,enabled:false)
    let candidate=try StreetTemporalHarness(layout:layout,material:material,width:1280,height:720,enabled:true)
    var bg=[Double](),cg=[Double](),bc=[Double](),cc=[Double](),bw=[Double](),cw=[Double](),scene=initial
    for i in 0..<130 {
        if i>0 { scene.player.position.y += 0.053309 }
        let pair=i.isMultiple(of:2) ? [(base,false),(candidate,true)] : [(candidate,true),(base,false)]
        for (harness,enabled) in pair {
            let frame=try harness.draw(scene,shift:streetShifts[i%4],capture:false)
            if i>=10 {
                if enabled { cg.append(frame.gpuMS); cc.append(frame.cpuMS); cw.append(frame.wallMS) }
                else { bg.append(frame.gpuMS); bc.append(frame.cpuMS); bw.append(frame.wallMS) }
            }
        }
    }
    guard let g0=FrameStatistics(milliseconds:bg),let g1=FrameStatistics(milliseconds:cg),
          let c0=FrameStatistics(milliseconds:bc),let c1=FrameStatistics(milliseconds:cc),
          let w0=FrameStatistics(milliseconds:bw),let w1=FrameStatistics(milliseconds:cw) else { throw StreetTemporalError.failed("timing") }
    print(String(format:"1280×720 internal and output, 10 warmup + 120 alternating pairs: jitter-only → history GPU p50/p95 %.4f/%.4f → %.4f/%.4f ms; CPU encode %.4f/%.4f → %.4f/%.4f ms; CPU+wait %.4f/%.4f → %.4f/%.4f ms.",
                 g0.medianMilliseconds,g0.p95Milliseconds,g1.medianMilliseconds,g1.p95Milliseconds,
                 c0.medianMilliseconds,c0.p95Milliseconds,c1.medianMilliseconds,c1.p95Milliseconds,
                 w0.medianMilliseconds,w0.p95Milliseconds,w1.medianMilliseconds,w1.p95Milliseconds))
    print("Each timing harness allocates 58 logical texture bytes/pixel including diagnostic and 36 readback bytes/pixel; both harnesses are resident. A previous-color, output and contribution target account for 18 texture bytes/pixel.")
    return StreetTemporalTiming(baseGPU:g0,candidateGPU:g1,baseCPU:c0,candidateCPU:c1,baseWait:w0,candidateWait:w1)
}

func runStreetTemporalReference(evidenceDirectory: URL? = nil) throws {
    let prefixes=["front","front-holdout","oblique"]
    let qualityNames=prefixes.map { "\($0)-trace.bin" }
    let convergenceNames=prefixes.flatMap { name in [3,9].flatMap { i in [4,8].map { "\(name)-\(i)-grid\($0).rgba32f" } } }
    let names=qualityNames+convergenceNames+["occlusion.bin","cut-raw.rgba16f","cut-output.rgba16f","cut-motion.rgba32f",
        "cut-contribution.r16u","resize-raw.rgba16f","resize-output.rgba16f","resize-motion.rgba32f","resize-contribution.r16u","manifest.json"]
    if let dir=evidenceDirectory {
        var isDirectory: ObjCBool=false
        guard dir.path.utf8.count<=4096,FileManager.default.fileExists(atPath:dir.path,isDirectory:&isDirectory),
              isDirectory.boolValue,names.allSatisfy({!FileManager.default.fileExists(atPath:dir.appendingPathComponent($0).path)}) else {
            throw StreetTemporalError.failed("evidence directory must exist and output names must be unused")
        }
    }
    try checkStreetShiftAndDefault()
    let front=try runStreetTrial(name:"front",blockX:2,blockY:4,heading:.pi/2,retainTrace:evidenceDirectory != nil)
    let frontHoldout=try runStreetTrial(name:"front-holdout",blockX:3,blockY:5,heading:.pi/2,retainTrace:evidenceDirectory != nil)
    let oblique=try runStreetTrial(name:"oblique",blockX:3,blockY:5,heading:1.15,retainTrace:evidenceDirectory != nil)
    let occlusion=try checkStreetOcclusion(retainTrace:evidenceDirectory != nil)
    let timing=try streetTemporalTiming()
    if let dir=evidenceDirectory {
        for trial in [front,frontHoldout,oblique] {
            try trial.trace.write(to:dir.appendingPathComponent("\(trial.name)-trace.bin"),options:.withoutOverwriting)
            for (name,data) in trial.convergenceData { try data.write(to:dir.appendingPathComponent(name),options:.withoutOverwriting) }
        }
        let outputs:[(String,Data)]=[("occlusion.bin",occlusion.trace),("cut-raw.rgba16f",occlusion.cut.raw),
            ("cut-output.rgba16f",occlusion.cut.output),("cut-motion.rgba32f",occlusion.cut.motion),
            ("cut-contribution.r16u",occlusion.cut.contribution),("resize-raw.rgba16f",occlusion.resize.raw),
            ("resize-output.rgba16f",occlusion.resize.output),("resize-motion.rgba32f",occlusion.resize.motion),
            ("resize-contribution.r16u",occlusion.resize.contribution)]
        for (name,data) in outputs { try data.write(to:dir.appendingPathComponent(name),options:.withoutOverwriting) }
        func record(_ trial: StreetTrial) -> [String:Any] {
            var result:[String:Any]=[:]
            result["wallIdentity"]=trial.wallIdentity; result["eligible"]=trial.eligible; result["used"]=trial.used; result["changed"]=trial.changed
            result["variationSamples"]=trial.variationSamples; result["jitterRMS"]=trial.jitterRMS; result["resolveRMS"]=trial.resolveRMS
            result["jitterErrorChange"]=trial.jitterChange; result["resolveErrorChange"]=trial.resolveChange
            result["frameRMS"]=trial.frameRMS; result["convergence"]=trial.convergence
            result["currentMatricesColumnMajor"]=trial.currentMatrices
            result["referenceLastSampleMatricesColumnMajor"]=trial.referenceMatrices
            if let motion=trial.anchorMotion { result["unjitteredAnchorMotion"]=[motion.x,motion.y] }
            return result
        }
        var manifest:[String:Any]=[:]
        manifest["internalRenderSize"]=[128,128]; manifest["resolvedOutputSize"]=[128,128]; manifest["displayOutput"]="none"
        manifest["frames"]=12; manifest["measuredFrames"]=Array(2...11); manifest["referenceGrid"]=16
        manifest["referencePolicy"]="same target dimensions, renderer, material, texture/mips and implicit sampler; 16×16 raster shifts"
        manifest["rasterShifts"]=[[-0.25,-0.25],[-0.25,0.25],[0.25,-0.25],[0.25,0.25]]
        manifest["frontPatternBlocks"]=[2,4]; manifest["frontHeadingRadians"]=Float.pi/2
        manifest["obliquePatternBlocks"]=[3,5]; manifest["obliqueHeadingRadians"]=1.15
        manifest["cameraMotionMetersPerFrame"]=0.053309; manifest["front"]=record(front)
        manifest["front-holdout"]=record(frontHoldout); manifest["oblique"]=record(oblique)
        manifest["traceFrameBytes"]=128*128*52
        manifest["traceLayout"]=["raw RGBA16Float","output RGBA16Float","motion RGBA32Float","identity R16Uint","contribution R16Uint","reference sum RGBA32Float (divide by 256)"]
        manifest["traceByteOrder"]="little-endian"; manifest["occlusionFrames"]=8; manifest["occlusionFrameBytes"]=128*128*38
        manifest["occlusionLayout"]=["raw RGBA16Float","output RGBA16Float","motion RGBA32Float","identity R16Uint","contribution R16Uint","no-car identity R16Uint"]
        manifest["revealedRejected"]=occlusion.revealed; manifest["coveredRejected"]=occlusion.covered; manifest["invalidCopied"]=occlusion.copied
        manifest["timingInternalRenderSize"]=[1280,720]; manifest["timingResolvedOutputSize"]=[1280,720]
        manifest["textureBytesPerPixelPerHarness"]=58; manifest["readbackBytesPerPixelPerHarness"]=36
        manifest["historyOutputContributionBytesAt1280x720"]=1280*720*18
        manifest["baselineGPUms"]=[timing.baseGPU.medianMilliseconds,timing.baseGPU.p95Milliseconds]
        manifest["candidateGPUms"]=[timing.candidateGPU.medianMilliseconds,timing.candidateGPU.p95Milliseconds]
        manifest["frozenCandidateSHA256"]="e5ee4ff3df318fedf1e012d2b5c4cc357203a86708ec57e358e2231b2b2ac62d"
        let json=try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys])
        try json.write(to:dir.appendingPathComponent("manifest.json"),options:.withoutOverwriting)
    }
    for trial in [front,frontHoldout,oblique] {
        let quality=trial.resolveRMS<trial.jitterRMS ? "lower" : "not lower"
        let stability=trial.resolveChange<trial.jitterChange ? "lower" : "not lower"
        print("\(trial.name): history error is \(quality), and the consecutive error-change proxy is \(stability), than jitter-only.")
    }
    print("Street temporal experiment completed synthetic offscreen checks only; it does not enable production TAA, MetalFX or presentation.")
}
