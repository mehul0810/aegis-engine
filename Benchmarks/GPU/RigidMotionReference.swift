import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum RigidReferenceError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let s): "Rigid motion reference failed: \(s)" } }
}
enum RigidPairStatus: String {
    case newActor, newGeneration, cameraCut, absent, tracked, cameraInvalidated
}
enum RigidSampling: String { case strict, subpixel }
private struct RigidUniform {
    var current: simd_float4x4
    var previous: simd_float4x4
    var viewportAndPair: SIMD4<Float>
}
private struct RigidEyes { var current: SIMD4<Float>, previous: SIMD4<Float> }
private struct RigidPrevious {
    let generation: UInt16
    let parts: [StreetRigidFixturePart]
    let camera: simd_float4x4
}
struct RigidFrame {
    let motion: Data, identity: Data, depth: Data, color: Data
    let status: RigidPairStatus
    let sampling: RigidSampling
    let current: simd_float4x4, previous: simd_float4x4?
    let parts: [StreetRigidFixturePart], previousParts: [StreetRigidFixturePart]?
    let cameraStatus: StreetMotionFrameStatus
    let rasterShift: SIMD2<Float>
    let mainGPUms: Double, passGPUms: Double, passCPUms: Double
}

// The fixed lab car only: IDs belong to a private car-only attachment and the
// caller supplies a bounded generation token. This is not an entity system.
final class RigidMotionHarness {
    let renderer: StreetRenderer, probe: StreetMotionDiagnostic
    let width: Int, height: Int
    private let color: any MTLTexture, depth: [any MTLTexture], identities: [any MTLTexture], motion: any MTLTexture
    private let colorBuffer: any MTLBuffer, depthBuffer: any MTLBuffer, identityBuffer: any MTLBuffer, motionBuffer: any MTLBuffer
    private let vertices: any MTLBuffer, pipeline: any MTLRenderPipelineState, depthState: any MTLDepthStencilState
    private let sampling: RigidSampling
    private let colorBytesPerPixel: Int
    // Benchmark-only access after a successfully completed serial draw.
    var completedColor: any MTLTexture { color }
    var completedDepth: any MTLTexture { depth[1-slot] }
    var completedIdentity: any MTLTexture { identities[1-slot] }
    var completedMotion: any MTLTexture { motion }
    private var slot=0, previous: RigidPrevious?, resetReason: RigidPairStatus = .newActor

