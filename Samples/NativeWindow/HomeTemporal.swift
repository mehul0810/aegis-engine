import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import simd

extension HomeScene {
    // The house has a fixed zero origin and alpha 1. Project both silhouettes into
    // the current view, including pixels uncovered by object motion. A near-plane
    // crossing or an unbounded edit must discard the entire history instead.
    private func reactiveBounds(_ changed: [SceneRenderInstance], vp: simd_float4x4,
                                width: Int, height: Int, perTriangle: Bool = true) -> [MTLRegion]? {
        guard changed.count <= 8 else { return nil }
        var regions = [MTLRegion]()
        for item in changed {
            guard let mesh = meshes.first(where: { $0.identifier == item.meshIdentifier })?.mesh else { return nil }
            let pose = item.currentPose
            let rotation = simd_quatf(vector: pose.orientation.xyzw)
            let translation = HomePoint(pose.position.meters)
            var projected = [SIMD2<Float>]()
            projected.reserveCapacity(mesh.vertices.count)
            for vertex in mesh.vertices {
                let point = translation + rotation.act(vertex.position * pose.scale)
                let clip = vp * SIMD4<Float>(point, 1)
                guard clip.w > 0, clip.z > 0 else { return nil }
                let uv = SIMD2<Float>(clip.x, -clip.y) / clip.w * 0.5 + 0.5
                guard uv.x.isFinite, uv.y.isFinite else { return nil }
                projected.append(uv)
            }
            // Bound work even for a mesh replacement. The coarse option is a
            // control for measuring how much untouched history we preserve.
            guard mesh.indices.count <= 12288 else { return nil }
            let step = perTriangle ? 3 : mesh.indices.count
            for start in stride(from: 0, to: mesh.indices.count, by: step) {
                var low = SIMD2<Float>(repeating: 2), high = SIMD2<Float>(repeating: -1)
                for index in mesh.indices[start..<(start+step)] {
                    let uv = projected[Int(index)]
                    low = simd_min(low, uv)
                    high = simd_max(high, uv)
                }
                let margin = SIMD2<Float>(5/Float(width),5/Float(height))
                if high.x < -margin.x || low.x > 1+margin.x ||
                    high.y < -margin.y || low.y > 1+margin.y { continue }
                // Dilate for jitter and sample support, keeping conversion bounded.
                let x = max(0, Int(max(0,low.x) * Float(width)) - 4)
                let y = max(0, Int(max(0,low.y) * Float(height)) - 4)
                let right = min(width, Int(min(1,high.x) * Float(width)) + 5)
                let bottom = min(height, Int(min(1,high.y) * Float(height)) + 5)
                guard right > x, bottom > y else { continue }
                regions.append(MTLRegionMake2D(x,y,right-x,bottom-y))
            }
        }
        return regions
    }

