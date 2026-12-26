import AegisCore
import AegisMetal
import Metal
import XCTest

final class AnalyticParticlePassTests: XCTestCase {
    private func emitter(_ id: UInt64, burst: Int? = nil, mask: UInt64 = .max) -> AnalyticParticleEmitter {
        AnalyticParticleEmitter(identifier: .init(rawValue: id)!, birthTick: 10, burstCount: burst,
            ratePerSecond: 60, lifetimeTicks: 60, origin: WorldPosition(meters: [0,0,-4])!,
            velocity: .zero, velocityVariation: .zero, acceleration: .zero,
            linearColor: [1,0,0], sizePixels: [12,12], seed: 1, visibilityMask: mask)!
    }

    func testExactBirthAndRetireTicksAndBoundedFrame() {
        let continuous = emitter(1), burst = emitter(2, burst: 2)
        XCTAssertEqual(continuous.liveCount(at: 9), 0)
        XCTAssertEqual(continuous.liveCount(at: 10), 1)
        XCTAssertEqual(continuous.liveCount(at: 69), 60)
        XCTAssertEqual(continuous.liveCount(at: 70), 60)
        XCTAssertEqual(continuous.liveCount(at: UInt32.max), 60)
        XCTAssertEqual(burst.liveCount(at: 10), 1)
        XCTAssertEqual(burst.liveCount(at: 11), 2)
        XCTAssertEqual(burst.liveCount(at: 70), 1)
        XCTAssertEqual(burst.liveCount(at: 71), 0)
        XCTAssertNil(AnalyticParticleFrame(generation: 1, frameIdentifier: 1, tick: 11,
                                           emitters: [burst,burst]))
        XCTAssertNil(AnalyticParticleFrame(generation: 0, frameIdentifier: 1, tick: 11, emitters: []))
        XCTAssertNil(AnalyticParticleEmitter(identifier: .init(rawValue: 3)!, birthTick: 1,
            ratePerSecond: 240, lifetimeTicks: 600, origin: WorldPosition(meters: .zero)!,
            velocity: .zero, velocityVariation: .zero, acceleration: .zero,
            linearColor: [1,1,1], sizePixels: [1,1], seed: 0))
    }

    func testMovingSourceVelocityContract() throws {
        let position = try XCTUnwrap(WorldPosition(meters: [1, 0, -4]))
        let id = try XCTUnwrap(SceneRenderIdentifier(rawValue: 4))
        func source(_ speed: Float) -> AnalyticParticleEmitter? {
            AnalyticParticleEmitter(identifier: id, birthTick: 0,
                ratePerSecond: 60, lifetimeTicks: 60, origin: position,
                velocity: .zero, velocityVariation: .zero, acceleration: .zero,
                linearColor: [1,0,0], sizePixels: [4,4], seed: 2,
                sourceVelocity: [speed,0,0])
        }
        let moving = try XCTUnwrap(source(1))
        XCTAssertEqual(moving.sourceVelocity, SIMD3<Float>(1,0,0))
        XCTAssertEqual(moving.liveCount(at: 60), 60)
        XCTAssertNil(source(.nan))
        XCTAssertNil(source(65))
        XCTAssertEqual(emitter(1).sourceVelocity, .zero)
    }

    func testFrameOwnedDrawCappedAndGenerationRefused() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let owner = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: [])
        let pass = try AnalyticParticlePass(device: device, colorFormat: .bgra8Unorm_srgb)
        let camera = SceneCameraPose(position: WorldPosition(meters: .zero)!, orientation: .identity)
        let view = try XCTUnwrap(SceneRenderView(identifier: .init(rawValue: 1)!,
            previousCameraPose: camera, currentCameraPose: camera,
            projection: ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi/3,
                aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100)!,
            worldOrigin: camera.position, maximumAxisOffsetMeters: 100))
        func texture(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: 64, height: 64, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        let color = try texture(.bgra8Unorm_srgb), depth = try texture(.depth32Float)
        let frame = try owner.beginFrame()
        let clear = MTLRenderPassDescriptor()
        clear.colorAttachments[0].texture = color
        clear.colorAttachments[0].loadAction = .clear
        clear.colorAttachments[0].storeAction = .store
        clear.colorAttachments[0].clearColor = MTLClearColorMake(0,0,0,1)
        clear.depthAttachment.texture = depth
        clear.depthAttachment.loadAction = .clear
        clear.depthAttachment.storeAction = .store
        clear.depthAttachment.clearDepth = 1
        try frame.withRenderCommandEncoder(descriptor: clear) { _ in }
        let particles = try XCTUnwrap(AnalyticParticleFrame(generation: 2, frameIdentifier: 8,
            tick: 11, emitters: [emitter(2, burst: 2), emitter(1), emitter(3, mask: 2)]))
        func encode(_ generation: UInt64, _ id: UInt64, _ cap: Int) -> AnalyticParticlePass.Statistics? {
            pass.encode(particles: particles, generation: generation, frameIdentifier: id, view: view,
                alpha: 1, layerMask: 1, maximumParticles: cap, color: color, depth: depth, frame: frame)
        }
        XCTAssertNil(encode(1,8,2))
        XCTAssertNil(encode(2,7,2))
        XCTAssertEqual(encode(2,8,0)?.submitted, 0)
        let stats = try XCTUnwrap(encode(2,8,2))
        XCTAssertEqual(stats.live, 4)
        XCTAssertEqual(stats.submitted, 2)
        XCTAssertEqual(stats.drawCalls, 2)
        XCTAssertEqual(stats.dropped, 2)
        let readback = try XCTUnwrap(device.makeBuffer(length: 64*64*4, options: .storageModeShared))
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                sourceSize: MTLSize(width: 64,height: 64,depth: 1), to: readback,
                destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 64*256)
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed)
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[(32*64+32)*4+2], 0)
        XCTAssertEqual(bytes[2], 0)
        XCTAssertNil(encode(2,8,2))
    }
}
