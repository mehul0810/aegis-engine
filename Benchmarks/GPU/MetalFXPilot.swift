import AegisCore
import AegisMetal
import Foundation
import Metal
import MetalFX
import simd

private enum FXError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): "MetalFX pilot: \(message)" } }
}

private func fxSupportsExtent(width: Int, height: Int) -> Bool {
    (width == 640 && height == 360) || (width == 384 && height == 216)
}

private func fxValidateDimensionControls() throws {
    guard fxSupportsExtent(width: 640, height: 360),
          fxSupportsExtent(width: 384, height: 216),
          !fxSupportsExtent(width: 400, height: 200) else {
        throw FXError.failed("extent acceptance/rejection control")
    }
}

private struct FXFrame {
    let source: RigidFrame
    let staticMotion: Data, motion: Data, reactive: Data, category: Data
    let upscaled: Data, bilinear: Data, guarded: Data, fallback: Data
    let jitter: SIMD2<Float>, reset: Bool
    let compositeGPUms: Double, scalerGPUms: Double, fallbackGPUms: Double, scalerCPUms: Double
}

private func fxFixture() throws -> (StreetLayout, StreetFrontageMaterial, SceneSnapshot) {
    var color=[UInt8](),data=[UInt8]()
    for y in 0..<64 { for x in 0..<64 {
        let value: UInt8=((x/3+y/5)%2==0) ? 230:25
        color += [value,value,value,255]; data += [0,220,0,255]
    }}
    guard let base=SceneMesh.BaseColor(width:64,height:64,rgba:color),
          let map=SceneMesh.LinearTexture(width:64,height:64,rgba:data),
          let factors=SceneMesh.MetallicRoughness(metallic:1,roughness:1),
          let material=StreetFrontageMaterial(buildingIndex:0,baseColor:base,metallicRoughnessMap:map,factors:factors,metersPerTile:2)
    else { throw FXError.failed("synthetic material") }
    let layout=StreetLayout(footprint:Bounds([-25,-44],[25,16]),buildings:[Bounds([9,-12],[16,12])],
                            playerStart:[2,0],carStart:[6,0],goal:[0,-32])
    var scene=StreetSimulation(layout:layout).snapshot
    scene.player.heading = .pi/2
    return (layout,material,scene)
}

// Bounded, benchmark-only serial experiment. It does not alter native rendering.
@available(macOS 14.4, *)
private final class FXHarness {
    let source: RigidMotionHarness
    let width: Int,height: Int,outWidth: Int,outHeight: Int
    let scaler: any MTLFXTemporalScaler
    private let composite: any MTLComputePipelineState, bilinearPipeline: any MTLComputePipelineState, fallbackPipeline: any MTLComputePipelineState
    private let motion: any MTLTexture,reactive: any MTLTexture,category: any MTLTexture
    private let upscaled: any MTLTexture,bilinear: any MTLTexture,guarded: any MTLTexture,fallback: any MTLTexture
    private let staticBuffer: any MTLBuffer,motionBuffer: any MTLBuffer,reactiveBuffer: any MTLBuffer,categoryBuffer: any MTLBuffer
    private let outputBuffer: any MTLBuffer,bilinearBuffer: any MTLBuffer,guardedBuffer: any MTLBuffer,fallbackBuffer: any MTLBuffer
    private let reactiveStride: Int
    private let jitterSign: Float
    private var previousJitter: SIMD2<Float>?