    /// Preserve the camera-only control, then advance the playable pool scene.
    /// Depth reprojection cannot follow changed poses or swapped wave meshes.
    func verifyTemporal(paired: Bool = false) throws {
        let width = 3840, height = 2160, w = 2560, h = 1440
        let limits = try Self.limits()
        let renderer = try SceneSnapshotRenderer(color: .rgba16Float,meshes: meshes,
            budget: limits.rendererBudget,sharedBudget: limits.sharedBudget)
        let device = renderer.device
        // Two 2560x1440 R8 surfaces (upload and mask) fit the same 96 MiB
        // logical budget alongside motion and output. All submissions are serial.
        let budget = 96*1024*1024
        let scaler: HDRTemporalUpscalePass
        do {
            scaler = try HDRTemporalUpscalePass(device: device,inputWidth: w,inputHeight: h,
                outputWidth: width,outputHeight: height,reactive: true,maximumTextureBytes: budget-2*w*h)
        } catch HDRTemporalUpscalePass.Failure.unsupported {
            scaler = try HDRTemporalUpscalePass(device: device,inputWidth: w,inputHeight: h,
                outputWidth: width,outputHeight: height,maximumTextureBytes: budget)
        }
        func target(_ format: MTLPixelFormat,_ usage: MTLTextureUsage, native: Bool = false) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,width: native ? width : w,height: native ? height : h,mipmapped: false)
            d.storageMode = .private
            d.usage = usage.union([.renderTarget,.shaderRead])
            guard let texture = device.makeTexture(descriptor:d) else { throw RenderError.resources }
            return texture
        }
        let mask = try scaler.requiredReactiveUsage.map { try target(.r8Unorm,$0) }
        let upload = mask == nil ? nil : device.makeBuffer(length:w*h,options:.storageModeShared)
        guard mask == nil || upload != nil else { throw RenderError.resources }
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
        // Paired diagnostic only. One extra 4K RGBA16F + depth32F pair,
        // independent of the original 96 MiB scaler admission limit.
        var reference: MTLRenderPassDescriptor?
        if paired {
            guard ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"]?.isEmpty == false,
                  width*height*12 <= 96*1024*1024,
                  let native = pass.copy() as? MTLRenderPassDescriptor else {
                throw HomeCheckError.failed("paired check needs an evidence directory and 4K target budget")
            }
            native.colorAttachments[0].texture = try target(.rgba16Float,[],native:true)
            native.depthAttachment.texture = try target(.depth32Float,[],native:true)
            reference = native
        }
        func read(_ output: any MTLTexture, into command: any MTLCommandBuffer) throws {
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            blit.copy(from:output,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(),
                      sourceSize:MTLSize(width:width,height:height,depth:1),to:buffer,destinationOffset:0,
                      destinationBytesPerRow:width*8,destinationBytesPerImage:width*height*8)
            blit.endEncoding()
        }
        func sdr() throws -> Data {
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
            return bytes
        }
        let phases: [SIMD2<Float>] = [[0,-0.167],[-0.25,0.167],[0.25,-0.389],[-0.375,-0.056],
                                       [0.125,0.278],[-0.125,-0.278],[0.375,0.056],[-0.4375,0.389]]
        var captures = [(String,Data)]()
        let start = ContinuousClock.now
        var previous = [SceneRenderInstance]()
        var firstInput: SHA256.Digest?
        for i in 0...21 {
            let cut = i == 0 || i == 16 || i == 17 || i == 21
            switch i {
            case 0...16:
                walk.state.player = [i == 16 ? 0 : Float(i)*0.038,0,13.8]
                walk.state.pitch = 0.23
            case 17, 21:
                if i == 17 {
                    try walk.update([.focus(true), .key(2,down:true)],time:0)
                } else {
                    try walk.update([.key(15,down:true), .key(15,down:false)],time:1)
                }
                walk.state.player = [0,0,-14.36]
                walk.state.yaw = .pi
                walk.state.pitch = 0.12
            case 18:
                try walk.update([],time:3.1/60)
                try walk.update([],time:7.1/60)
                guard walk.ticks == 7, walk.moving else { throw HomeCheckError.failed("deck strafe") }
            case 19:
                try walk.update([.key(2,down:false)],time:8.1/60)
                guard walk.ticks == 8 else { throw HomeCheckError.failed("pool advance") }
            default: break // Repeat the changed scene to verify history resumes.
            }
            let jitter = phases[cut ? 0 : i%8]
            guard let snapshot = snapshot(16/9,UInt64(i+1)) else { throw HomeCheckError.failed("HDR view") }
            let changed = previous != snapshot.instances
            let replaced = previous.map(\.meshIdentifier) != snapshot.instances.map(\.meshIdentifier)
            guard (cut || changed) == (cut || i == 18 || i == 19),
                  i != 18 || !replaced, i != 19 || replaced
            else { throw HomeCheckError.failed("unexpected scene history at \(i)") }
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let vp = try renderer.encodeTemporalInput(snapshot:snapshot,viewIdentifier:SnapshotLabScene.viewID,
                                                      pass:pass,frame:frame,jitter:jitter)
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed, let command = queue.makeCommandBuffer()
            else { throw HomeCheckError.failed("temporal input") }
            if cut {
                // Reuse the serial output staging buffer before the scaler runs.
                guard let read = queue.makeCommandBuffer(), let blit = read.makeBlitCommandEncoder()
                else { throw RenderError.resources }
                for (texture,offset,stride) in [(color,0,8),(depth,w*h*8,4)] {
                    blit.copy(from:texture,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(),
                              sourceSize:MTLSize(width:w,height:h,depth:1),to:buffer,destinationOffset:offset,
                              destinationBytesPerRow:w*stride,destinationBytesPerImage:w*h*stride)
                }
                blit.endEncoding()
                read.commit()
                read.waitUntilCompleted()
                guard read.status == .completed else { throw RenderError.resources }
                let digest = SHA256.hash(data:Data(bytesNoCopy:buffer.contents(),count:w*h*12,deallocator:.none))
                if i == 0 || i == 17 { firstInput = digest }
                else if firstInput != digest { throw HomeCheckError.failed("HDR or depth input mismatch at cut \(i)") }
            }
            var reset = cut || changed
            if let mask, let upload {
                if i == 0 {
                    guard scaler.encode(source:color,depth:depth,viewProjection:vp,reset:true,
                        jitter:jitter,reactiveMask:color,command:command) == nil
                    else { throw HomeCheckError.failed("wrong mask format accepted") }
                }
                memset(upload.contents(), 0, w*h)
                if changed && !cut {
                    let old = previous.filter { !snapshot.instances.contains($0) }
                    let new = snapshot.instances.filter { !previous.contains($0) }
                    if let regions = reactiveBounds(old+new, vp:vp, width:w, height:h),
                       let coarse = reactiveBounds(old+new, vp:vp, width:w, height:h, perTriangle:false) {
                        func coverage(_ bounds: [MTLRegion]) -> Int {
                            memset(upload.contents(), 0, w*h)
                            for r in bounds {
                                for row in r.origin.y..<(r.origin.y+r.size.height) {
                                    memset(upload.contents().advanced(by:row*w+r.origin.x),255,r.size.width)
                                }
                            }
                            let pixels = upload.contents().assumingMemoryBound(to:UInt8.self)
                            return UnsafeBufferPointer(start:pixels,count:w*h).reduce(0) { $0 + ($1 == 255 ? 1 : 0) }
                        }
                        let reference = coverage(coarse)
                        let area = coverage(regions)
                        guard area <= reference, i != 19 || area < reference else {
                            throw HomeCheckError.failed("reactive mask did not preserve more pool history")
                        }
                        guard !old.isEmpty, !new.isEmpty, area > 0, area < w*h/2 else {
                            throw HomeCheckError.failed("invalid reactive coverage")
                        }
                        print("MetalFX reactive pixels at frame \(i): \(area) / \(w*h), coarse \(reference)")
                        reset = false
                    }
                    guard !reset else { throw HomeCheckError.failed("missing local history") }
                }
                guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.resources }
                blit.copy(from:upload,sourceOffset:0,sourceBytesPerRow:w,sourceBytesPerImage:w*h,
                          sourceSize:MTLSize(width:w,height:h,depth:1),to:mask,destinationSlice:0,
                          destinationLevel:0,destinationOrigin:MTLOrigin())
                blit.endEncoding()
            }
            previous = snapshot.instances
            guard let output = scaler.encode(source:color,depth:depth,viewProjection:vp,reset:reset,
                                               jitter:jitter,reactiveMask:mask,command:command), scaler.lastReset == reset
            else { throw HomeCheckError.failed("temporal admission or history") }
            let checkpoint = cut || i == 15 || i == 19
            let capture = checkpoint || (paired && (i == 18 || i == 20))
            guard let sample = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            sample.copy(from:scaler.motion,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:w/2,y:h/2,z:0),
                        sourceSize:MTLSize(width:1,height:1,depth:1),to:probe,destinationOffset:0,
                        destinationBytesPerRow:256,destinationBytesPerImage:256)
            sample.endEncoding()
            if capture {
                try read(output, into:command)
            }
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw HomeCheckError.failed("MetalFX submission") }
            // At the centre of this view the previous position lies to the right
            // during the lateral walk. Jitter alone must generate no motion at a cut.
            let motion = probe.contents().load(as: SIMD2<Float16>.self)
            let still = reset || i == 19 || i == 20
            let range: ClosedRange<Float16> = i == 18 ? 5...65 : 1...12
            guard abs(motion.y) < 0.05, still ? abs(motion.x) < 0.05 : range.contains(motion.x)
            else { throw HomeCheckError.failed("camera motion at \(i): \(motion)") }
            if capture {
                let bytes = try sdr()
                // Preserve the original six-output cut and history checks.
                if checkpoint { captures.append(("metalFX\(i)",bytes)) }
                if let reference {
                    if !checkpoint {
                        try writeWeatherCaptures([("metalFX\(i)",bytes)],width:width,height:height)
                    }
                    // Reuse the completed readback buffer only after copying the
                    // reconstructed pixels. No reference enters scaler history.
                    let native = try renderer.beginFrame()
                    defer { native.abandon() }
                    _ = try renderer.encodeTemporalInput(snapshot:snapshot,viewIdentifier:SnapshotLabScene.viewID,
                        pass:reference,frame:native,jitter:.zero)
                    try native.submit()
                    try native.waitUntilCompleted()
                    guard native.status == .completed, let copy = queue.makeCommandBuffer(),
                          let texture = reference.colorAttachments[0].texture else { throw RenderError.resources }
                    try read(texture, into:copy)
                    copy.commit()
                    copy.waitUntilCompleted()
                    guard copy.status == .completed else { throw RenderError.resources }
                    try writeWeatherCaptures([("native\(i)",try sdr())],width:width,height:height)
                }
            }
        }
        for startIndex in [0,3] {
            let (name,first) = captures[startIndex]
            guard first != captures[startIndex+1].1 else {
                throw HomeCheckError.failed("MetalFX no movement after \(name)")
            }
            let replay = captures[startIndex+2].1
            guard first == replay else {
                let offset = first.indices.first { $0 >= replay.count || first[$0] != replay[$0] } ?? first.count
                let changed = zip(first,replay).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
                throw HomeCheckError.failed("MetalFX reset (\(changed) bytes changed) after \(name), first differing byte \(offset)")
            }
        }
        let readbacks = paired ? "eight output and eight native readbacks with partial PNG I/O" : "six output readbacks"
        print("MetalFX 2560x1440 to 3840x2160, pan, deck strafe, pose and wave \(mask == nil ? "resets" : "reactive masks"), history reuse and replay, 22 serial frames including \(readbacks), four input checks and conversion: \(start.duration(to:.now))")
        try writeWeatherCaptures(captures,width:width,height:height)
    }
}
