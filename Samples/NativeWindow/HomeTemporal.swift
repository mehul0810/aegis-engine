import AegisCore
import AegisMetal
import Foundation
import Metal

extension HomeScene {
    /// Only the camera moves. Keep the entire property at one simulation tick.
    /// The regular house renderer remains available without MetalFX.
    func verifyTemporal() throws {
        let width = 3840, height = 2160, w = 2560, h = 1440
        let limits = try limits()
        let renderer = try SceneSnapshotRenderer(color: .rgba16Float,meshes: meshes,
            budget: limits.rendererBudget,sharedBudget: limits.sharedBudget)
        let device = renderer.device
        let scaler = try HDRTemporalUpscalePass(device: device,inputWidth: w,inputHeight: h,
            outputWidth: width,outputHeight: height,maximumTextureBytes: 96*1024*1024)
        func target(_ format: MTLPixelFormat,_ usage: MTLTextureUsage) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,width: w,height: h,mipmapped: false)
            d.storageMode = .private
            d.usage = usage.union([.renderTarget,.shaderRead])
            guard let texture = device.makeTexture(descriptor:d) else { throw RenderError.resources }
            return texture
        }
        let color = try target(.rgba16Float,scaler.requiredInputUsage)
        let depth = try target(.depth32Float,scaler.requiredDepthUsage)
        guard let queue = device.makeCommandQueue(),
              let probe = device.makeBuffer(length:256,options:.storageModeShared),
              let buffer = device.makeBuffer(length:width*height*8,options:.storageModeShared)
        else { throw RenderError.resources }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.48,0.69,0.91,1)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        let phases: [SIMD2<Float>] = [[0,-0.167],[-0.25,0.167],[0.25,-0.389],[-0.375,-0.056],
                                       [0.125,0.278],[-0.125,-0.278],[0.375,0.056],[-0.4375,0.389]]
        var captures = [(String,Data)]()
        let start = ContinuousClock.now
        for i in 0...16 {
            let cut = i == 0 || i == 16
            walk.state.player = [i == 16 ? 0 : Float(i)*0.038,0,13.8]
            walk.state.pitch = 0.23
            let jitter = phases[i%8]
            guard let snapshot = snapshot(16/9,UInt64(i+1)) else { throw HomeCheckError.failed("HDR view") }
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let vp = try renderer.encodeTemporalInput(snapshot:snapshot,viewIdentifier:SnapshotLabScene.viewID,
                                                      pass:pass,frame:frame,jitter:jitter)
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed, let command = queue.makeCommandBuffer(),
                  let output = scaler.encode(source:color,depth:depth,viewProjection:vp,reset:cut,
                                               jitter:jitter,command:command), scaler.lastReset == cut
            else { throw HomeCheckError.failed("temporal admission or history") }
            let capture = cut || i == 15
            guard let sample = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            sample.copy(from:scaler.motion,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:w/2,y:h/2,z:0),
                        sourceSize:MTLSize(width:1,height:1,depth:1),to:probe,destinationOffset:0,
                        destinationBytesPerRow:256,destinationBytesPerImage:256)
            sample.endEncoding()
            if capture {
                guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.resources }
                blit.copy(from:output,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(),
                          sourceSize:MTLSize(width:width,height:height,depth:1),to:buffer,destinationOffset:0,
                          destinationBytesPerRow:width*8,destinationBytesPerImage:width*height*8)
                blit.endEncoding()
            }
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw HomeCheckError.failed("MetalFX submission") }
            // At the centre of this view the previous position lies to the right
            // during the lateral walk. Jitter alone must generate no motion at a cut.
            let motion = probe.contents().load(as: SIMD2<Float16>.self)
            guard abs(motion.y) < 0.05, cut ? abs(motion.x) < 0.05 : (1...12).contains(motion.x)
            else { throw HomeCheckError.failed("camera motion at \(i): \(motion)") }
            if capture {
                let pixels = buffer.contents().bindMemory(to: SIMD4<Float16>.self,capacity:width*height)
                var bytes = Data(capacity:width*height*4)
                for index in 0..<(width*height) {
                    let p = pixels[index]
                    guard p.x.isFinite && p.y.isFinite && p.z.isFinite else { throw HomeCheckError.failed("HDR pixels") }
                    for v in [p.z,p.y,p.x] {
                        let x = max(0,Float(v))
                        let y = x <= 0.0031308 ? 12.92*x : 1.055*pow(x,1/2.4)-0.055
                        bytes.append(UInt8(clamping:Int((255*y).rounded())))
                    }
                    bytes.append(255)
                }
                captures.append(("metalFX\(i)",bytes))
            }
        }
        guard captures[0].1 != captures[1].1, captures[0].1 == captures[2].1
        else { throw HomeCheckError.failed("MetalFX movement or cut mismatch") }
        print("MetalFX 2560x1440 to 3840x2160, camera pan and reset, 17 serial frames including three readbacks and conversion: \(start.duration(to:.now))")
        try writeWeatherCaptures(captures,width:width,height:height)
    }
}