    init(layout: StreetLayout, width: Int = 256, height: Int = 256, sampling: RigidSampling = .strict,
         frontageMaterial: StreetFrontageMaterial? = nil, colorFormat: MTLPixelFormat = .bgra8Unorm_srgb,
         staticHistory: Bool = false) throws {
        guard (128...1280).contains(width),width.isMultiple(of:128),(1...720).contains(height),
              (colorFormat == .bgra8Unorm_srgb || colorFormat == .rgba16Float),
              let device=MTLCreateSystemDefaultDevice() else { throw RigidReferenceError.failed("invalid size or Metal unavailable") }
        let colorBytes=colorFormat == .rgba16Float ? 8:4
        let bpp=78+(staticHistory ? 8:0)+(colorBytes == 8 ? 8:0)
        let budget=UInt64(width*height*bpp), working=device.recommendedMaxWorkingSetSize
        guard budget<=128*1024*1024,UInt64(width*height*16)<=device.maxBufferLength,
              working==0 || budget<=working/4 else { throw RigidReferenceError.failed("resource budget") }
        self.width=width; self.height=height; self.sampling=sampling; colorBytesPerPixel=colorBytes
        renderer=try StreetRenderer(device:device,color:colorFormat,layout:layout,frontageMaterial:frontageMaterial,enableMotionDiagnostics:true)
        probe=try renderer.makeMotionDiagnostic(width:width,height:height,validateStaticHistory:staticHistory,
                                                 historySampling:staticHistory ? .conservativeSubpixel : .strictNearest)
        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let d=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:width,height:height,mipmapped:false)
            d.usage=usage; d.storageMode = .private; d.hazardTrackingMode = .tracked
            guard let t=device.makeTexture(descriptor:d) else { throw RigidReferenceError.failed("texture allocation") }
            return t
        }
        func buffer(_ bpp: Int) throws -> any MTLBuffer {
            guard let b=device.makeBuffer(length:width*height*bpp,options:.storageModeShared) else { throw RigidReferenceError.failed("readback allocation") }
            return b
        }
        color=try texture(colorFormat,[.renderTarget,.shaderRead])
        depth=try [texture(.depth32Float,[.renderTarget,.shaderRead]),texture(.depth32Float,[.renderTarget,.shaderRead])]
        identities=try [texture(.r16Uint,[.renderTarget,.shaderRead]),texture(.r16Uint,[.renderTarget,.shaderRead])]
        motion=try texture(.rgba32Float,[.renderTarget,.shaderRead])
        colorBuffer=try buffer(colorBytes); depthBuffer=try buffer(4); identityBuffer=try buffer(2); motionBuffer=try buffer(16)
        let mesh=StreetRenderer.rigidFixtureVertices()
        guard mesh.count==36,MemoryLayout<StreetRigidFixtureVertex>.stride==48,
              MemoryLayout<StreetRigidFixturePart>.stride==48,
              let vertexBuffer=device.makeBuffer(bytes:mesh,length:mesh.count*MemoryLayout<StreetRigidFixtureVertex>.stride) else {
            throw RigidReferenceError.failed("fixture geometry")
        }
        vertices=vertexBuffer
        let source="""
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float4 point; float4 normal; float4 texcoord; };
        struct Instance { float4 originHeading; float4 scaleMaterial; float4 color; };
        struct Uniform { float4x4 current; float4x4 previous; float4 viewportAndPair; };
        struct Varying { float4 position [[position]]; float4 previousClip; uint identity [[flat]]; };
        struct Output { float4 motion [[color(0)]]; uint identity [[color(1)]]; };
        float3 world_point(float3 p, Instance prop) {
            float3 local=p*prop.scaleMaterial.xyz;
            float sn=sin(prop.originHeading.w), cs=cos(prop.originHeading.w);
            return prop.originHeading.xyz+float3(cs*local.x-sn*local.z,local.y,sn*local.x+cs*local.z);
        }
        vertex Varying rigid_fixture_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
             const device Vertex *mesh [[buffer(0)]], const device Instance *current [[buffer(1)]],
             const device Instance *previous [[buffer(2)]], constant Uniform &u [[buffer(3)]]) {
            Varying o; float3 local=mesh[vid].point.xyz;
            o.position=u.current*float4(world_point(local,current[iid]),1.0f);
            o.previousClip=u.previous*float4(world_point(local,previous[iid]),1.0f);
            o.identity=iid*6u+vid/6u+1u; return o;
        }
        fragment Output rigid_fixture_fragment(Varying in [[stage_in]], constant Uniform &u [[buffer(0)]],
             depth2d<float> oldDepth [[texture(0)]], texture2d<uint,access::read> oldIdentity [[texture(1)]]) {
            Output o={float4(0),in.identity}; float4 p=in.previousClip;
            if (u.viewportAndPair.z<0.5f || !all(isfinite(p)) || p.w<=0.0f || p.z<0.0f || p.z>p.w) return o;
            float2 ndc=p.xy/p.w;
            if (any(ndc< -1.0f) || any(ndc>1.0f)) return o;
            float2 prev=float2(ndc.x*0.5f+0.5f,0.5f-ndc.y*0.5f)*u.viewportAndPair.xy;
            if (any(prev<0.0f) || any(prev>=u.viewportAndPair.xy)) return o;
            float2 v=prev-in.position.xy; if (!all(isfinite(v))) return o;
            o.motion=float4(v,1.0f,0.0f);
            float2 cell=floor(prev);
            if (any(abs(prev-(cell+0.5f))>0.125f)) return o;
            int2 q=int2(cell), size=int2(u.viewportAndPair.xy);
            if (any(q<1) || any(q+1>=size)) return o;
            for (int y=-1;y<=1;++y) for (int x=-1;x<=1;++x) {
                if (oldIdentity.read(uint2(q+int2(x,y))).r!=in.identity) return o;
            }
            constexpr sampler nearest(coord::normalized,address::clamp_to_edge,filter::nearest);
            float stored=oldDepth.sample(nearest,(cell+0.5f)/u.viewportAndPair.xy),expected=p.z/p.w;
            if (isfinite(stored) && isfinite(expected) && abs(expected-stored)<=0.00001f) o.motion.a=1.0f;
            return o;
        }
        struct Eyes { float4 current; float4 previous; };
        struct SubpixelVarying {
            float4 position [[position]]; float4 previousClip;
            float3 world; float3 previousWorld; float3 normal; float3 previousNormal; uint identity [[flat]];
        };
        float3 rotate_normal(float3 n, Instance prop) {
            float sn=sin(prop.originHeading.w),cs=cos(prop.originHeading.w);
            return float3(cs*n.x-sn*n.z,n.y,sn*n.x+cs*n.z);
        }
        vertex SubpixelVarying rigid_fixture_subpixel_vertex(uint vid [[vertex_id]],uint iid [[instance_id]],
             const device Vertex *mesh [[buffer(0)]],const device Instance *current [[buffer(1)]],
             const device Instance *previous [[buffer(2)]],constant Uniform &u [[buffer(3)]]) {
            SubpixelVarying o; float3 local=mesh[vid].point.xyz,n=mesh[vid].normal.xyz;
            o.world=world_point(local,current[iid]); o.previousWorld=world_point(local,previous[iid]);
            o.normal=rotate_normal(n,current[iid]); o.previousNormal=rotate_normal(n,previous[iid]);
            o.position=u.current*float4(o.world,1.0f); o.previousClip=u.previous*float4(o.previousWorld,1.0f);
            o.identity=iid*6u+vid/6u+1u; return o;
        }
        fragment Output rigid_fixture_subpixel_fragment(SubpixelVarying in [[stage_in]],constant Uniform &u [[buffer(0)]],
             constant Eyes &eyes [[buffer(1)]],depth2d<float> oldDepth [[texture(0)]],
             texture2d<uint,access::read> oldIdentity [[texture(1)]]) {
            Output o={float4(0),in.identity}; float4 p=in.previousClip;
            if (u.viewportAndPair.z<0.5f || !all(isfinite(p)) || p.w<=0.0f || p.z<0.0f || p.z>p.w) return o;
            float2 ndc=p.xy/p.w;
            if (any(ndc< -1.0f) || any(ndc>1.0f)) return o;
            float2 prev=float2(ndc.x*0.5f+0.5f,0.5f-ndc.y*0.5f)*u.viewportAndPair.xy;
            if (any(prev<0.0f) || any(prev>=u.viewportAndPair.xy)) return o;
            float2 v=prev-in.position.xy; if (!all(isfinite(v))) return o;
            o.motion=float4(v,1.0f,0.0f);
            if (eyes.current.w!=1.0f || eyes.previous.w!=1.0f || !all(isfinite(eyes.current)) || !all(isfinite(eyes.previous)) ||
                !all(isfinite(in.world)) || !all(isfinite(in.previousWorld)) || !all(isfinite(in.normal)) || !all(isfinite(in.previousNormal))) return o;
            float3 a=eyes.current.xyz-in.world,b=eyes.previous.xyz-in.previousWorld;
            float aa=dot(a,a),bb=dot(b,b),nn=dot(in.normal,in.normal),pn=dot(in.previousNormal,in.previousNormal);
            if (!isfinite(aa) || !isfinite(bb) || !isfinite(nn) || !isfinite(pn) || min(min(aa,bb),min(nn,pn))<1e-8f ||
                dot(in.normal*rsqrt(nn),a*rsqrt(aa))<0.15f || dot(in.previousNormal*rsqrt(pn),b*rsqrt(bb))<0.15f) return o;
            float2 samplePosition=prev-0.5f; int2 first=int2(floor(samplePosition)),size=int2(u.viewportAndPair.xy);
            if (any(first<1) || any(first+2>=size)) return o;
            for (int y=-1;y<=2;++y) for (int x=-1;x<=2;++x) {
                if (oldIdentity.read(uint2(first+int2(x,y))).r!=in.identity) return o;
            }
            constexpr sampler nearest(coord::normalized,address::clamp_to_edge,filter::nearest);
            float2 sz=u.viewportAndPair.xy;
            float d00=oldDepth.sample(nearest,(float2(first)+float2(0.5f,0.5f))/sz);
            float d10=oldDepth.sample(nearest,(float2(first)+float2(1.5f,0.5f))/sz);
            float d01=oldDepth.sample(nearest,(float2(first)+float2(0.5f,1.5f))/sz);
            float d11=oldDepth.sample(nearest,(float2(first)+float2(1.5f,1.5f))/sz);
            float4 depths=float4(d00,d10,d01,d11);
            if (!all(isfinite(depths)) || any(depths<0.0f) || any(depths>1.0f) ||
                max(max(d00,d10),max(d01,d11))-min(min(d00,d10),min(d01,d11))>0.00016f ||
                abs((d00+d11)-(d10+d01))>0.000002f) return o;
            float2 t=samplePosition-float2(first);
            float reconstructed=mix(mix(d00,d10,t.x),mix(d01,d11,t.x),t.y),expected=p.z/p.w;
            if (isfinite(expected) && all(abs(depths-expected)<=0.00014f) && abs(expected-reconstructed)<=0.00001f) o.motion.a=1.0f;
            return o;
        }
        """
        let library=try device.makeLibrary(source:source,options:nil)
        let vertexName=sampling == .strict ? "rigid_fixture_vertex" : "rigid_fixture_subpixel_vertex"
        let fragmentName=sampling == .strict ? "rigid_fixture_fragment" : "rigid_fixture_subpixel_fragment"
        guard let v=library.makeFunction(name:vertexName),let f=library.makeFunction(name:fragmentName) else {
            throw RigidReferenceError.failed("shader functions")
        }
        let descriptor=MTLRenderPipelineDescriptor()
        descriptor.vertexFunction=v; descriptor.fragmentFunction=f
        descriptor.colorAttachments[0].pixelFormat = .rgba32Float
        descriptor.colorAttachments[1].pixelFormat = .r16Uint
        descriptor.depthAttachmentPixelFormat = .depth32Float
        pipeline=try device.makeRenderPipelineState(descriptor:descriptor)
        let d=MTLDepthStencilDescriptor(); d.depthCompareFunction = .equal; d.isDepthWriteEnabled=false
        guard let state=device.makeDepthStencilState(descriptor:d) else { throw RigidReferenceError.failed("depth state") }
        depthState=state
    }
    func cut() { probe.cameraCut(); previous=nil; resetReason = .cameraCut }

    // Test-only fault injection, bounded to the 256×256 fixture. These writes
    // deliberately corrupt prior attachments to exercise rejection controls.
    func replacePreviousIdentity(_ data: Data) throws {
        guard width==256,height==256,previous != nil,data.count==width*height*2,
              let buffer=data.withUnsafeBytes({ raw -> (any MTLBuffer)? in
                  guard let base=raw.baseAddress else { return nil }
                  return renderer.device.makeBuffer(bytes:base,length:raw.count,options:.storageModeShared)
              }),let command=renderer.queue.makeCommandBuffer(),let blit=command.makeBlitCommandEncoder() else {
            throw RigidReferenceError.failed("identity fault injection resources")
        }
        blit.copy(from:buffer,sourceOffset:0,sourceBytesPerRow:width*2,sourceBytesPerImage:width*height*2,
                  sourceSize:.init(width:width,height:height,depth:1),to:identities[1-slot],
                  destinationSlice:0,destinationLevel:0,destinationOrigin:.init(x:0,y:0,z:0))
        blit.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw RigidReferenceError.failed("identity fault injection completion") }
    }
    func perturbPreviousDepth() throws -> Data {
        guard width==256,height==256,previous != nil else { throw RigidReferenceError.failed("depth fault injection size or state") }
        let d=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.depth32Float,width:width,height:height,mipmapped:false)
        d.storageMode = .private; d.usage=[.renderTarget,.shaderRead]
        guard let saved=renderer.device.makeTexture(descriptor:d),let command=renderer.queue.makeCommandBuffer(),
              let copy=command.makeBlitCommandEncoder() else { throw RigidReferenceError.failed("depth fault injection resources") }
        let priorDepth=depth[1-slot],origin=MTLOrigin(x:0,y:0,z:0),size=MTLSize(width:width,height:height,depth:1)
        copy.copy(from:priorDepth,sourceSlice:0,sourceLevel:0,sourceOrigin:origin,sourceSize:size,
                  to:saved,destinationSlice:0,destinationLevel:0,destinationOrigin:origin)
        copy.endEncoding()
        let source="""
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 fault_vertex(uint i [[vertex_id]]) {
            constexpr float2 triangle[]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(triangle[i],0,1);
        }
        struct DepthOut { float value [[depth(any)]]; };
        fragment DepthOut fault_fragment(float4 p [[position]],depth2d<float> source [[texture(0)]]) {
            constexpr sampler nearest(coord::normalized,address::clamp_to_edge,filter::nearest);
            float2 size=float2(source.get_width(),source.get_height());
            float depth=source.sample(nearest,(floor(p.xy)+0.5f)/size);
            float offset=(int(p.x)&1)==0 ? 0.0002f : -0.0002f;
            return { clamp(depth+offset,0.0f,1.0f) };
        }
        """
        let library=try renderer.device.makeLibrary(source:source,options:nil),descriptor=MTLRenderPipelineDescriptor()
        descriptor.vertexFunction=library.makeFunction(name:"fault_vertex"); descriptor.fragmentFunction=library.makeFunction(name:"fault_fragment")
        descriptor.depthAttachmentPixelFormat = .depth32Float
        let faultPipeline=try renderer.device.makeRenderPipelineState(descriptor:descriptor)
        let stateDescriptor=MTLDepthStencilDescriptor(); stateDescriptor.depthCompareFunction = .always; stateDescriptor.isDepthWriteEnabled=true
        guard let state=renderer.device.makeDepthStencilState(descriptor:stateDescriptor) else { throw RigidReferenceError.failed("depth fault state") }
        let pass=MTLRenderPassDescriptor(); pass.depthAttachment.texture=priorDepth
        pass.depthAttachment.loadAction = .dontCare; pass.depthAttachment.storeAction = .store
        guard let draw=command.makeRenderCommandEncoder(descriptor:pass) else { throw RigidReferenceError.failed("depth fault encoder") }
        draw.setRenderPipelineState(faultPipeline); draw.setDepthStencilState(state); draw.setFragmentTexture(saved,index:0)
        draw.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3); draw.endEncoding()
        guard let read=command.makeBlitCommandEncoder() else { throw RigidReferenceError.failed("depth fault readback") }
        read.copy(from:priorDepth,sourceSlice:0,sourceLevel:0,sourceOrigin:origin,sourceSize:size,to:depthBuffer,destinationOffset:0,
                  destinationBytesPerRow:width*4,destinationBytesPerImage:width*height*4)
        read.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw RigidReferenceError.failed("depth fault injection completion") }
        return Data(bytes:depthBuffer.contents(),count:width*height*4)
    }

    func draw(_ scene: SceneSnapshot, generation: UInt16?, capture: Bool = true,
              rasterShift: SIMD2<Float>? = nil) throws -> RigidFrame {
        guard generation != 0,let parts=StreetRenderer.rigidFixtureCarParts(scene),
              parts.count==StreetRigidFixture.partCount else { throw RigidReferenceError.failed("invalid fixture identity or pose") }
        guard let main=renderer.queue.makeCommandBuffer() else { throw RigidReferenceError.failed("main command") }
        let pass=MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture=color; pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store; pass.colorAttachments[0].clearColor=StreetRenderer.sky
        pass.depthAttachment.texture=depth[slot]; pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store; pass.depthAttachment.clearDepth=1
        let renderEncoded: Bool
        if let rasterShift {
            renderEncoded=renderer.encodeJitterReference(scene:scene,aspect:Float(width)/Float(height),pass:pass,
                                                    command:main,motionDiagnostic:probe,rasterShiftPixels:rasterShift)
        } else {
            renderEncoded=renderer.encode(scene:scene,aspect:Float(width)/Float(height),pass:pass,command:main,motionDiagnostic:probe)
        }
        guard renderEncoded else {
            previous=nil; probe.cameraCut(); throw RigidReferenceError.failed("main encode")
        }
        main.commit(); main.waitUntilCompleted()
        guard main.status == .completed,probe.finishPending(),let camera=probe.completedFrame else {
            previous=nil; probe.cameraCut(); throw RigidReferenceError.failed("main completion")
        }
        let status: RigidPairStatus
        if generation == nil { status = .absent }
        else if let previous,previous.generation != generation! { status = .newGeneration }
        else if previous == nil { status = resetReason }
        else if camera.status != .paired { status = .cameraInvalidated }
        else { status = .tracked }
        let paired=status == .tracked
        if paired {
            guard let old=previous,let previousCamera=camera.previousViewProjection,
                  matrixClose(previousCamera,old.camera) else {
                previous=nil; probe.cameraCut(); throw RigidReferenceError.failed("camera and actor history diverged")
            }
        }
        let previousParts=paired ? previous!.parts : parts
        var uniform=RigidUniform(current:camera.currentViewProjection,previous:paired ? previous!.camera : camera.currentViewProjection,
                                 viewportAndPair:[Float(width),Float(height),paired ? 1:0,0])
        let start=ProcessInfo.processInfo.systemUptime
        guard let command=renderer.queue.makeCommandBuffer() else { previous=nil; throw RigidReferenceError.failed("rigid command") }
        let rigidPass=MTLRenderPassDescriptor()
        rigidPass.colorAttachments[0].texture=motion; rigidPass.colorAttachments[0].loadAction = .clear
        rigidPass.colorAttachments[0].storeAction = .store; rigidPass.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,0)
        rigidPass.colorAttachments[1].texture=identities[slot]; rigidPass.colorAttachments[1].loadAction = .clear
        rigidPass.colorAttachments[1].storeAction = .store; rigidPass.colorAttachments[1].clearColor=MTLClearColorMake(0,0,0,0)
        rigidPass.depthAttachment.texture=depth[slot]; rigidPass.depthAttachment.loadAction = .load
        rigidPass.depthAttachment.storeAction = .store
        guard let encoder=command.makeRenderCommandEncoder(descriptor:rigidPass) else { previous=nil; throw RigidReferenceError.failed("rigid encoder") }
        encoder.setRenderPipelineState(pipeline); encoder.setDepthStencilState(depthState)
        encoder.setVertexBuffer(vertices,offset:0,index:0)
        parts.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!,length:$0.count,index:1) }
        previousParts.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!,length:$0.count,index:2) }
        encoder.setVertexBytes(&uniform,length:MemoryLayout<RigidUniform>.stride,index:3)
        encoder.setFragmentBytes(&uniform,length:MemoryLayout<RigidUniform>.stride,index:0)
        if sampling == .subpixel {
            var eyes=RigidEyes(current:rigidEye(camera.currentViewProjection),previous:paired ? rigidEye(previous!.camera) : .zero)
            encoder.setFragmentBytes(&eyes,length:MemoryLayout<RigidEyes>.stride,index:1)
        }
        encoder.setFragmentTexture(depth[1-slot],index:0); encoder.setFragmentTexture(identities[1-slot],index:1)
        if generation != nil { encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:36,instanceCount:StreetRigidFixture.partCount) }
        encoder.endEncoding()
        if capture {
            guard let blit=command.makeBlitCommandEncoder() else { previous=nil; throw RigidReferenceError.failed("readback encoder") }
            let size=MTLSize(width:width,height:height,depth:1),origin=MTLOrigin(x:0,y:0,z:0)
            func copy(_ t: any MTLTexture,_ b: any MTLBuffer,_ bpp: Int) {
                blit.copy(from:t,sourceSlice:0,sourceLevel:0,sourceOrigin:origin,sourceSize:size,to:b,destinationOffset:0,
                          destinationBytesPerRow:width*bpp,destinationBytesPerImage:width*height*bpp)
            }
            copy(color,colorBuffer,colorBytesPerPixel); copy(depth[slot],depthBuffer,4); copy(identities[slot],identityBuffer,2); copy(motion,motionBuffer,16)
            blit.endEncoding()
        }
        let encoded=ProcessInfo.processInfo.systemUptime
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { previous=nil; probe.cameraCut(); throw RigidReferenceError.failed("rigid pass completion") }
        let output=RigidFrame(motion:capture ? Data(bytes:motionBuffer.contents(),count:width*height*16) : Data(),
            identity:capture ? Data(bytes:identityBuffer.contents(),count:width*height*2) : Data(),
            depth:capture ? Data(bytes:depthBuffer.contents(),count:width*height*4) : Data(),
            color:capture ? Data(bytes:colorBuffer.contents(),count:width*height*colorBytesPerPixel) : Data(),status:status,sampling:sampling,
            current:camera.currentViewProjection,previous:paired ? previous!.camera : nil,parts:parts,
            previousParts:paired ? previous!.parts : nil,cameraStatus:camera.status,rasterShift:rasterShift ?? .zero,
            mainGPUms:(main.gpuEndTime-main.gpuStartTime)*1000,passGPUms:(command.gpuEndTime-command.gpuStartTime)*1000,
            passCPUms:(encoded-start)*1000)
        if let generation { previous=RigidPrevious(generation:generation,parts:parts,camera:camera.currentViewProjection); resetReason = .newActor }
        else { previous=nil; resetReason = .newActor }
        slot=1-slot
        return output
    }
}
private func matrixClose(_ a: simd_float4x4,_ b: simd_float4x4) -> Bool {
    for x in 0..<4 { for y in 0..<4 { if abs(a[x][y]-b[x][y])>0.000001 { return false } } }
    return true
}
private func rigidEye(_ m: simd_float4x4) -> SIMD4<Float> {
    let h=simd_inverse(m)*SIMD4<Float>(0,0,1,0)
    guard h.x.isFinite,h.y.isFinite,h.z.isFinite,h.w.isFinite,abs(h.w)>1e-8 else { return .zero }
    let p=SIMD3(h.x,h.y,h.z)/h.w
    guard p.x.isFinite,p.y.isFinite,p.z.isFinite else { return .zero }
    return SIMD4(p,1)
}
private func rigidFloat(_ data: Data,_ pixel: Int,_ channel: Int = 0,_ stride: Int = 4) -> Float {
    let i=pixel*stride+channel*4
    let bits=UInt32(data[i]) | UInt32(data[i+1])<<8 | UInt32(data[i+2])<<16 | UInt32(data[i+3])<<24
    return Float(bitPattern:bits)
}
private func rigidID(_ data: Data,_ pixel: Int) -> UInt16 { UInt16(data[pixel*2]) | UInt16(data[pixel*2+1])<<8 }