    init(layout: StreetLayout, material: StreetFrontageMaterial, width: Int, height: Int, jitterSign: Float = 1) throws {
        guard fxSupportsExtent(width: width, height: height), jitterSign == 1 || jitterSign == -1 else {
            throw FXError.failed("invalid pilot dimensions or jitter sign")
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw FXError.failed("Metal device unavailable") }
        guard MTLFXTemporalScalerDescriptor.supportsDevice(device) else {
            throw FXError.failed("MetalFX temporal scaler unsupported on device \(device.name)")
        }
        self.width=width; self.height=height; outWidth=width*2; outHeight=height*2; self.jitterSign=jitterSign
        // Fixed-size application-owned resources, excluding opaque MetalFX internals and scene resources.
        let sourceBytes=UInt64(width*height*94)
        let paddedMaskStride=((width+255)/256)*256
        let otherBytes=UInt64(width*height*29+paddedMaskStride*height+outWidth*outHeight*52)
        let budget=sourceBytes+otherBytes
        guard budget<=128*1024*1024,UInt64(outWidth*outHeight*8)<=device.maxBufferLength,
              device.recommendedMaxWorkingSetSize==0 || budget<=device.recommendedMaxWorkingSetSize/4 else {
            throw FXError.failed("bounded resource estimate")
        }
        let descriptor=MTLFXTemporalScalerDescriptor()
        descriptor.inputWidth=width; descriptor.inputHeight=height
        descriptor.outputWidth=outWidth; descriptor.outputHeight=outHeight
        descriptor.colorTextureFormat = .rgba16Float; descriptor.depthTextureFormat = .depth32Float
        descriptor.motionTextureFormat = .rg16Float; descriptor.outputTextureFormat = .rgba16Float
        descriptor.isReactiveMaskTextureEnabled=true; descriptor.reactiveMaskTextureFormat = .r8Unorm
        descriptor.isAutoExposureEnabled=false
        descriptor.requiresSynchronousInitialization=true
        // Default unjittered-vector mode: the compute pass removes raster-shift delta exactly once.
        guard let effect=descriptor.makeTemporalScaler(device:device) else { throw FXError.failed("scaler creation") }
        scaler=effect
        source=try RigidMotionHarness(layout:layout,width:width,height:height,sampling:.subpixel,
                                      frontageMaterial:material,colorFormat:.rgba16Float,staticHistory:true)
        func texture(_ format: MTLPixelFormat,_ w: Int,_ h: Int,_ usage: MTLTextureUsage) throws -> any MTLTexture {
            let d=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:w,height:h,mipmapped:false)
            d.usage=usage; d.storageMode = .private; d.hazardTrackingMode = .tracked
            guard let t=device.makeTexture(descriptor:d) else { throw FXError.failed("texture allocation") }; return t
        }
        func buffer(_ count: Int) throws -> any MTLBuffer {
            guard let b=device.makeBuffer(length:count,options:.storageModeShared) else { throw FXError.failed("buffer allocation") }; return b
        }
        motion=try texture(.rg16Float,width,height,[.shaderRead,.shaderWrite])
        reactive=try texture(.r8Unorm,width,height,[.shaderRead,.shaderWrite])
        category=try texture(.r16Uint,width,height,[.shaderRead,.shaderWrite])
        upscaled=try texture(.rgba16Float,outWidth,outHeight,[.shaderRead,.shaderWrite,.renderTarget])
        bilinear=try texture(.rgba16Float,outWidth,outHeight,[.shaderRead,.shaderWrite])
        guarded=try texture(.rgba16Float,outWidth,outHeight,[.shaderRead,.shaderWrite])
        fallback=try texture(.r16Uint,outWidth,outHeight,[.shaderRead,.shaderWrite])
        reactiveStride=paddedMaskStride
        staticBuffer=try buffer(width*height*16); motionBuffer=try buffer(width*height*4)
        reactiveBuffer=try buffer(reactiveStride*height); categoryBuffer=try buffer(width*height*2)
        outputBuffer=try buffer(outWidth*outHeight*8); bilinearBuffer=try buffer(outWidth*outHeight*8)
        guardedBuffer=try buffer(outWidth*outHeight*8); fallbackBuffer=try buffer(outWidth*outHeight*2)
        let requiredReactiveUsage=scaler.reactiveTextureUsage
        guard source.completedColor.usage.contains(scaler.colorTextureUsage),
              source.completedDepth.usage.contains(scaler.depthTextureUsage),
              motion.usage.contains(scaler.motionTextureUsage),reactive.usage.contains(requiredReactiveUsage),
              upscaled.usage.contains(scaler.outputTextureUsage) else {
            throw FXError.failed("scaler texture usage color \(source.completedColor.usage.rawValue)/\(scaler.colorTextureUsage.rawValue), depth \(source.completedDepth.usage.rawValue)/\(scaler.depthTextureUsage.rawValue), motion \(motion.usage.rawValue)/\(scaler.motionTextureUsage.rawValue), reactive \(reactive.usage.rawValue)/\(requiredReactiveUsage.rawValue), output \(upscaled.usage.rawValue)/\(scaler.outputTextureUsage.rawValue)")
        }
        let code="""
        #include <metal_stdlib>
        using namespace metal;
        kernel void fx_combine(texture2d<float,access::read> sm [[texture(0)]],
                texture2d<float,access::read> rm [[texture(1)]],texture2d<uint,access::read> rid [[texture(2)]],
                texture2d<half,access::write> motion [[texture(3)]],texture2d<half,access::write> reactive [[texture(4)]],
                texture2d<uint,access::write> category [[texture(5)]],constant float4 &j [[buffer(0)]],
                uint2 p [[thread_position_in_grid]]) {
            if(p.x>=motion.get_width() || p.y>=motion.get_height()) return;
            bool car=rid.read(p).r!=0u; float4 v=car ? rm.read(p):sm.read(p);
            bool projected=v.z==1.0f && all(isfinite(v)); bool valid=projected && v.w==1.0f;
            float2 velocity=projected ? v.xy-(j.xy-j.zw):float2(0.0f);
            if (!all(isfinite(velocity)) || any(abs(velocity)>65500.0f)) { velocity=float2(0.0f); projected=false; valid=false; }
            uint c=car ? (projected ? (valid ? 3u:4u):5u) : (projected ? (valid ? 1u:2u):0u);
            motion.write(half4(half2(velocity),0.0h,1.0h),p);
            reactive.write(half4(valid ? 0.0h:1.0h),p); category.write(uint4(c),p);
        }
        kernel void fx_bilinear(texture2d<half,access::sample> input [[texture(0)]],
                texture2d<half,access::write> output [[texture(1)]],constant float2 &shift [[buffer(0)]],
                uint2 p [[thread_position_in_grid]]) {
            if(p.x>=output.get_width() || p.y>=output.get_height()) return;
            constexpr sampler linear(coord::normalized,address::clamp_to_edge,filter::linear);
            float2 inSize=float2(input.get_width(),input.get_height());
            float2 uv=(float2(p)+0.5f)/float2(output.get_width(),output.get_height())+shift/inSize;
            output.write(input.sample(linear,uv),p);
        }
        kernel void fx_fallback(texture2d<half,access::read> temporal [[texture(0)]],
                texture2d<half,access::read> current [[texture(1)]],texture2d<half,access::read> mask [[texture(2)]],
                texture2d<half,access::write> output [[texture(3)]],texture2d<uint,access::write> used [[texture(4)]],
                constant float2 &shift [[buffer(0)]],uint2 p [[thread_position_in_grid]]) {
            if(p.x>=output.get_width() || p.y>=output.get_height()) return;
            int2 size=int2(mask.get_width(),mask.get_height());
            float2 position=(float2(p)+0.5f)*0.5f+shift-0.5f;
            int2 first=int2(floor(position)); bool reject=false;
            for(int y=-1;y<=2;++y) for(int x=-1;x<=2;++x) {
                int2 q=clamp(first+int2(x,y),int2(0),size-1);
                reject=reject || mask.read(uint2(q)).r>0.5h;
            }
            output.write(reject ? current.read(p):temporal.read(p),p);
            used.write(uint4(reject ? 1u:0u),p);
        }
        """
        let library=try device.makeLibrary(source:code,options:nil)
        guard let c=library.makeFunction(name:"fx_combine"),let b=library.makeFunction(name:"fx_bilinear"),
              let f=library.makeFunction(name:"fx_fallback") else { throw FXError.failed("compute functions") }
        composite=try device.makeComputePipelineState(function:c); bilinearPipeline=try device.makeComputePipelineState(function:b)
        fallbackPipeline=try device.makeComputePipelineState(function:f)
        scaler.motionVectorScaleX=1; scaler.motionVectorScaleY=1; scaler.isDepthReversed=false; scaler.preExposure=1
        scaler.colorTexture=source.completedColor; scaler.motionTexture=motion; scaler.reactiveMaskTexture=reactive; scaler.outputTexture=upscaled
        scaler.inputContentWidth=width; scaler.inputContentHeight=height
    }
    // Re-encode the exact current color, depth, motion, reactive mask and
    // jitter through a newly created scaler with no prior history.
    func freshOutputForCurrent() throws -> Data {
        guard let jitter=previousJitter else { throw FXError.failed("fresh control requires a completed frame") }
        let device=source.renderer.device, d=MTLFXTemporalScalerDescriptor()
        d.inputWidth=width; d.inputHeight=height; d.outputWidth=outWidth; d.outputHeight=outHeight
        d.colorTextureFormat = .rgba16Float; d.depthTextureFormat = .depth32Float
        d.motionTextureFormat = .rg16Float; d.outputTextureFormat = .rgba16Float
        d.isReactiveMaskTextureEnabled=true; d.reactiveMaskTextureFormat = .r8Unorm
        d.isAutoExposureEnabled=false; d.requiresSynchronousInitialization=true
        guard let reference=d.makeTemporalScaler(device:device) else { throw FXError.failed("fresh scaler") }
        let td=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba16Float,width:outWidth,height:outHeight,mipmapped:false)
        td.storageMode = .private; td.usage=[.shaderRead,.shaderWrite,.renderTarget]; td.hazardTrackingMode = .tracked
        guard let output=device.makeTexture(descriptor:td),
              let buffer=device.makeBuffer(length:outWidth*outHeight*8,options:.storageModeShared),
              let command=source.renderer.queue.makeCommandBuffer() else { throw FXError.failed("fresh scaler output") }
        reference.colorTexture=source.completedColor; reference.depthTexture=source.completedDepth
        reference.motionTexture=motion; reference.reactiveMaskTexture=reactive; reference.outputTexture=output
        reference.inputContentWidth=width; reference.inputContentHeight=height
        reference.motionVectorScaleX=1; reference.motionVectorScaleY=1; reference.isDepthReversed=false
        reference.preExposure=1; reference.reset=true
        reference.jitterOffsetX=jitter.x*jitterSign; reference.jitterOffsetY=jitter.y*jitterSign
        reference.encode(commandBuffer:command)
        guard let blit=command.makeBlitCommandEncoder() else { throw FXError.failed("fresh scaler readback") }
        blit.copy(from:output,sourceSlice:0,sourceLevel:0,sourceOrigin:.init(x:0,y:0,z:0),
                  sourceSize:.init(width:outWidth,height:outHeight,depth:1),to:buffer,destinationOffset:0,
                  destinationBytesPerRow:outWidth*8,destinationBytesPerImage:outWidth*outHeight*8)
        blit.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw FXError.failed("fresh scaler completion \(String(describing:command.error))") }
        return Data(bytes:buffer.contents(),count:outWidth*outHeight*8)
    }
    func cut() { source.cut(); previousJitter=nil }
    func draw(_ scene: SceneSnapshot, jitter: SIMD2<Float>, capture: Bool = true) throws -> FXFrame {
        guard jitter.x.isFinite,jitter.y.isFinite,abs(jitter.x)<0.5,abs(jitter.y)<0.5 else { throw FXError.failed("jitter") }
        let rendered=try source.draw(scene,generation:1,capture:capture,rasterShift:jitter)
        let reset=previousJitter == nil || rendered.cameraStatus != .paired || rendered.status != .tracked
        let previous=previousJitter ?? jitter
        guard let command=source.renderer.queue.makeCommandBuffer(),let encoder=command.makeComputeCommandEncoder() else { throw FXError.failed("composite encoder") }
        encoder.setComputePipelineState(composite)
        encoder.setTexture(source.probe.texture,index:0); encoder.setTexture(source.completedMotion,index:1)
        encoder.setTexture(source.completedIdentity,index:2); encoder.setTexture(motion,index:3)
        encoder.setTexture(reactive,index:4); encoder.setTexture(category,index:5)
        var shifts=SIMD4<Float>(previous.x,previous.y,jitter.x,jitter.y)
        encoder.setBytes(&shifts,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
        encoder.dispatchThreads(.init(width:width,height:height,depth:1),threadsPerThreadgroup:.init(width:8,height:8,depth:1)); encoder.endEncoding()
        guard let linear=command.makeComputeCommandEncoder() else { throw FXError.failed("bilinear encoder") }
        linear.setComputePipelineState(bilinearPipeline); linear.setTexture(source.completedColor,index:0); linear.setTexture(bilinear,index:1)
        var shift=jitter; linear.setBytes(&shift,length:MemoryLayout<SIMD2<Float>>.stride,index:0)
        linear.dispatchThreads(.init(width:outWidth,height:outHeight,depth:1),threadsPerThreadgroup:.init(width:8,height:8,depth:1)); linear.endEncoding()
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { previousJitter=nil; throw FXError.failed("composite completion \(String(describing:command.error))") }
        scaler.depthTexture=source.completedDepth
        scaler.reset=reset; scaler.jitterOffsetX=jitter.x*jitterSign; scaler.jitterOffsetY=jitter.y*jitterSign
        let start=ProcessInfo.processInfo.systemUptime
        guard let fx=source.renderer.queue.makeCommandBuffer() else { throw FXError.failed("scaler command") }
        scaler.encode(commandBuffer:fx)
        let encoded=ProcessInfo.processInfo.systemUptime
        fx.commit(); fx.waitUntilCompleted()
        guard fx.status == .completed else { previousJitter=nil; throw FXError.failed("scaler completion \(String(describing:fx.error))") }
        guard let safe=source.renderer.queue.makeCommandBuffer(),let safeEncoder=safe.makeComputeCommandEncoder() else {
            previousJitter=nil; throw FXError.failed("fallback encoder")
        }
        safeEncoder.setComputePipelineState(fallbackPipeline); safeEncoder.setTexture(upscaled,index:0)
        safeEncoder.setTexture(bilinear,index:1); safeEncoder.setTexture(reactive,index:2)
        safeEncoder.setTexture(guarded,index:3); safeEncoder.setTexture(fallback,index:4)
        var safeShift=jitter; safeEncoder.setBytes(&safeShift,length:MemoryLayout<SIMD2<Float>>.stride,index:0)
        safeEncoder.dispatchThreads(.init(width:outWidth,height:outHeight,depth:1),threadsPerThreadgroup:.init(width:8,height:8,depth:1))
        safeEncoder.endEncoding(); safe.commit(); safe.waitUntilCompleted()
        guard safe.status == .completed else { previousJitter=nil; throw FXError.failed("fallback completion") }
        previousJitter=jitter
        if capture {
            guard let read=source.renderer.queue.makeCommandBuffer(),let blit=read.makeBlitCommandEncoder() else { throw FXError.failed("readback encoder") }
            func copy(_ texture: any MTLTexture,_ buffer: any MTLBuffer,_ bytes: Int,_ stride: Int) {
                blit.copy(from:texture,sourceSlice:0,sourceLevel:0,sourceOrigin:.init(x:0,y:0,z:0),
                          sourceSize:.init(width:texture.width,height:texture.height,depth:1),to:buffer,destinationOffset:0,
                          destinationBytesPerRow:stride,destinationBytesPerImage:stride*texture.height)
            }
            copy(source.probe.texture,staticBuffer,16,width*16); copy(motion,motionBuffer,4,width*4)
            copy(reactive,reactiveBuffer,1,reactiveStride); copy(category,categoryBuffer,2,width*2)
            copy(upscaled,outputBuffer,8,outWidth*8); copy(bilinear,bilinearBuffer,8,outWidth*8)
            copy(guarded,guardedBuffer,8,outWidth*8); copy(fallback,fallbackBuffer,2,outWidth*2)
            blit.endEncoding(); read.commit(); read.waitUntilCompleted()
            guard read.status == .completed else { throw FXError.failed("readback completion") }
        }
        func bytes(_ buffer: any MTLBuffer,_ count: Int) -> Data { capture ? Data(bytes:buffer.contents(),count:count):Data() }
        return FXFrame(source:rendered,staticMotion:bytes(staticBuffer,width*height*16),motion:bytes(motionBuffer,width*height*4),
                       reactive:bytes(reactiveBuffer,reactiveStride*height),category:bytes(categoryBuffer,width*height*2),
                       upscaled:bytes(outputBuffer,outWidth*outHeight*8),bilinear:bytes(bilinearBuffer,outWidth*outHeight*8),
                       guarded:bytes(guardedBuffer,outWidth*outHeight*8),fallback:bytes(fallbackBuffer,outWidth*outHeight*2),
                       jitter:jitter,reset:reset,compositeGPUms:(command.gpuEndTime-command.gpuStartTime)*1000,
                       scalerGPUms:(fx.gpuEndTime-fx.gpuStartTime)*1000,fallbackGPUms:(safe.gpuEndTime-safe.gpuStartTime)*1000,
                       scalerCPUms:(encoded-start)*1000)
    }
}

