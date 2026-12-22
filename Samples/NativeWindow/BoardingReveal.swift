import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

/// Offscreen reference readback only. All views use the same locked camera,
/// frame, pose and lighting. Classify reveals from native depth independently
/// of MetalFX motion and the candidate mask.
struct BoardingReveal {
    private static let pixels = 1280 * 720
    private enum Plane: String, CaseIterable {
        case before, after, empty, reference, baseline, candidate, corrected, mask
        var size: Int {
            switch self {
            case .before, .after, .empty: return pixels * 4
            case .mask: return 768 * 360 // Blit row padding.
            default: return pixels * 8
            }
        }
        var offset: Int { Plane.allCases.prefix { $0 != self }.reduce(0) { $0 + $1.size } }
        var suffix: String {
            switch self {
            case .before, .after, .empty: return "depth32f"
            case .mask: return "r8"
            default: return "rgba16f"
            }
        }
    }
    private let readback: any MTLBuffer
    private let scaler: HDRTemporalUpscalePass
    private let native = MTLRenderPassDescriptor()

    init(device: any MTLDevice) throws {
        scaler = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, revealMode: .localCorrection2x, maximumTextureBytes: 17 << 20)
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 1280, height: 720, mipmapped: false)
            info.storageMode = .private
            info.usage = .renderTarget
            guard let texture = device.makeTexture(descriptor: info) else { throw SceneSnapshotRendererError.resourceAllocation }
            return texture
        }
        let bytes = Plane.allCases.reduce(0) { $0 + $1.size }
        guard let buffer = device.makeBuffer(length: bytes, options: .storageModeShared)
        else { throw SceneSnapshotRendererError.resourceAllocation }
        readback = buffer
        native.colorAttachments[0].texture = try target(.rgba16Float)
        native.colorAttachments[0].loadAction = .clear
        native.colorAttachments[0].storeAction = .store
        native.depthAttachment.texture = try target(.depth32Float)
        native.depthAttachment.loadAction = .clear
        native.depthAttachment.storeAction = .store
        native.depthAttachment.clearDepth = 1
    }

    private func copy(_ texture: any MTLTexture, to plane: Plane, on frame: SceneSnapshotFrame) throws {
        let small = plane == .mask
        guard texture.width == (small ? 640 : 1280), texture.height == (small ? 360 : 720)
        else { throw SceneSnapshotRendererError.invalidRenderTarget }
        try frame.withBlitCommandEncoder {
            $0.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                    sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                    to: readback, destinationOffset: plane.offset, destinationBytesPerRow: plane.size / texture.height,
                    destinationBytesPerImage: plane.size)
        }
    }

    /// Reuse the two staging planes only after the reveal files have been copied.
    func verifyNativeGlass(opaque: RenderSceneSnapshot, glass: RenderSceneSnapshot,
                           renderer: SceneSnapshotRenderer, view: SceneRenderIdentifier) throws -> Int {
        let failure = InteractionSimulation.Failure.verificationFailed
        func draw(_ snapshot: RenderSceneSnapshot, into plane: Plane) throws {
            let frame = try renderer.beginFrame()
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: view, pass: native, frame: frame)
            guard let color = native.colorAttachments[0].texture else { throw failure }
            try copy(color, to: plane, on: frame)
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed else { throw failure }
        }
        try draw(opaque, into: .candidate)
        try draw(glass, into: .corrected)
        let before = readback.contents().advanced(by: Plane.candidate.offset).assumingMemoryBound(to: SIMD4<Float16>.self)
        let after = readback.contents().advanced(by: Plane.corrected.offset).assumingMemoryBound(to: SIMD4<Float16>.self)
        var changed = 0
        for i in 0..<Self.pixels {
            let delta = abs(SIMD4<Float>(after[i]) - SIMD4<Float>(before[i]))
            guard delta.x.isFinite, delta.y.isFinite, delta.z.isFinite, delta.w.isFinite else { throw failure }
            if max(delta.x, delta.y, delta.z) > 0.001 { changed += 1 }
        }
        guard changed > 100 else { throw failure }
        return changed
    }

    func captureEmptyScene(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                           view: SceneRenderIdentifier) throws {
        let frame = try renderer.beginFrame()
        _ = try renderer.encode(snapshot: snapshot, viewIdentifier: view, pass: native, frame: frame)
        guard let depth = native.depthAttachment.texture else { throw SceneSnapshotRendererError.invalidRenderTarget }
        try copy(depth, to: .empty, on: frame)
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw InteractionSimulation.Failure.verificationFailed }
    }

    func captureBaseline(_ output: any MTLTexture, frame: SceneSnapshotFrame) throws {
        try copy(output, to: .baseline, on: frame)
    }

    func compare(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                 input: MTLRenderPassDescriptor, view: SceneRenderIdentifier) throws {
        let tick = snapshot.frameIdentifier
        let failure = InteractionSimulation.Failure.verificationFailed
        guard (1...3).contains(tick), let mask = scaler.depthReactiveMask else { throw failure }
        let frame = try renderer.beginFrame()
        let output = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: view, pass: input,
                                                frame: frame, scaler: scaler, cameraCutEpoch: 0)
        guard scaler.lastReset == (tick == 1) else { throw failure }
        try copy(mask, to: .mask, on: frame)
        if tick == 2 {
            guard let raw = scaler.uncorrectedOutput else { throw failure }
            try copy(raw, to: .candidate, on: frame)
            try copy(output, to: .corrected, on: frame)
        }
        if tick <= 2 {
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: view, pass: native, frame: frame)
            guard let depth = native.depthAttachment.texture, let color = native.colorAttachments[0].texture
            else { throw failure }
            try copy(depth, to: tick == 1 ? .before : .after, on: frame)
            if tick == 2 { try copy(color, to: .reference, on: frame) }
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw failure }
        let start = readback.contents().advanced(by: Plane.mask.offset).assumingMemoryBound(to: UInt8.self)
        var marked = 0
        for y in 0..<360 {
            for x in 0..<640 {
                let value = start[y * 768 + x]
                guard value == 0 || value == 255 else { throw failure }
                if value == 255 { marked += 1 }
            }
        }
        if tick == 2 {
            guard (20...23040).contains(marked) else { throw failure }
            try report(marked)
        } else {
            guard marked == (tick == 1 ? 640*360 : 0) else { throw failure }
        }
    }

    private func report(_ marked: Int) throws {
        let failure = InteractionSimulation.Failure.verificationFailed
        let data = readback.contents()
        let before = data.advanced(by: Plane.before.offset).assumingMemoryBound(to: Float.self)
        let after = data.advanced(by: Plane.after.offset).assumingMemoryBound(to: Float.self)
        let empty = data.advanced(by: Plane.empty.offset).assumingMemoryBound(to: Float.self)
        let images = [Plane.reference, .baseline, .candidate, .corrected].map {
            data.advanced(by: $0.offset).assumingMemoryBound(to: SIMD4<Float16>.self)
        }
        var whole = SIMD3<Double>.zero, reveal = SIMD3<Double>.zero
        var background = SIMD3<Double>.zero
        var count = 0, exposed = 0
        for i in 0..<Self.pixels {
            guard (0...1).contains(before[i]), (0...1).contains(after[i]), (0...1).contains(empty[i]) else { throw failure }
            func rgb(_ image: Int) throws -> SIMD3<Float> {
                let value = SIMD4<Float>(images[image][i])
                guard value.x.isFinite, value.y.isFinite, value.z.isFinite else { throw failure }
                let positive = simd_max(SIMD3(value.x, value.y, value.z), .zero)
                return positive / (1 + positive)
            }
            let reference = try rgb(0)
            let error = try SIMD3<Double>(Double(simd_reduce_add(abs(rgb(1) - reference))),
                                          Double(simd_reduce_add(abs(rgb(2) - reference))),
                                          Double(simd_reduce_add(abs(rgb(3) - reference)))) / 3
            whole += error
            if after[i] - before[i] > 0.0002 {
                reveal += error
                count += 1
                if abs(after[i] - empty[i]) <= Float.ulpOfOne / 2 {
                    background += error
                    exposed += 1
                }
            }
        }
        guard count >= 20, exposed >= 20 else { throw failure }
        whole /= Double(Self.pixels)
        reveal /= Double(count)
        background /= Double(exposed)
        print("Exposed background", exposed, "MAE", background.x, background.y)
        let corrected = background.z <= background.y && background.z <= background.x + 0.002 &&
            reveal.z <= reveal.x + 0.002 && whole.z <= whole.x + 0.002
        print("Local correction MAE", background.z, reveal.z, whole.z, corrected ? "within-budget" : "rejected")
        let accepted = background.y <= background.x + 0.002 &&
            reveal.y <= reveal.x + 0.002 && whole.y <= whole.x + 0.002
        print("Boarding reveal", count, "marked", marked, "MAE", reveal.x, reveal.y,
              "whole", whole.x, whole.y, "comparison", accepted ? "within-budget" : "rejected")
    }

    func files() -> [(String, Data)] {
        Plane.allCases.map { plane in
            let start = readback.contents().advanced(by: plane.offset)
            var bytes = Data()
            if plane == .mask {
                for y in 0..<360 {
                    bytes.append(start.advanced(by: y*768).assumingMemoryBound(to: UInt8.self), count: 640)
                }
            } else {
                bytes = Data(bytes: start, count: plane.size)
            }
            return ("reveal-" + plane.rawValue + "." + plane.suffix, bytes)
        }
    }
}