private func rigidScene() -> (StreetLayout,SceneSnapshot) {
    let layout=StreetLayout(footprint:Bounds([-25,-44],[25,16]),buildings:[Bounds([9,-12],[16,12])],
                            playerStart:[2,0],carStart:[6,0],goal:[0,-32])
    var scene=StreetSimulation(layout:layout).snapshot
    scene.player.heading = .pi/2
    return (layout,scene)
}
struct RigidOracle {
    var pixels=0, projected=0, visible=0, independentlyVerified=0, roundingAmbiguous=0, mismatchedIdentity=0, outside=0, grazingRejected=0
    var wrongNeighborhood=0, cancellationRejected=0
    var maxPixelError=0.0, maxFaceError=0.0, sumPixelError=0.0
}
private func doubleMatrix(_ m: simd_float4x4) -> simd_double4x4 {
    func v(_ x: SIMD4<Float>) -> SIMD4<Double> { [Double(x.x),Double(x.y),Double(x.z),Double(x.w)] }
    return simd_double4x4(columns:(v(m.columns.0),v(m.columns.1),v(m.columns.2),v(m.columns.3)))
}
private func rigidWorld(_ local: SIMD3<Double>, _ part: StreetRigidFixturePart) -> SIMD3<Double> {
    let o=part.originHeading,s=part.scaleMaterial,theta=Double(o.w),sn=sin(theta),cs=cos(theta)
    let x=local.x*Double(s.x),y=local.y*Double(s.y),z=local.z*Double(s.z)
    return [Double(o.x)+cs*x-sn*z,Double(o.y)+y,Double(o.z)+sn*x+cs*z]
}
private func rigidLocal(_ world: SIMD3<Double>, _ part: StreetRigidFixturePart) -> SIMD3<Double> {
    let o=part.originHeading,s=part.scaleMaterial,theta=Double(o.w),sn=sin(theta),cs=cos(theta)
    let x=world.x-Double(o.x),y=world.y-Double(o.y),z=world.z-Double(o.z)
    return [(cs*x+sn*z)/Double(s.x),y/Double(s.y),(-sn*x+cs*z)/Double(s.z)]
}
private func rigidNormal(_ face: Int,_ part: StreetRigidFixturePart) -> SIMD3<Double> {
    let normals: [SIMD3<Double>]=[[0,0,-1],[0,0,1],[-1,0,0],[1,0,0],[0,1,0],[0,-1,0]]
    let n=normals[face],angle=Double(part.originHeading.w),sn=sin(angle),cs=cos(angle)
    return [cs*n.x-sn*n.z,n.y,sn*n.x+cs*n.z]
}
func independentlyCheckRigid(_ frame: RigidFrame, previous: RigidFrame, width: Int, height: Int) throws -> RigidOracle {
    guard frame.status == .tracked,let oldMatrix=frame.previous,let oldParts=frame.previousParts,
          matrixClose(oldMatrix,previous.current),oldParts.count==StreetRigidFixture.partCount else {
        throw RigidReferenceError.failed("oracle requires a tracked transform pair")
    }
    let inverse=simd_inverse(doubleMatrix(frame.current)),prior=doubleMatrix(oldMatrix)
    let currentEye=rigidEye(frame.current),previousEye=rigidEye(oldMatrix)
    var result=RigidOracle()
    for y in 0..<height { for x in 0..<width {
        let p=y*width+x,id=rigidID(frame.identity,p)
        let b=rigidFloat(frame.motion,p,2,16),a=rigidFloat(frame.motion,p,3,16)
        guard (b==0 || b==1),(a==0 || a==1),a<=b,id<=66 else { throw RigidReferenceError.failed("invalid rigid masks or ID") }
        if id==0 {
            guard b==0,a==0 else { throw RigidReferenceError.failed("background emitted rigid motion") }
            continue
        }
        result.pixels+=1
        let z=Double(rigidFloat(frame.depth,p))
        guard z.isFinite,(0...1).contains(z) else { throw RigidReferenceError.failed("invalid current depth") }
        let ndc=SIMD4<Double>((Double(x)+0.5)/Double(width)*2-1,1-(Double(y)+0.5)/Double(height)*2,z,1)
        let h=inverse*ndc
        guard h.w.isFinite,abs(h.w)>1e-12 else { throw RigidReferenceError.failed("invalid inverse projection") }
        let world=SIMD3(h.x,h.y,h.z)/h.w
        let partIndex=(Int(id)-1)/6,face=(Int(id)-1)%6
        let local=rigidLocal(world,frame.parts[partIndex])
        let axis=[local.z,local.z,local.x,local.x,local.y,local.y][face]
        let side: Double=[-0.5,0.5,-0.5,0.5,0.5,-0.5][face]
        let faceError=abs(axis-side)
        result.maxFaceError=max(result.maxFaceError,faceError)
        guard local.x.isFinite,local.y.isFinite,local.z.isFinite,faceError<0.02,
              abs(local.x)<0.52,abs(local.y)<0.52,abs(local.z)<0.52 else {
            throw RigidReferenceError.failed("current depth does not match car part/face at \(x),\(y): \(local)")
        }
        let oldWorld=rigidWorld(local,oldParts[partIndex]),clip=prior*SIMD4(oldWorld,1)
        guard clip.x.isFinite,clip.y.isFinite,clip.z.isFinite,clip.w.isFinite else { throw RigidReferenceError.failed("non-finite previous projection") }
        if clip.w<=0 {
            guard b==0,a==0 else { throw RigidReferenceError.failed("behind-camera motion accepted") }
            result.outside+=1; continue
        }
        let px=(clip.x/clip.w*0.5+0.5)*Double(width),py=(0.5-clip.y/clip.w*0.5)*Double(height),oldZ=clip.z/clip.w
        if px<0 || px>=Double(width) || py<0 || py>=Double(height) || oldZ<0 || oldZ>1 {
            // Ignore only a narrow CPU/GPU rounding band at clipping boundaries.
            if px < -0.05 || px >= Double(width)+0.05 || py < -0.05 || py >= Double(height)+0.05 || oldZ < -0.00001 || oldZ > 1.00001 {
                guard b==0,a==0 else { throw RigidReferenceError.failed("out-of-view motion accepted") }
                result.outside+=1
            }
            continue
        }
        if b==0 { continue }
        let vx=Double(rigidFloat(frame.motion,p,0,16)),vy=Double(rigidFloat(frame.motion,p,1,16))
        guard vx.isFinite,vy.isFinite else { throw RigidReferenceError.failed("non-finite rigid vector") }
        let error=max(abs(px-(Double(x)+0.5+vx)),abs(py-(Double(y)+0.5+vy)))
        result.maxPixelError=max(result.maxPixelError,error); result.sumPixelError+=error; result.projected+=1
        guard error<0.05 else { throw RigidReferenceError.failed("independent projection mismatch \(error) px at \(x),\(y)") }
        let qx=Int(floor(px)),qy=Int(floor(py)),q=qy*width+qx,oldID=rigidID(previous.identity,q)
        if oldID != id { result.mismatchedIdentity+=1; guard a==0 else { throw RigidReferenceError.failed("mismatched prior part/face accepted") } }
        let eye0=SIMD3(Double(currentEye.x),Double(currentEye.y),Double(currentEye.z))
        let eye1=SIMD3(Double(previousEye.x),Double(previousEye.y),Double(previousEye.z))
        let to0=eye0-world,to1=eye1-oldWorld
        let cosine0=simd_dot(rigidNormal(face,frame.parts[partIndex]),simd_normalize(to0))
        let cosine1=simd_dot(rigidNormal(face,oldParts[partIndex]),simd_normalize(to1))
        if frame.sampling == .subpixel && (cosine0<0.14 || cosine1<0.14) {
            guard a==0 else { throw RigidReferenceError.failed("grazing rigid history accepted") }
            result.grazingRejected+=1
        }
        if frame.sampling == .subpixel {
            let sx=Int(floor(px-0.5)),sy=Int(floor(py-0.5))
            let fx=px-0.5-Double(sx),fy=py-0.5-Double(sy)
            if sx>0,sy>0,sx+2<width,sy+2<height,min(fx,1-fx,fy,1-fy)>0.04 {
                var matches=true
                for dy in -1...2 { for dx in -1...2 {
                    if rigidID(previous.identity,(sy+dy)*width+sx+dx) != id { matches=false }
                }}
                if !matches {
                    guard a==0 else { throw RigidReferenceError.failed("wrong subpixel neighborhood accepted") }
                    result.wrongNeighborhood+=1
                } else if a==0,cosine0>0.16,cosine1>0.16 {
                    let depths=[Double(rigidFloat(previous.depth,sy*width+sx)),Double(rigidFloat(previous.depth,sy*width+sx+1)),
                                Double(rigidFloat(previous.depth,(sy+1)*width+sx)),Double(rigidFloat(previous.depth,(sy+1)*width+sx+1))]
                    let interpolated=(depths[0]*(1-fx)+depths[1]*fx)*(1-fy)+(depths[2]*(1-fx)+depths[3]*fx)*fy
                    if depths.allSatisfy({$0.isFinite && (0...1).contains($0) && abs($0-oldZ)>0.00014}),
                       depths.max()!-depths.min()!>0.00017,abs(interpolated-oldZ)<0.000008 {
                        result.cancellationRejected+=1
                    }
                }
            }
        }
        if a==1 {
            if frame.sampling == .strict {
                guard qx>0,qy>0,qx+1<width,qy+1<height,oldID==id,
                      abs(px-(Double(qx)+0.5))<=0.128,abs(py-(Double(qy)+0.5))<=0.128,
                      abs(Double(rigidFloat(previous.depth,q))-oldZ)<=0.000012 else {
                    throw RigidReferenceError.failed("prior strict visibility mismatch at \(x),\(y)")
                }
                for dy in -1...1 { for dx in -1...1 {
                    guard rigidID(previous.identity,(qy+dy)*width+qx+dx)==id else {
                        throw RigidReferenceError.failed("prior strict identity boundary accepted")
                    }
                }}
                result.independentlyVerified+=1
            } else {
                let cpuX=px-0.5,cpuY=py-0.5,gpuX=Double(x)+vx,gpuY=Double(y)+vy
                let cpuSX=Int(floor(cpuX)),cpuSY=Int(floor(cpuY))
                let gpuSX=Int(floor(gpuX)),gpuSY=Int(floor(gpuY))
                let fx0=cpuX-Double(cpuSX),fy0=cpuY-Double(cpuSY)
                let stable=min(fx0,1-fx0,fy0,1-fy0)>0.04
                if stable {
                    guard cpuSX==gpuSX,cpuSY==gpuSY else { throw RigidReferenceError.failed("stable subpixel footprint mismatch") }
                    result.independentlyVerified+=1
                } else { result.roundingAmbiguous+=1 }
                // Always check the actual GPU footprint; independently check
                // its cell only outside the CPU/GPU coordinate rounding band.
                let sx=stable ? cpuSX:gpuSX,sy=stable ? cpuSY:gpuSY
                guard sx>0,sy>0,sx+2<width,sy+2<height,currentEye.w==1,previousEye.w==1,
                      cosine0>=0.14,cosine1>=0.14 else { throw RigidReferenceError.failed("subpixel view or footprint") }
                for dy in -1...2 { for dx in -1...2 {
                    guard rigidID(previous.identity,(sy+dy)*width+sx+dx)==id else {
                        throw RigidReferenceError.failed("prior subpixel identity boundary accepted")
                    }
                }}
                let depths=[Double(rigidFloat(previous.depth,sy*width+sx)),Double(rigidFloat(previous.depth,sy*width+sx+1)),
                            Double(rigidFloat(previous.depth,(sy+1)*width+sx)),Double(rigidFloat(previous.depth,(sy+1)*width+sx+1))]
                let fx=(stable ? cpuX:gpuX)-Double(sx),fy=(stable ? cpuY:gpuY)-Double(sy)
                let interpolated=(depths[0]*(1-fx)+depths[1]*fx)*(1-fy)+(depths[2]*(1-fx)+depths[3]*fx)*fy
                guard depths.allSatisfy({$0.isFinite && (0...1).contains($0) && abs($0-oldZ)<=0.000142}),
                      depths.max()!-depths.min()!<=0.000162,
                      abs((depths[0]+depths[3])-(depths[1]+depths[2]))<=0.0000025,
                      abs(interpolated-oldZ)<=0.000012 else { throw RigidReferenceError.failed("prior subpixel depth mismatch") }
            }
            result.visible+=1
        }
    }}
    return result
}