/// Reports API/device capability independently of the pilot renderer construction.
/// The extent controls always run first so invalid inputs cannot be mistaken for
/// a hardware limitation by the hosted workflow.
func runFXCapabilityCheck() throws {
    try fxValidateDimensionControls()
    let device = MTLCreateSystemDefaultDevice()
    let status: String
    let reason: String?
    if #available(macOS 14.4, *) {
        if let device {
            if MTLFXTemporalScalerDescriptor.supportsDevice(device) {
                status = "supported"
                reason = nil
            } else {
                status = "unsupported"
                reason = "metalfx_temporal_scaler_not_supported"
            }
        } else {
            status = "unsupported"
            reason = "metal_device_unavailable"
        }
    } else {
        status = "unsupported"
        reason = "reactive_mask_api_requires_macos_14_4"
    }
    var report: [String: Any] = [
        "schemaVersion": 1,
        "status": status,
        "dimensionControls": ["640x360": "accepted", "384x216": "accepted", "400x200": "rejected"]
    ]
    if let device { report["deviceName"] = device.name }
    if let reason { report["reason"] = reason }
    let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

private func fxUInt16(_ data: Data, _ pixel: Int) -> UInt16 {
    let i=pixel*2; return UInt16(data[i]) | UInt16(data[i+1])<<8
}
private func fxFloat32(_ data: Data, _ pixel: Int, _ channel: Int) -> Float {
    let i=pixel*16+channel*4
    let bits=UInt32(data[i]) | UInt32(data[i+1])<<8 | UInt32(data[i+2])<<16 | UInt32(data[i+3])<<24
    return Float(bitPattern:bits)
}
private func fxHalf(_ data: Data, _ pixel: Int, _ channel: Int, channels: Int) -> Float {
    let i=(pixel*channels+channel)*2
    return Float(Float16(bitPattern:UInt16(data[i]) | UInt16(data[i+1])<<8))
}
private func fxMatrix(_ m: simd_float4x4) -> simd_double4x4 {
    func v(_ x: SIMD4<Float>) -> SIMD4<Double> { [Double(x.x),Double(x.y),Double(x.z),Double(x.w)] }
    return simd_double4x4(columns:(v(m.columns.0),v(m.columns.1),v(m.columns.2),v(m.columns.3)))
}
private struct FXValidation {
    let categoryCounts: [Int],staticChecks: Int,rigidChecks: Int,fallbackPixels: Int
    let maxCombineError: Double,maxStaticError: Double,maxRigidError: Double
}
private func fxValidate(_ frame: FXFrame, previous: FXFrame?, width: Int, height: Int) throws -> FXValidation {
    let n=width*height,stride=((width+255)/256)*256
    guard frame.motion.count==n*4,frame.staticMotion.count==n*16,frame.source.motion.count==n*16,
          frame.source.identity.count==n*2,frame.reactive.count==stride*height,frame.category.count==n*2 else {
        throw FXError.failed("captured input dimensions")
    }
    let delta=(previous?.jitter ?? frame.jitter)-frame.jitter
    let inverse=simd_inverse(fxMatrix(frame.source.current))
    let prior=frame.source.previous.map(fxMatrix)
    var counts=[Int](repeating:0,count:6),checks=0,maxCombine=0.0,maxStatic=0.0
    for p in 0..<n {
        let car=fxUInt16(frame.source.identity,p) != 0
        let raw=car ? frame.source.motion:frame.staticMotion
        let b=fxFloat32(raw,p,2),a=fxFloat32(raw,p,3)
        guard (b==0 || b==1),(a==0 || a==1),a<=b else { throw FXError.failed("source motion flags") }
        let expected=car ? (b==1 ? (a==1 ? 3:4):5) : (b==1 ? (a==1 ? 1:2):0)
        let category=Int(fxUInt16(frame.category,p))
        guard category==expected else { throw FXError.failed("motion classification mismatch") }
        counts[category]+=1
        let y=p/width,x=p%width,mask=frame.reactive[y*stride+x]
        guard mask == ((a==1 && b==1) ? 0:255) else { throw FXError.failed("reactive fallback mismatch") }
        let vx=fxHalf(frame.motion,p,0,channels:2),vy=fxHalf(frame.motion,p,1,channels:2)
        let ex=b==1 ? fxFloat32(raw,p,0)-delta.x:0,ey=b==1 ? fxFloat32(raw,p,1)-delta.y:0
        guard vx.isFinite,vy.isFinite,ex.isFinite,ey.isFinite else { throw FXError.failed("nonfinite motion") }
        let err=max(abs(Double(vx-ex)),abs(Double(vy-ey))); maxCombine=max(maxCombine,err)
        let expectedX=Float(Float16(ex)),expectedY=Float(Float16(ey))
        guard abs(vx-expectedX)<=max(0.00001,abs(expectedX)*0.000001),
              abs(vy-expectedY)<=max(0.00001,abs(expectedY)*0.000001) else {
            throw FXError.failed("motion combine/jitter half conversion mismatch \(err)")
        }
        if !car,b==1,p%47==0,let prior {
            let z=Double(Float(bitPattern:UInt32(frame.source.depth[p*4]) | UInt32(frame.source.depth[p*4+1])<<8 |
                               UInt32(frame.source.depth[p*4+2])<<16 | UInt32(frame.source.depth[p*4+3])<<24))
            let h=inverse*SIMD4<Double>((Double(x)+0.5)/Double(width)*2-1,1-(Double(y)+0.5)/Double(height)*2,z,1)
            guard h.w.isFinite,abs(h.w)>1e-12 else { throw FXError.failed("static inverse projection") }
            let old=prior*SIMD4<Double>(h.x/h.w,h.y/h.w,h.z/h.w,1)
            guard old.w>0,old.w.isFinite else { throw FXError.failed("static prior projection") }
            let px=(old.x/old.w*0.5+0.5)*Double(width),py=(0.5-old.y/old.w*0.5)*Double(height)
            let ox=px-(Double(x)+0.5)-Double(delta.x),oy=py-(Double(y)+0.5)-Double(delta.y)
            let error=max(abs(ox-Double(vx)),abs(oy-Double(vy)))
            maxStatic=max(maxStatic,error); checks+=1
            guard error<0.05 else { throw FXError.failed("static independent projection mismatch \(error) pixels") }
        }
    }
    var rigidChecks=0,maxRigid=0.0
    if let previous,frame.source.status == .tracked {
        let oracle=try independentlyCheckRigid(frame.source,previous:previous.source,width:width,height:height)
        rigidChecks=oracle.projected; maxRigid=oracle.maxPixelError
        guard rigidChecks>100,checks>100 else { throw FXError.failed("independent projection coverage static/rigid \(checks)/\(rigidChecks)") }
    }
    let fallbackPixels=try fxCheckFallback(frame,width:width,height:height)
    return FXValidation(categoryCounts:counts,staticChecks:checks,rigidChecks:rigidChecks,fallbackPixels:fallbackPixels,
                        maxCombineError:maxCombine,maxStaticError:maxStatic,maxRigidError:maxRigid)
}
private func fxCheckFallback(_ frame: FXFrame, width: Int, height: Int) throws -> Int {
    let ow=width*2,oh=height*2,stride=((width+255)/256)*256
    guard frame.fallback.count==ow*oh*2,frame.guarded.count==ow*oh*8,
          frame.bilinear.count==ow*oh*8,frame.upscaled.count==ow*oh*8 else { throw FXError.failed("fallback dimensions") }
    var fallbackPixels=0
    for y in 0..<oh { for x in 0..<ow {
        let p=y*ow+x
        let fx=Int(floor((Float(x)+0.5)*0.5+frame.jitter.x-0.5))
        let fy=Int(floor((Float(y)+0.5)*0.5+frame.jitter.y-0.5))
        var reject=false
        for dy in -1...2 { for dx in -1...2 {
            let qx=min(max(fx+dx,0),width-1),qy=min(max(fy+dy,0),height-1)
            if frame.reactive[qy*stride+qx] != 0 { reject=true }
        }}
        guard fxUInt16(frame.fallback,p)==(reject ? 1:0) else { throw FXError.failed("fallback footprint mismatch") }
        let expected=reject ? frame.bilinear:frame.upscaled
        for byte in 0..<8 where frame.guarded[p*8+byte] != expected[p*8+byte] {
            throw FXError.failed("fallback did not copy its selected source")
        }
        if reject { fallbackPixels+=1 }
    }}
    return fallbackPixels
}
private func fxStationary(_ frame: FXFrame, _ previous: FXFrame, width: Int, height: Int) throws {
    var staticCount=0,carCount=0,maximum: Float=0
    for p in 0..<(width*height) {
        let cat=fxUInt16(frame.category,p)
        guard cat==1 || cat==2 || cat==3 || cat==4 else { continue }
        let vx=fxHalf(frame.motion,p,0,channels:2),vy=fxHalf(frame.motion,p,1,channels:2)
        maximum=max(maximum,abs(vx),abs(vy)); if cat==1 || cat==2 { staticCount+=1 } else { carCount+=1 }
    }
    guard staticCount>10000,carCount>1000,maximum<0.03 else {
        throw FXError.failed("stationary jitter compensation static/car \(staticCount)/\(carCount), max \(maximum)")
    }
    print("Stationary jitter change \(previous.jitter) → \(frame.jitter): \(staticCount) static and \(carCount) car unjittered vectors within \(maximum) px of zero.")
}
private func fxNativeCameraMatches(_ low: RigidFrame, _ native: RigidFrame, jitter: SIMD2<Float>, width: Int, height: Int) -> Bool {
    var undo=matrix_identity_float4x4
    undo.columns.3.x = -2*jitter.x/Float(width); undo.columns.3.y = 2*jitter.y/Float(height)
    let unshifted=undo*low.current
    for c in 0..<4 { for r in 0..<4 {
        if !unshifted[c][r].isFinite || abs(unshifted[c][r]-native.current[c][r])>0.00002 { return false }
    }}
    return true
}
private struct FXErrorStats {
    var samples=0, bilinear=0.0, upscaled=0.0, guarded=0.0, difference=0.0
    mutating func add(_ linear: SIMD3<Double>,_ fx: SIMD3<Double>,_ safe: SIMD3<Double>,_ reference: SIMD3<Double>) {
        let a=linear-reference,b=fx-reference,c=safe-reference,d=fx-linear
        bilinear+=simd_dot(a,a); upscaled+=simd_dot(b,b); guarded+=simd_dot(c,c); difference+=simd_dot(d,d); samples+=1
    }
    func values() -> [Double] {
        guard samples>0 else { return [0,0,0,0,0] }
        return [Double(samples),sqrt(bilinear/Double(samples*3)),sqrt(upscaled/Double(samples*3)),
                sqrt(guarded/Double(samples*3)),sqrt(difference/Double(samples*3))]
    }
}
private func fxCompare(_ frame: FXFrame, native: RigidFrame, width: Int, height: Int) throws -> [String:[Double]] {
    let ow=width*2,oh=height*2
    guard frame.upscaled.count==ow*oh*8,frame.bilinear.count==ow*oh*8,frame.guarded.count==ow*oh*8,native.color.count==ow*oh*8,
          fxNativeCameraMatches(frame.source,native,jitter:frame.jitter,width:width,height:height) else {
        throw FXError.failed("native reference dimensions or camera")
    }
    var all=FXErrorStats(),staticSurface=FXErrorStats(),carSurface=FXErrorStats()
    for y in 0..<oh { for x in 0..<ow {
        let p=y*ow+x
        let a=SIMD3<Double>(Double(fxHalf(frame.bilinear,p,0,channels:4)),Double(fxHalf(frame.bilinear,p,1,channels:4)),Double(fxHalf(frame.bilinear,p,2,channels:4)))
        let b=SIMD3<Double>(Double(fxHalf(frame.upscaled,p,0,channels:4)),Double(fxHalf(frame.upscaled,p,1,channels:4)),Double(fxHalf(frame.upscaled,p,2,channels:4)))
        let safe=SIMD3<Double>(Double(fxHalf(frame.guarded,p,0,channels:4)),Double(fxHalf(frame.guarded,p,1,channels:4)),Double(fxHalf(frame.guarded,p,2,channels:4)))
        let ref=SIMD3<Double>(Double(fxHalf(native.color,p,0,channels:4)),Double(fxHalf(native.color,p,1,channels:4)),Double(fxHalf(native.color,p,2,channels:4)))
        guard a.x.isFinite,a.y.isFinite,a.z.isFinite,b.x.isFinite,b.y.isFinite,b.z.isFinite,
              safe.x.isFinite,safe.y.isFinite,safe.z.isFinite,ref.x.isFinite,ref.y.isFinite,ref.z.isFinite else { throw FXError.failed("nonfinite comparison color") }
        all.add(a,b,safe,ref)
        let ix=x/2,iy=y/2,cat=fxUInt16(frame.category,iy*width+ix)
        if ix>0,iy>0,ix+1<width,iy+1<height,(cat==1 || cat==3) {
            var interior=true
            for dy in -1...1 { for dx in -1...1 {
                if fxUInt16(frame.category,(iy+dy)*width+ix+dx) != cat { interior=false }
            }}
            if interior { if cat==1 { staticSurface.add(a,b,safe,ref) } else { carSurface.add(a,b,safe,ref) } }
        }
    }}
    return ["all":all.values(),"staticEligibleInterior":staticSurface.values(),"carEligibleInterior":carSurface.values()]
}
private func fxReveal(_ frame: FXFrame, previous: FXFrame, width: Int, height: Int) throws -> Int {
    let stride=((width+255)/256)*256
    var exposed=0
    for y in 0..<height { for x in 0..<width {
        let p=y*width+x
        guard fxUInt16(frame.source.identity,p)==0,fxFloat32(frame.staticMotion,p,2)==1 else { continue }
        let vx=fxFloat32(frame.staticMotion,p,0),vy=fxFloat32(frame.staticMotion,p,1)
        let qx=Int(floor(Float(x)+0.5+vx)),qy=Int(floor(Float(y)+0.5+vy))
        guard (0..<width).contains(qx),(0..<height).contains(qy),fxUInt16(previous.source.identity,qy*width+qx) != 0 else { continue }
        guard fxFloat32(frame.staticMotion,p,3)==0,fxUInt16(frame.category,p)==2,frame.reactive[y*stride+x]==255 else {
            throw FXError.failed("revealed static sample did not request current frame")
        }
        exposed+=1
    }}
    guard exposed>100 else { throw FXError.failed("reveal coverage \(exposed)") }
    return exposed
}
// Twofold output pixels are grouped by their corresponding input pixel. This
// is a regional diagnostic, not proof of the scaler's hidden reconstruction.
private func fxRevealOutputDifference(_ frame: FXFrame, previous: FXFrame, fresh: Data, width: Int, height: Int) throws -> [Double] {
    let ow=width*2
    guard frame.upscaled.count==fresh.count else { throw FXError.failed("reveal output dimensions") }
    var count=0,sum=0.0,maximum=0.0
    for y in 0..<height { for x in 0..<width {
        let p=y*width+x
        guard fxUInt16(frame.source.identity,p)==0,fxFloat32(frame.staticMotion,p,2)==1 else { continue }
        let qx=Int(floor(Float(x)+0.5+fxFloat32(frame.staticMotion,p,0)))
        let qy=Int(floor(Float(y)+0.5+fxFloat32(frame.staticMotion,p,1)))
        guard (0..<width).contains(qx),(0..<height).contains(qy),fxUInt16(previous.source.identity,qy*width+qx) != 0 else { continue }
        for dy in 0..<2 { for dx in 0..<2 {
            let out=(2*y+dy)*ow+2*x+dx
            guard fxUInt16(frame.fallback,out)==1 else { throw FXError.failed("revealed pixel did not select current-only fallback") }
            for byte in 0..<8 where frame.guarded[out*8+byte] != frame.bilinear[out*8+byte] {
                throw FXError.failed("revealed fallback did not copy current-only bilinear")
            }
            for c in 0..<3 {
                let difference=abs(Double(fxHalf(frame.upscaled,out,c,channels:4))-Double(fxHalf(fresh,out,c,channels:4)))
                guard difference.isFinite else { throw FXError.failed("nonfinite reveal output") }
                sum += difference*difference; maximum=max(maximum,difference); count+=1
            }
        }}
    }}
    guard count>100 else { throw FXError.failed("reveal output comparison coverage") }
    return [Double(count/3),sqrt(sum/Double(count)),maximum]
}
private func fxMatrixValues(_ m: simd_float4x4) -> [Float] {
    var r=[Float](); for c in 0..<4 { for i in 0..<4 { r.append(m[c][i]) } }; return r
}