private func rigidCounts(_ frame: RigidFrame, width: Int, height: Int) throws -> (Int,Int,Int) {
    var pixels=0, projected=0, eligible=0
    for p in 0..<(width*height) {
        let id=rigidID(frame.identity,p),b=rigidFloat(frame.motion,p,2,16),a=rigidFloat(frame.motion,p,3,16)
        guard id<=66,(b==0 || b==1),(a==0 || a==1),a<=b else { throw RigidReferenceError.failed("invalid frame flags") }
        if id==0 { guard b==0,a==0 else { throw RigidReferenceError.failed("non-car motion") }; continue }
        pixels+=1; if b==1 { projected+=1 }; if a==1 { eligible+=1 }
    }
    return (pixels,projected,eligible)
}
private func requireUnpaired(_ frame: RigidFrame, status: RigidPairStatus, minimum: Int = 100) throws {
    let c=try rigidCounts(frame,width:256,height:256)
    guard frame.status==status,c.0>=minimum,c.1==0,c.2==0 else {
        throw RigidReferenceError.failed("\(status.rawValue) should have no dynamic history: \(frame.status.rawValue), \(c)")
    }
}
private func checkGeometryCoverage(_ current: RigidFrame, _ withoutCar: RigidFrame) throws -> (Int,Int,Int) {
    var tagged=0,confirmed=0,missed=0
    for p in 0..<(256*256) {
        let tag=rigidID(current.identity,p) != 0
        let z0=rigidFloat(current.depth,p),z1=rigidFloat(withoutCar.depth,p)
        guard z0.isFinite,z1.isFinite else { throw RigidReferenceError.failed("geometry comparison depth") }
        let changed=abs(z0-z1)>0.0000001
        if tag { tagged+=1; if changed { confirmed+=1 } }
        else if changed { missed+=1 }
    }
    guard tagged>100,confirmed*100 >= tagged*99,missed<=20 else {
        throw RigidReferenceError.failed("car pass did not match rendered depth: tagged \(tagged), confirmed \(confirmed), missed \(missed)")
    }
    return (tagged,confirmed,missed)
}
private struct RigidTiming {
    let emptyGPU: FrameStatistics,carGPU: FrameStatistics,subpixelGPU: FrameStatistics
    let emptyCPU: FrameStatistics,carCPU: FrameStatistics,subpixelCPU: FrameStatistics
    let emptyMain: FrameStatistics,carMain: FrameStatistics,subpixelMain: FrameStatistics
}
private func rigidTimings() throws -> RigidTiming {
    let (layout,initial)=rigidScene()
    let control=try RigidMotionHarness(layout:layout,width:1280,height:720)
    let candidate=try RigidMotionHarness(layout:layout,width:1280,height:720)
    let subpixel=try RigidMotionHarness(layout:layout,width:1280,height:720,sampling:.subpixel)
    var emptyGPU=[Double](),carGPU=[Double](),subGPU=[Double](),emptyCPU=[Double](),carCPU=[Double](),subCPU=[Double]()
    var emptyMain=[Double](),carMain=[Double](),subMain=[Double]()
    var scene=initial
    for i in 0..<130 {
        if i>0 { scene.car.position.y += 0.005; scene.car.heading += 0.001; scene.player.position.y += 0.002 }
        let order: [(RigidMotionHarness,Int)] = i%3==0 ? [(control,0),(candidate,1),(subpixel,2)]
            : (i%3==1 ? [(candidate,1),(subpixel,2),(control,0)] : [(subpixel,2),(control,0),(candidate,1)])
        for (h,kind) in order {
            let frame=try h.draw(scene,generation:kind==0 ? nil:1,capture:false)
            if i>=10 {
                switch kind {
                case 0: emptyGPU.append(frame.passGPUms); emptyCPU.append(frame.passCPUms); emptyMain.append(frame.mainGPUms)
                case 1: carGPU.append(frame.passGPUms); carCPU.append(frame.passCPUms); carMain.append(frame.mainGPUms)
                default: subGPU.append(frame.passGPUms); subCPU.append(frame.passCPUms); subMain.append(frame.mainGPUms)
                }
            }
        }
    }
    guard let g0=FrameStatistics(milliseconds:emptyGPU),let g1=FrameStatistics(milliseconds:carGPU),let g2=FrameStatistics(milliseconds:subGPU),
          let c0=FrameStatistics(milliseconds:emptyCPU),let c1=FrameStatistics(milliseconds:carCPU),let c2=FrameStatistics(milliseconds:subCPU),
          let m0=FrameStatistics(milliseconds:emptyMain),let m1=FrameStatistics(milliseconds:carMain),let m2=FrameStatistics(milliseconds:subMain) else {
        throw RigidReferenceError.failed("timing")
    }
    print(String(format:"1280×720, 10 warmup + 120 rotating triples: empty → strict → subpixel pass GPU p50/p95 %.4f/%.4f → %.4f/%.4f → %.4f/%.4f ms; CPU encode %.4f/%.4f → %.4f/%.4f → %.4f/%.4f ms; preceding main+static diagnostic GPU %.4f/%.4f → %.4f/%.4f → %.4f/%.4f ms.",
                 g0.medianMilliseconds,g0.p95Milliseconds,g1.medianMilliseconds,g1.p95Milliseconds,g2.medianMilliseconds,g2.p95Milliseconds,
                 c0.medianMilliseconds,c0.p95Milliseconds,c1.medianMilliseconds,c1.p95Milliseconds,c2.medianMilliseconds,c2.p95Milliseconds,
                 m0.medianMilliseconds,m0.p95Milliseconds,m1.medianMilliseconds,m1.p95Milliseconds,m2.medianMilliseconds,m2.p95Milliseconds))
    print("Car-only pass adds 24 logical texture bytes/pixel (22,118,400 at 1280×720) beyond a main depth and motion-only diagnostic; both policies use the same textures. Each of three resident harnesses allocates 78 bytes/pixel including readbacks, before driver overhead.")
    return RigidTiming(emptyGPU:g0,carGPU:g1,subpixelGPU:g2,emptyCPU:c0,carCPU:c1,subpixelCPU:c2,
                       emptyMain:m0,carMain:m1,subpixelMain:m2)
}
private func rigidMatrixValues(_ matrix: simd_float4x4) -> [Float] {
    var values=[Float](); values.reserveCapacity(16)
    for c in 0..<4 { for r in 0..<4 { values.append(matrix[c][r]) } }
    return values
}
private func rigidPartValues(_ part: StreetRigidFixturePart) -> [Float] {
    [part.originHeading.x,part.originHeading.y,part.originHeading.z,part.originHeading.w,
     part.scaleMaterial.x,part.scaleMaterial.y,part.scaleMaterial.z,part.scaleMaterial.w]
}

func runRigidMotionReference(evidenceDirectory: URL? = nil) throws {
    let labels=["initial","stationary","translation","rotation","combined","jittered","new-generation","new-tracked",
                "cut","mode-change","offscreen","reentry","absent","respawn","hidden","revealed","no-car"]
    let subLabels=["sub-initial","sub-stationary","sub-translation","sub-rotation","sub-combined","sub-jittered",
                   "sub-new-generation","sub-cut","sub-id-prior","sub-id-fault","sub-depth-prior","sub-depth-fault",
                   "sub-hidden","sub-revealed","sub-offscreen","sub-reentry","sub-absent","sub-respawn"]
    let names=(labels+subLabels).flatMap { label in ["motion.rgba32f","id.r16u","depth.f32","color.bgra8"].map { "\(label)-\($0)" } }+["manifest.json"]
    if let dir=evidenceDirectory {
        var isDirectory: ObjCBool=false
        guard dir.path.utf8.count<=4096,FileManager.default.fileExists(atPath:dir.path,isDirectory:&isDirectory),
              isDirectory.boolValue,names.allSatisfy({!FileManager.default.fileExists(atPath:dir.appendingPathComponent($0).path)}) else {
            throw RigidReferenceError.failed("evidence directory must exist and output names must be unused")
        }
    }
    let (layout,initialScene)=rigidScene(),h=try RigidMotionHarness(layout:layout)
    var scene=initialScene,frames=[(String,RigidFrame,UInt16?)](),oracles=[String:RigidOracle]()
    let initial=try h.draw(scene,generation:1); try requireUnpaired(initial,status:.newActor)
    frames.append(("initial",initial,1))
    let stationary=try h.draw(scene,generation:1)
    let staticCheck=try independentlyCheckRigid(stationary,previous:initial,width:256,height:256)
    guard staticCheck.projected>1000,staticCheck.visible>500,staticCheck.maxPixelError<0.01 else {
        throw RigidReferenceError.failed("stationary rigid coverage")
    }
    frames.append(("stationary",stationary,1)); oracles["stationary"]=staticCheck
    var previous=stationary
    for name in ["translation","rotation","combined"] {
        switch name {
        case "translation": scene.car.position.y += 0.25
        case "rotation": scene.car.heading = 0.30
        default: scene.player.position.y += 0.18; scene.car.position.y -= 0.15; scene.car.heading += 0.15
        }
        let frame=try h.draw(scene,generation:1)
        let oracle=try independentlyCheckRigid(frame,previous:previous,width:256,height:256)
        guard oracle.pixels>1000,oracle.projected>1000,oracle.visible>20,
              (name=="translation" || oracle.mismatchedIdentity>20) else { throw RigidReferenceError.failed("oracle coverage \(name)") }
        frames.append((name,frame,1)); oracles[name]=oracle
        print("\(name): \(oracle.projected) vectors checked, \(oracle.visible) previous-visible, \(oracle.mismatchedIdentity) mismatched prior part/face rejected, max error \(oracle.maxPixelError) px.")
        previous=frame
    }
    scene.player.position.y += 0.04; scene.car.position.y += 0.05; scene.car.heading += 0.02
    let jittered=try h.draw(scene,generation:1,rasterShift:[0.25,-0.25])
    let jitterCheck=try independentlyCheckRigid(jittered,previous:previous,width:256,height:256)
    guard jitterCheck.projected>1000,jitterCheck.visible>20 else { throw RigidReferenceError.failed("jittered rigid coverage") }
    frames.append(("jittered",jittered,1)); oracles["jittered"]=jitterCheck
    print("jittered combined movement: \(jitterCheck.projected) vectors checked, \(jitterCheck.visible) previous-visible, max error \(jitterCheck.maxPixelError) px; vectors include the raster shift.")
    let newGeneration=try h.draw(scene,generation:2); try requireUnpaired(newGeneration,status:.newGeneration)
    frames.append(("new-generation",newGeneration,2))
    let newTracked=try h.draw(scene,generation:2),newCheck=try independentlyCheckRigid(newTracked,previous:newGeneration,width:256,height:256)
    guard newCheck.projected>1000,newCheck.visible>500 else { throw RigidReferenceError.failed("new generation did not acquire history") }
    frames.append(("new-tracked",newTracked,2)); oracles["new-tracked"]=newCheck
    h.cut()
    let cut=try h.draw(scene,generation:2); try requireUnpaired(cut,status:.cameraCut)
    frames.append(("cut",cut,2))
    scene.driving=true
    let mode=try h.draw(scene,generation:2); try requireUnpaired(mode,status:.cameraInvalidated,minimum:20)
    frames.append(("mode-change",mode,2))
    do {
        _=try h.draw(scene,generation:0)
        throw RigidReferenceError.failed("zero generation accepted")
    } catch RigidReferenceError.failed(let message) where message=="invalid fixture identity or pose" { }

    let reentryHarness=try RigidMotionHarness(layout:layout)
    var reentryScene=initialScene; reentryScene.car.position=[100,100]
    let offscreen=try reentryHarness.draw(reentryScene,generation:3)
    guard try rigidCounts(offscreen,width:256,height:256).0==0 else { throw RigidReferenceError.failed("offscreen car was visible") }
    frames.append(("offscreen",offscreen,3))
    reentryScene.car.position=[6,0]
    let reentry=try reentryHarness.draw(reentryScene,generation:3)
    let reentryCheck=try independentlyCheckRigid(reentry,previous:offscreen,width:256,height:256)
    guard reentry.status == .tracked,reentryCheck.pixels>1000,reentryCheck.outside>1000,
          reentryCheck.projected==0,reentryCheck.visible==0 else { throw RigidReferenceError.failed("reentry coverage") }
    frames.append(("reentry",reentry,3)); oracles["reentry"]=reentryCheck
    reentryScene.car.position=[100,100]
    let absent=try reentryHarness.draw(reentryScene,generation:nil)
    guard absent.status == .absent,try rigidCounts(absent,width:256,height:256).0==0 else { throw RigidReferenceError.failed("absent car") }
    frames.append(("absent",absent,nil))
    reentryScene.car.position=[6,0]
    let respawn=try reentryHarness.draw(reentryScene,generation:3); try requireUnpaired(respawn,status:.newActor)
    frames.append(("respawn",respawn,3))

    let revealHarness=try RigidMotionHarness(layout:layout)
    var revealScene=initialScene; revealScene.car.position=[10.5,0]
    let hidden=try revealHarness.draw(revealScene,generation:4)
    guard try rigidCounts(hidden,width:256,height:256).0==0 else { throw RigidReferenceError.failed("occluded fixture car visible") }
    frames.append(("hidden",hidden,4))
    revealScene.car.position=[6,0]
    let revealed=try revealHarness.draw(revealScene,generation:4)
    let revealCheck=try independentlyCheckRigid(revealed,previous:hidden,width:256,height:256)
    guard revealCheck.projected>1000,revealCheck.mismatchedIdentity>1000,revealCheck.visible==0 else {
        throw RigidReferenceError.failed("revealed car history was not rejected")
    }
    frames.append(("revealed",revealed,4)); oracles["revealed"]=revealCheck
    let noCarHarness=try RigidMotionHarness(layout:layout)
    var noCarScene=initialScene; noCarScene.car.position=[100,100]
    let noCar=try noCarHarness.draw(noCarScene,generation:nil)
    let geometry=try checkGeometryCoverage(initial,noCar)
    frames.append(("no-car",noCar,nil))
    print("Car-only depth overlay: \(geometry.1)/\(geometry.0) tagged pixels match changed main-render depth; \(geometry.2) changed pixels untagged.")
    print("Lifecycle: generation change, cut, mode change, absence and respawn emit no vectors; tracked offscreen re-entry rejects \(reentryCheck.outside) outside projections; \(revealCheck.mismatchedIdentity) occluded prior identities reject history.")
    let subpixel=try checkRigidSubpixel(strictFrames:Dictionary(uniqueKeysWithValues:frames.map { ($0.0,$0.1) }))
    frames.append(contentsOf:subpixel.frames)
    oracles.merge(subpixel.oracles) { _, new in new }
    let timing=try rigidTimings()
    if let dir=evidenceDirectory {
        for (label,frame,_) in frames {
            let outputs:[(String,Data)]=[("motion.rgba32f",frame.motion),("id.r16u",frame.identity),
                ("depth.f32",frame.depth),("color.bgra8",frame.color)]
            for (suffix,data) in outputs { try data.write(to:dir.appendingPathComponent("\(label)-\(suffix)"),options:.withoutOverwriting) }
        }
        var records=[[String:Any]]()
        for (label,frame,generation) in frames {
            var record:[String:Any]=[:]
            record["label"]=label; record["status"]=frame.status.rawValue; record["sampling"]=frame.sampling.rawValue
            record["generation"]=generation.map { Int($0) } ?? NSNull()
            record["cameraStatus"]=String(describing:frame.cameraStatus)
            record["rasterShiftPixels"]=[frame.rasterShift.x,frame.rasterShift.y]
            record["currentCameraColumnMajor"]=rigidMatrixValues(frame.current)
            if let prior=frame.previous { record["previousCameraColumnMajor"]=rigidMatrixValues(prior) }
            record["parts"]=frame.parts.map(rigidPartValues)
            if let prior=frame.previousParts { record["previousParts"]=prior.map(rigidPartValues) }
            if let o=oracles[label] {
                record["oraclePixels"]=o.pixels; record["oracleProjected"]=o.projected; record["oracleVisible"]=o.visible
                record["oracleMismatchedIdentity"]=o.mismatchedIdentity; record["oracleOutside"]=o.outside
                record["oracleMaxPixelError"]=o.maxPixelError; record["oracleMaxFaceError"]=o.maxFaceError
                record["oracleIndependentlyVerified"]=o.independentlyVerified; record["oracleRoundingBand"]=o.roundingAmbiguous
                record["oracleWrongNeighborhood"]=o.wrongNeighborhood; record["oracleCancellationRejected"]=o.cancellationRejected
            }
            records.append(record)
        }
        var manifest:[String:Any]=[:]
        manifest["size"]=[256,256]; manifest["displayOutput"]="none"; manifest["records"]=records
        manifest["identityContract"]="car-only generation token plus part*6+face+1; 0 reserved; IDs 1...66"
        manifest["motionContract"]="previous minus current pixels, including any raster shift; B projection available; A sampled previous identity/depth visibility under the record's sampling policy"
        manifest["subpixelComparison"]=subpixel.comparison
        manifest["geometryTagged"]=geometry.0; manifest["geometryConfirmed"]=geometry.1; manifest["geometryMissed"]=geometry.2
        manifest["timingSize"]=[1280,720]; manifest["extraTextureBytesPerPixel"]=24; manifest["totalBytesPerHarness"]=1280*720*78
        manifest["emptyPassGPUms"]=[timing.emptyGPU.medianMilliseconds,timing.emptyGPU.p95Milliseconds]
        manifest["carPassGPUms"]=[timing.carGPU.medianMilliseconds,timing.carGPU.p95Milliseconds]
        manifest["subpixelPassGPUms"]=[timing.subpixelGPU.medianMilliseconds,timing.subpixelGPU.p95Milliseconds]
        manifest["emptyCPUEncodeMs"]=[timing.emptyCPU.medianMilliseconds,timing.emptyCPU.p95Milliseconds]
        manifest["carCPUEncodeMs"]=[timing.carCPU.medianMilliseconds,timing.carCPU.p95Milliseconds]
        manifest["subpixelCPUEncodeMs"]=[timing.subpixelCPU.medianMilliseconds,timing.subpixelCPU.p95Milliseconds]
        manifest["emptyMainGPUms"]=[timing.emptyMain.medianMilliseconds,timing.emptyMain.p95Milliseconds]
        manifest["carMainGPUms"]=[timing.carMain.medianMilliseconds,timing.carMain.p95Milliseconds]
        manifest["subpixelMainGPUms"]=[timing.subpixelMain.medianMilliseconds,timing.subpixelMain.p95Milliseconds]
        let json=try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys])
        try json.write(to:dir.appendingPathComponent("manifest.json"),options:.withoutOverwriting)
    }
    print("Fixed synthetic-car reference passed; no general actor identity, temporal color reuse, MetalFX or presentation claim.")
}