private final class FXEvidence {
    let directory: URL
    private var written=0
    private let cap=256*1024*1024
    static let labels=["stationary0","stationary1","moving","reveal-before","reveal-after","cut","quality","resize"]
    static let suffixes=["color.rgba16f","depth.f32","static.rgba32f","car.rgba32f","car-id.r16u",
                         "motion.rg16f","reactive.r8u-padded","category.r16u","metalfx.rgba16f","bilinear.rgba16f",
                         "guarded.rgba16f","fallback.r16u","json"]
    init(_ url: URL) throws {
        let names=Self.labels.flatMap { label in Self.suffixes.map { "\(label)-\($0)" } } +
            ["reveal-fresh.rgba16f","cut-fresh.rgba16f","resize-fresh.rgba16f","quality-native.rgba16f","manifest.json","failure.txt"]
        var isDirectory: ObjCBool=false
        guard url.path.utf8.count<=4096,FileManager.default.fileExists(atPath:url.path,isDirectory:&isDirectory),isDirectory.boolValue,
              names.allSatisfy({ !FileManager.default.fileExists(atPath:url.appendingPathComponent($0).path) }) else {
            throw FXError.failed("evidence directory must exist and output names must be unused")
        }
        directory=url
    }
    func put(_ name: String, _ data: Data) throws {
        guard data.count<=cap-written else { throw FXError.failed("evidence byte cap") }
        try data.write(to:directory.appendingPathComponent(name),options:.withoutOverwriting); written+=data.count
    }
    func save(_ label: String,_ frame: FXFrame,previous: FXFrame?,width: Int,height: Int) throws {
        guard Self.labels.contains(label),frame.upscaled.count==width*height*4*8 else { throw FXError.failed("evidence frame") }
        var data:[(String,Data)]=[("color.rgba16f",frame.source.color),("depth.f32",frame.source.depth),
            ("static.rgba32f",frame.staticMotion),("car.rgba32f",frame.source.motion),("car-id.r16u",frame.source.identity),
            ("motion.rg16f",frame.motion),("reactive.r8u-padded",frame.reactive),("category.r16u",frame.category),
            ("metalfx.rgba16f",frame.upscaled),("bilinear.rgba16f",frame.bilinear)]
        if ["moving","reveal-after","cut","quality","resize"].contains(label) {
            data.append(("guarded.rgba16f",frame.guarded)); data.append(("fallback.r16u",frame.fallback))
        }
        for (suffix,bytes) in data { try put("\(label)-\(suffix)",bytes) }
        func part(_ p: StreetRigidFixturePart) -> [Float] {
            [p.originHeading.x,p.originHeading.y,p.originHeading.z,p.originHeading.w,
             p.scaleMaterial.x,p.scaleMaterial.y,p.scaleMaterial.z,p.scaleMaterial.w]
        }
        var metadata:[String:Any]=["inputSize":[width,height],"outputSize":[width*2,height*2],
                                   "maskBytesPerRow":((width+255)/256)*256,"jitter":[frame.jitter.x,frame.jitter.y],
                                   "reset":frame.reset,"actorStatus":frame.source.status.rawValue,
                                   "cameraStatus":String(describing:frame.source.cameraStatus),
                                   "currentCameraColumnMajor":fxMatrixValues(frame.source.current),
                                   "parts":frame.source.parts.map(part)]
        if let prior=previous { metadata["previousJitter"]=[prior.jitter.x,prior.jitter.y] }
        if let prior=frame.source.previous { metadata["previousCameraColumnMajor"]=fxMatrixValues(prior) }
        if let prior=frame.source.previousParts { metadata["previousParts"]=prior.map(part) }
        try put("\(label)-json",JSONSerialization.data(withJSONObject:metadata,options:[.prettyPrinted,.sortedKeys]))
    }
    func fail(_ error: Error) { try? put("failure.txt",Data((String(describing:error)+"\n").utf8)) }
}
private func fxHalton(_ n: Int,_ base: Int) -> Float {
    var i=n,result: Float=0,fraction: Float=1
    while i>0 { fraction /= Float(base); result += fraction*Float(i%base); i /= base }
    return result
}
private func fxDifference(_ a: Data,_ b: Data) throws -> (Double,Double) {
    guard a.count==b.count,a.count.isMultiple(of:8),!a.isEmpty else { throw FXError.failed("comparison dimensions") }
    var sum=0.0,maximum=0.0
    for p in 0..<(a.count/8) { for c in 0..<3 {
        let x=Double(fxHalf(a,p,c,channels:4)),y=Double(fxHalf(b,p,c,channels:4))
        guard x.isFinite,y.isFinite else { throw FXError.failed("nonfinite reset comparison") }
        let e=abs(x-y); sum+=e*e; maximum=max(maximum,e)
    }}
    return (sqrt(sum/Double(a.count/8*3)),maximum)
}
private func fxAggregate(_ records: [[String:[Double]]],_ key: String) -> [Double] {
    var n=0.0,a=0.0,b=0.0,c=0.0,d=0.0
    for record in records {
        guard let v=record[key],v.count==5 else { continue }
        n += v[0]; a += v[0]*v[1]*v[1]; b += v[0]*v[2]*v[2]; c += v[0]*v[3]*v[3]; d += v[0]*v[4]*v[4]
    }
    return n>0 ? [n,sqrt(a/n),sqrt(b/n),sqrt(c/n),sqrt(d/n)] : [0,0,0,0,0]
}
private func fxStats(_ values: [Double]) throws -> [Double] {
    guard let stats=FrameStatistics(milliseconds:values) else { throw FXError.failed("timing samples") }
    return [stats.medianMilliseconds,stats.p95Milliseconds]
}

@available(macOS 14.4, *)
private func runFXPilotImpl(evidence: FXEvidence?) throws {
    let (layout,material,initial)=try fxFixture(), width=640,height=360
    let pilot=try FXHarness(layout:layout,material:material,width:width,height:height)
    var scene=initial
    let a=try pilot.draw(scene,jitter:[-0.25,-0.25])
    try evidence?.save("stationary0",a,previous:nil,width:width,height:height)
    let av=try fxValidate(a,previous:nil,width:width,height:height)
    guard a.reset,av.categoryCounts[1]==0,av.categoryCounts[3]==0 else { throw FXError.failed("initial reset/mask") }
    let b=try pilot.draw(scene,jitter:[0.25,0.25])
    try evidence?.save("stationary1",b,previous:a,width:width,height:height)
    let bv=try fxValidate(b,previous:a,width:width,height:height)
    guard !b.reset else { throw FXError.failed("stationary history unexpectedly reset") }
    do {
        _=try pilot.draw(scene,jitter:[.nan,0])
        throw FXError.failed("nonfinite jitter accepted")
    } catch FXError.failed(let message) where message=="jitter" { }
    try fxStationary(b,a,width:width,height:height)
    scene.player.position.y += 0.18; scene.car.position.y += 0.25; scene.car.heading = 0.30
    let moved=try pilot.draw(scene,jitter:[-0.2,0.1])
    try evidence?.save("moving",moved,previous:b,width:width,height:height)
    let mv=try fxValidate(moved,previous:b,width:width,height:height)
    print("Combined movement: category counts \(mv.categoryCounts), static oracle \(mv.staticChecks), car oracle \(mv.rigidChecks), max static/car error \(mv.maxStaticError)/\(mv.maxRigidError) px, half-motion conversion \(mv.maxCombineError) px.")

    scene.car.position=[6,-2]; scene.car.heading=0
    let before=try pilot.draw(scene,jitter:[-0.25,-0.25])
    try evidence?.save("reveal-before",before,previous:moved,width:width,height:height)
    scene.player.position.y += 0.05; scene.car.position=[6,2]
    let after=try pilot.draw(scene,jitter:[0.25,0.25])
    try evidence?.save("reveal-after",after,previous:before,width:width,height:height)
    let revealValidation=try fxValidate(after,previous:before,width:width,height:height)
    let exposed=try fxReveal(after,previous:before,width:width,height:height)
    print("Moving-car reveal: \(exposed) projected formerly-car pixels request full reactive fallback; categories \(revealValidation.categoryCounts); \(revealValidation.fallbackPixels) output pixels use current-only bilinear.")
    let freshReveal=try pilot.freshOutputForCurrent()
    try evidence?.put("reveal-fresh.rgba16f",freshReveal)
    let revealOutputDifference=try fxRevealOutputDifference(after,previous:before,fresh:freshReveal,width:width,height:height)
    print("Reveal raw MetalFX versus fresh scaler with identical current inputs [pixels, RGB RMS, max difference]: \(revealOutputDifference); every mapped output pixel copied current-only bilinear in the guarded result.")

    pilot.cut()
    let cut=try pilot.draw(scene,jitter:[0.125,-0.125])
    try evidence?.save("cut",cut,previous:nil,width:width,height:height)
    let cv=try fxValidate(cut,previous:nil,width:width,height:height)
    let freshCut=try pilot.freshOutputForCurrent()
    try evidence?.put("cut-fresh.rgba16f",freshCut)
    let cutDelta=try fxDifference(cut.upscaled,freshCut)
    guard cut.reset,cv.categoryCounts[1]==0,cv.categoryCounts[3]==0,cutDelta.1==0 else {
        throw FXError.failed("cut and fresh-scaler parity rms/max \(cutDelta)")
    }
    print("Cut: reset output equals a freshly created scaler byte-for-byte in RGB; no pixel advertises reusable motion history.")

    let resizeDelta: (Double,Double)
    do {
        let small=try FXHarness(layout:layout,material:material,width:384,height:216)
        let resize=try small.draw(scene,jitter:[0.125,-0.125])
        try evidence?.save("resize",resize,previous:nil,width:384,height:216)
        let sv=try fxValidate(resize,previous:nil,width:384,height:216)
        let smallControl=try small.freshOutputForCurrent()
        try evidence?.put("resize-fresh.rgba16f",smallControl)
        resizeDelta=try fxDifference(resize.upscaled,smallControl)
        guard resize.reset,sv.categoryCounts[1]==0,sv.categoryCounts[3]==0,resizeDelta.1==0 else {
            throw FXError.failed("resize recreation parity rms/max \(resizeDelta)")
        }
    }
    print("Recreation: 384×216 → 768×432 starts reset and matches a fresh scaler in RGB.")

    let native=try RigidMotionHarness(layout:layout,width:1280,height:720,frontageMaterial:material,colorFormat:.rgba16Float)
    pilot.cut(); native.cut(); scene=initial
    var quality=[[String:[Double]]](),lastQuality: FXFrame?,lastQualityPrevious: FXFrame?,previousQuality: FXFrame?,lastNative: RigidFrame?
    for i in 0..<32 {
        scene.player.position.y=Float(i)*0.012; scene.car.position.y = -1+Float(i)*0.045; scene.car.heading=Float(i)*0.006
        let jitter=SIMD2<Float>(fxHalton(i+1,2)-0.5,fxHalton(i+1,3)-0.5)
        let capture=i>=7 && (i-7)%4==0
        let frame=try pilot.draw(scene,jitter:jitter,capture:capture)
        if capture {
            let reference=try native.draw(scene,generation:1)
            let comparison=try fxCompare(frame,native:reference,width:width,height:height)
            quality.append(comparison)
            if i==31 { lastQuality=frame; lastQualityPrevious=previousQuality; lastNative=reference }
        }
        previousQuality=frame
    }
    guard let qualityFrame=lastQuality,let nativeFrame=lastNative,quality.count==7 else { throw FXError.failed("quality sample count") }
    try evidence?.save("quality",qualityFrame,previous:lastQualityPrevious,width:width,height:height)
    try evidence?.put("quality-native.rgba16f",nativeFrame.color)
    let qualityFallback=try fxCheckFallback(qualityFrame,width:width,height:height)
    let all=fxAggregate(quality,"all"),street=fxAggregate(quality,"staticEligibleInterior"),car=fxAggregate(quality,"carEligibleInterior")
    guard all[0]>1000,street[0]>1000,car[0]>100 else { throw FXError.failed("quality ROI coverage all/static/car \(all[0])/\(street[0])/\(car[0])") }
    print("32-frame moving scene, 7 same-frame native comparisons [pixels, bilinear RMS, MetalFX RMS, guarded RMS, MetalFX-vs-bilinear RMS]: all \(all), static eligible interiors \(street), car eligible interiors \(car). Native uses the same renderer/material and implicit mip policy at output resolution, so chosen mip levels can differ.")

    let neg=try FXHarness(layout:layout,material:material,width:width,height:height,jitterSign:-1)
    pilot.cut(); native.cut(); scene=initial
    var correct=[[String:[Double]]](),incorrect=[[String:[Double]]]()
    let nativeStill=try native.draw(scene,generation:1)
    for i in 0..<16 {
        let jitter=SIMD2<Float>(fxHalton(i+1,2)-0.5,fxHalton(i+1,3)-0.5)
        let capture=i>=7 && i%2==1
        let good=try pilot.draw(scene,jitter:jitter,capture:capture)
        let bad=try neg.draw(scene,jitter:jitter,capture:capture)
        if capture {
            guard good.source.color==bad.source.color,good.source.depth==bad.source.depth,good.motion==bad.motion,
                  good.reactive==bad.reactive else { throw FXError.failed("jitter sign control input mismatch") }
            guard good.upscaled != bad.upscaled else {
                throw FXError.failed("inverted jitter sign did not change the matched-input MetalFX output")
            }
            correct.append(try fxCompare(good,native:nativeStill,width:width,height:height))
            incorrect.append(try fxCompare(bad,native:nativeStill,width:width,height:height))
        }
    }
    let goodJitter=fxAggregate(correct,"all"),badJitter=fxAggregate(incorrect,"all")
    print("Stationary jitter-sign control [pixels, bilinear, MetalFX, guarded, difference RMS]: requested sign \(goodJitter), inverted sign \(badJitter).")

    pilot.cut(); scene=initial
    var scalerTime=[Double](),fallbackTime=[Double](),compositeTime=[Double](),mainTime=[Double](),carTime=[Double](),cpuTime=[Double]()
    for i in 0..<70 {
        scene.player.position.y=Float(i)*0.01; scene.car.position.y=Float(i)*0.02; scene.car.heading=Float(i)*0.002
        let jitter=SIMD2<Float>(fxHalton(i%32+1,2)-0.5,fxHalton(i%32+1,3)-0.5)
        let frame=try pilot.draw(scene,jitter:jitter,capture:false)
        if i>=10 { scalerTime.append(frame.scalerGPUms); fallbackTime.append(frame.fallbackGPUms); compositeTime.append(frame.compositeGPUms)
            mainTime.append(frame.source.mainGPUms); carTime.append(frame.source.passGPUms); cpuTime.append(frame.scalerCPUms) }
    }
    let sg=try fxStats(scalerTime),fg=try fxStats(fallbackTime),cg=try fxStats(compositeTime),mg=try fxStats(mainTime),rg=try fxStats(carTime),cpu=try fxStats(cpuTime)
    print("640×360 → 1280×720, 10 warmup + 60 measured, serial separate commands; GPU p50/p95 ms: main+static \(mg), car \(rg), combine+bilinear \(cg), MetalFX \(sg), current-only fallback \(fg); MetalFX CPU encode \(cpu). No display or thermal claim.")
    var manifest:[String:Any]=[:]
    manifest["inputSize"]=[width,height];manifest["outputSize"]=[width*2,height*2]
    manifest["jitterContract"]="raster shift equals MetalFX offset; vectors previous-current minus (previous raster shift-current raster shift); scale 1,1; default unjittered-vector mode"
    manifest["depth"]="depth32Float ordinary Metal depth; zero near, one far; isDepthReversed=false"
    manifest["categories"]=["0 unsupported/no projection","1 static projected + sampled visible","2 static projected + reactive","3 car projected + sampled visible","4 car projected + reactive","5 car no projection"]
    manifest["reactive"]="1 for unsupported or sampled ineligible; 0 for sampled eligible; MetalFX retains proprietary history policy"
    manifest["guardedOutput"]="4x4 input reactive footprint: any flagged input selects only jitter-corrected current bilinear; otherwise use raw MetalFX. This conservative dilation cannot detect incorrect eligible history, and the guarded result is not fed back into MetalFX's internal history."
    manifest["stationaryCategories"]=bv.categoryCounts;manifest["movingCategories"]=mv.categoryCounts
    manifest["staticOracleSamples"]=mv.staticChecks;manifest["carOracleSamples"]=mv.rigidChecks
    manifest["staticOracleMaxErrorPx"]=mv.maxStaticError;manifest["carOracleMaxErrorPx"]=mv.maxRigidError
    manifest["motionHalfMaxErrorPx"]=mv.maxCombineError;manifest["revealMotionHalfMaxErrorPx"]=revealValidation.maxCombineError
    manifest["revealedReactivePixels"]=exposed
    manifest["revealFallbackOutputPixels"]=revealValidation.fallbackPixels;manifest["qualityFallbackOutputPixels"]=qualityFallback
    manifest["revealFreshRegionalRGB"]=revealOutputDifference
    manifest["cutFreshRGBRMSMax"]=[cutDelta.0,cutDelta.1];manifest["resizeFreshRGBRMSMax"]=[resizeDelta.0,resizeDelta.1]
    manifest["qualityAll"]=all;manifest["qualityStaticInterior"]=street;manifest["qualityCarInterior"]=car
    manifest["qualityReference"]="same-scene unjittered 1280×720 engine render; identical material and implicit mip policy, but resolution changes derivatives and mip choice"
    manifest["qualityMeasuredFrames"]=[7,11,15,19,23,27,31];manifest["qualityPerFrame"]=quality
    manifest["jitterCorrectAll"]=goodJitter;manifest["jitterInvertedAll"]=badJitter
    manifest["jitterCorrectPerFrame"]=correct;manifest["jitterInvertedPerFrame"]=incorrect
    manifest["mainGPUms"]=mg;manifest["carGPUms"]=rg;manifest["combineAndBilinearGPUms"]=cg
    manifest["scalerGPUms"]=sg;manifest["fallbackGPUms"]=fg;manifest["scalerCPUms"]=cpu
    manifest["timing"]="10 warmup + 60 serial frames; p50/p95; separate command buffers; no readback in measured interval"
    manifest["memory"]="fixed application-owned input harness and composite/output resources 76,538,880 logical bytes at 640x360->1280x720; native control harness 79,257,600; fresh-scaler control temporarily adds 14,745,600 for output/readback; excludes MetalFX internal allocations, other harnesses, scene resources, CPU Data copies and driver overhead"
    manifest["limitations"]="Fixed synthetic car and material only; no generalized entity identity, transparent or deforming motion, exposure/reactive material tracking, demonstrated 4K, presentation, or production-quality validation."
    if let evidence { try evidence.put("manifest.json",JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys])) }
    print("MetalFX pilot completed synthetic offscreen checks only; its quality and limitations are recorded, not production adoption.")
}

func runFXPilot(evidenceDirectory: URL? = nil) throws {
    try fxValidateDimensionControls()
    guard #available(macOS 14.4, *) else { throw FXError.failed("reactive-mask API requires macOS 14.4") }
    let evidence=try evidenceDirectory.map(FXEvidence.init)
    do { try runFXPilotImpl(evidence:evidence) }
    catch { evidence?.fail(error); throw error }
}