private func damagedFrame(_ frame: RigidFrame, identity: Data? = nil, depth: Data? = nil) -> RigidFrame {
    RigidFrame(motion:frame.motion,identity:identity ?? frame.identity,depth:depth ?? frame.depth,color:frame.color,
               status:frame.status,sampling:frame.sampling,current:frame.current,previous:frame.previous,
               parts:frame.parts,previousParts:frame.previousParts,cameraStatus:frame.cameraStatus,rasterShift:frame.rasterShift,
               mainGPUms:frame.mainGPUms,passGPUms:frame.passGPUms,passCPUms:frame.passCPUms)
}
private struct RigidSubpixelResult {
    let frames: [(String,RigidFrame,UInt16?)]
    let oracles: [String:RigidOracle]
    let comparison: [[String:Any]]
}
private func checkRigidSubpixel(strictFrames: [String:RigidFrame]) throws -> RigidSubpixelResult {
    let (layout,initial)=rigidScene(),h=try RigidMotionHarness(layout:layout,sampling:.subpixel)
    var scene=initial,previous=try h.draw(scene,generation:1)
    var frames=[("sub-initial",previous,Optional<UInt16>(1))],oracles=[String:RigidOracle](),comparison=[[String:Any]]()
    for name in ["stationary","translation","rotation","combined","jittered"] {
        var shift: SIMD2<Float>?
        switch name {
        case "translation": scene.car.position.y += 0.25
        case "rotation": scene.car.heading = 0.30
        case "combined": scene.player.position.y += 0.18; scene.car.position.y -= 0.15; scene.car.heading += 0.15
        case "jittered": scene.player.position.y += 0.04; scene.car.position.y += 0.05; scene.car.heading += 0.02; shift=[0.25,-0.25]
        default: break
        }
        let frame=try h.draw(scene,generation:1,rasterShift:shift)
        guard let strict=strictFrames[name],frame.identity==strict.identity,frame.depth==strict.depth,frame.color==strict.color,
              matrixClose(frame.current,strict.current) else { throw RigidReferenceError.failed("strict/subpixel geometry parity \(name)") }
        let checked=try independentlyCheckRigid(frame,previous:previous,width:256,height:256)
        var strictOnly=0,subOnly=0,shared=0,maxVectorDelta: Float=0
        for p in 0..<(256*256) where rigidID(frame.identity,p) != 0 {
            let b0=rigidFloat(strict.motion,p,2,16),b1=rigidFloat(frame.motion,p,2,16)
            guard b0==b1 else { throw RigidReferenceError.failed("strict/subpixel projection mismatch") }
            if b0==1 {
                maxVectorDelta=max(maxVectorDelta,abs(rigidFloat(strict.motion,p,0,16)-rigidFloat(frame.motion,p,0,16)),
                                   abs(rigidFloat(strict.motion,p,1,16)-rigidFloat(frame.motion,p,1,16)))
            }
            let a0=rigidFloat(strict.motion,p,3,16),a1=rigidFloat(frame.motion,p,3,16)
            if a0==1 && a1==0 { strictOnly+=1 }; if a0==0 && a1==1 { subOnly+=1 }; if a0==1 && a1==1 { shared+=1 }
        }
        guard maxVectorDelta<0.01,checked.projected>1000 else { throw RigidReferenceError.failed("subpixel vector coverage \(name)") }
        if ["rotation","combined","jittered"].contains(name) {
            guard subOnly>500,checked.independentlyVerified>500 else { throw RigidReferenceError.failed("subpixel gain \(name)") }
        }
        let strictVisible=try rigidCounts(strict,width:256,height:256).2
        var record:[String:Any]=[:]
        record["name"]=name; record["strictVisible"]=strictVisible; record["subpixelVisible"]=checked.visible
        record["strictOnly"]=strictOnly; record["subpixelOnly"]=subOnly; record["shared"]=shared
        record["independentlyVerified"]=checked.independentlyVerified; record["roundingBand"]=checked.roundingAmbiguous
        record["grazingRejected"]=checked.grazingRejected; record["maxVectorDelta"]=maxVectorDelta
        comparison.append(record); frames.append(("sub-\(name)",frame,1)); oracles["sub-\(name)"]=checked
        print("\(name) strict/subpixel visible \(strictVisible)/\(checked.visible), strict-only \(strictOnly), subpixel-only \(subOnly), independently verified \(checked.independentlyVerified), rounding band \(checked.roundingAmbiguous), grazing rejects \(checked.grazingRejected).")
        previous=frame
    }
    let changed=try h.draw(scene,generation:2); try requireUnpaired(changed,status:.newGeneration)
    frames.append(("sub-new-generation",changed,2))
    h.cut(); let cut=try h.draw(scene,generation:2); try requireUnpaired(cut,status:.cameraCut)
    frames.append(("sub-cut",cut,2))

    let identityHarness=try RigidMotionHarness(layout:layout,sampling:.subpixel)
    let identityBase=try identityHarness.draw(initial,generation:5,rasterShift:[-0.25,-0.25])
    var damaged=identityBase.identity
    for y in stride(from:0,to:256,by:8) { for x in stride(from:0,to:256,by:8) {
        let p=y*256+x
        if rigidID(damaged,p) != 0 { damaged[p*2+1] ^= 0x80 }
    }}
    try identityHarness.replacePreviousIdentity(damaged)
    let identityPrior=damagedFrame(identityBase,identity:damaged)
    let identityFault=try identityHarness.draw(initial,generation:5,rasterShift:[0.25,0.25])
    let identityCheck=try independentlyCheckRigid(identityFault,previous:identityPrior,width:256,height:256)
    guard identityCheck.wrongNeighborhood>100,identityCheck.independentlyVerified>100 else {
        throw RigidReferenceError.failed("subpixel identity fault coverage \(identityCheck.wrongNeighborhood)/\(identityCheck.independentlyVerified)")
    }
    frames.append(("sub-id-prior",identityPrior,5)); frames.append(("sub-id-fault",identityFault,5)); oracles["sub-id-fault"]=identityCheck

    let depthHarness=try RigidMotionHarness(layout:layout,sampling:.subpixel)
    let depthBase=try depthHarness.draw(initial,generation:6,rasterShift:[-0.25,-0.25])
    let corruptedDepth=try depthHarness.perturbPreviousDepth(),depthPrior=damagedFrame(depthBase,depth:corruptedDepth)
    let depthFault=try depthHarness.draw(initial,generation:6,rasterShift:[0.25,0.25])
    let depthCheck=try independentlyCheckRigid(depthFault,previous:depthPrior,width:256,height:256)
    guard depthCheck.cancellationRejected>50 else { throw RigidReferenceError.failed("subpixel cancelling-depth coverage \(depthCheck.cancellationRejected)") }
    frames.append(("sub-depth-prior",depthPrior,6)); frames.append(("sub-depth-fault",depthFault,6)); oracles["sub-depth-fault"]=depthCheck

    let revealHarness=try RigidMotionHarness(layout:layout,sampling:.subpixel)
    var revealScene=initial; revealScene.car.position=[10.5,0]
    let hidden=try revealHarness.draw(revealScene,generation:7)
    revealScene.car.position=[6,0]
    let revealed=try revealHarness.draw(revealScene,generation:7)
    let revealCheck=try independentlyCheckRigid(revealed,previous:hidden,width:256,height:256)
    guard revealCheck.mismatchedIdentity>1000,revealCheck.visible==0 else { throw RigidReferenceError.failed("subpixel reveal history") }
    frames.append(("sub-hidden",hidden,7)); frames.append(("sub-revealed",revealed,7)); oracles["sub-revealed"]=revealCheck
    let reentryHarness=try RigidMotionHarness(layout:layout,sampling:.subpixel)
    var reentryScene=initial; reentryScene.car.position=[100,100]
    let offscreen=try reentryHarness.draw(reentryScene,generation:8)
    guard try rigidCounts(offscreen,width:256,height:256).0==0 else { throw RigidReferenceError.failed("subpixel offscreen car visible") }
    reentryScene.car.position=[6,0]
    let reentry=try reentryHarness.draw(reentryScene,generation:8)
    let reentryCheck=try independentlyCheckRigid(reentry,previous:offscreen,width:256,height:256)
    guard reentry.status == .tracked,reentryCheck.outside>1000,reentryCheck.projected==0,reentryCheck.visible==0 else {
        throw RigidReferenceError.failed("subpixel reentry coverage")
    }
    frames.append(("sub-offscreen",offscreen,8)); frames.append(("sub-reentry",reentry,8)); oracles["sub-reentry"]=reentryCheck
    reentryScene.car.position=[100,100]
    let absent=try reentryHarness.draw(reentryScene,generation:nil)
    guard absent.status == .absent,try rigidCounts(absent,width:256,height:256).0==0 else { throw RigidReferenceError.failed("subpixel absent car") }
    reentryScene.car.position=[6,0]
    let respawn=try reentryHarness.draw(reentryScene,generation:8); try requireUnpaired(respawn,status:.newActor)
    frames.append(("sub-absent",absent,nil)); frames.append(("sub-respawn",respawn,8))
    print("Subpixel controls: \(identityCheck.wrongNeighborhood) corrupted identity neighborhoods rejected with \(identityCheck.independentlyVerified) independently verified survivors; \(depthCheck.cancellationRejected) cancelling-depth samples rejected; \(revealCheck.mismatchedIdentity) occluded identities and \(reentryCheck.outside) outside projections rejected.")
    return RigidSubpixelResult(frames:frames,oracles:oracles,comparison:comparison)
}
