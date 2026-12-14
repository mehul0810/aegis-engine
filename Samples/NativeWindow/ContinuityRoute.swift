import AegisCore
import AegisMetal
import AegisPhysics
import AppKit
import Metal
import QuartzCore
import simd

/// A bounded visible route. The game owns its coordinate frame and collision scene.
@MainActor
final class ContinuityRoute {
    typealias Point = SIMD3<Double>
    static let base = WorldPosition(meters: [1e12, 0, -1e12])!
    static let boxID = SceneRenderIdentifier(rawValue: 103)!
    let renderer: SceneSnapshotRenderer
    let targets: SceneSnapshotRenderTargetSet
    let window: NSWindow?
    let layer = CAMetalLayer()
    let width = 640, height = 360
    private(set) var frameOrigin = base
    private var collision: PhysicsWorld
    private var floor: PhysicsBody

    static func lane(_ origin: WorldPosition) throws -> (PhysicsWorld, PhysicsBody) {
        guard let center = base.offset(by: [0, -1.75, -3])?.relative(to: origin, maximumAxisOffsetMeters: 16)
        else { throw RenderError.badCommand("Invalid route origin") }
        let world = try PhysicsWorld(maxBodies: 4)
        return (world, try world.createBox(position: center, halfExtent: [8, 0.5, 7], motion: .stationary))
    }

    func rebase(_ origin: WorldPosition) throws {
        let replacement = try Self.lane(origin)
        (collision, floor) = replacement
        frameOrigin = origin
    }

    init(visible: Bool) throws {
        (collision, floor) = try Self.lane(Self.base)
        renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb, meshes: SnapshotLabScene.makeMeshes())
        targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
                                                    width: width, height: height)
        guard visible else { window = nil; return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                          styleMask: [.titled], backing: .buffered, defer: false)
        self.window = window
        window.isReleasedWhenClosed = false
        window.title = "AEGIS · Origin continuity"
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm_srgb
        layer.framebufferOnly = false
        window.contentView?.layer = layer
        window.contentView?.wantsLayer = true
        layer.drawableSize = CGSize(width: width, height: height)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        CATransaction.flush()
    }

    func scene(_ tick: Int, position: WorldPosition, origin: WorldPosition) throws -> RenderSceneSnapshot {
        guard let source = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
                frameIdentifier: UInt64(tick), elapsedSeconds: 0), let view = source.views.first,
              let eye = Self.base.offset(by: [0, 1.5, 7.5]) else { throw RenderError.resources }
        let camera = SceneCameraPose(position: eye, orientation: view.currentCameraPose.orientation)
        guard let shifted = SceneRenderView(identifier: view.identifier, previousCameraPose: camera,
            currentCameraPose: camera, projection: view.projection, worldOrigin: origin,
            maximumAxisOffsetMeters: 32, directionalLight: view.directionalLight) else { throw RenderError.resources }
        let instances = try source.instances.map { item in
            let old = item.currentPose
            let point = item.entityIdentifier == Self.boxID ? position : Self.base.offset(by: old.position.meters)
            guard let point, let pose = SceneRenderPose(position: point, orientation: old.orientation, scale: old.scale)
            else { throw RenderError.resources }
            return SceneRenderInstance(identifier: item.identifier, entityIdentifier: item.entityIdentifier,
                meshIdentifier: item.meshIdentifier, previousPose: pose, currentPose: pose)
        }
        guard let result = RenderSceneSnapshot(frameIdentifier: UInt64(tick), interpolationAlpha: 1,
            views: [shifted], instances: instances,
            budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 3, maximumLogicalBytes: 65536)!)
        else { throw RenderError.resources }
        return result
    }

    func draw(_ snapshot: RenderSceneSnapshot, display: Bool) async throws -> Data {
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let stats = try renderer.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
                                        pass: targets.makeRenderPassDescriptor(), frame: frame)
        let bytes = width * height * 4
        guard stats.submittedInstances == snapshot.instances.count,
              let buffer = renderer.device.makeBuffer(length: bytes, options: .storageModeShared)
        else { throw RenderError.resources }
        let drawable = display ? layer.nextDrawable() : nil
        guard !display || drawable != nil else { throw RenderError.badCommand("No drawable") }
        try frame.withBlitCommandEncoder { blit in
            let size = MTLSize(width: width, height: height, depth: 1)
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: size, to: buffer, destinationOffset: 0, destinationBytesPerRow: width * 4,
                      destinationBytesPerImage: bytes)
            if let drawable {
                blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                          sourceSize: size, to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: .init())
            }
        }
        if let drawable {
            try frame.present(drawable)
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        CATransaction.flush()
        guard frame.status == .completed else { throw RenderError.resources }
        if let drawable {
            for _ in 0..<100 where drawable.presentedTime <= 0 { try await Task.sleep(for: .milliseconds(10)) }
            guard drawable.presentedTime > 0 else { throw RenderError.badCommand("Presentation timed out, visible: \(window?.occlusionState.contains(.visible) == true)") }
        }
        return Data(bytes: buffer.contents(), count: bytes)
    }

    func traverse() async throws {
        var clock = FixedStepClock()
        var crossings = 0
        var previous: Data?
        for tick in 1...32 {
            guard clock.advance(elapsedSeconds: 1.0 / 60).fixedSteps == 1 else { throw RenderError.resources }
            let x = Double(min(tick, 32 - tick)) / 8 + 1
            let point = Self.base.offset(by: [x, -0.375, -5.75])!
            let origin = Self.base.offset(by: [x >= 2 ? 4 : 0, 0, 0])!
            if origin != frameOrigin {
                let before = frameOrigin
                do {
                    try rebase(Self.base.offset(by: [100, 0, 0])!)
                    throw RenderError.resources
                } catch RenderError.badCommand { }
                guard frameOrigin == before else { throw RenderError.resources }
                try rebase(origin)
                crossings += 1
            }
            guard let local = point.relative(to: frameOrigin, maximumAxisOffsetMeters: 16),
                  frameOrigin.offset(by: Point(local)) == point,
                  let hit = try collision.raycast(from: local, displacement: [0, -2, 0]),
                  hit.body == floor, abs(hit.position.y + 1.25) <= 0.001,
                  let worldHit = frameOrigin.offset(by: Point(hit.position)),
                  simd_distance(worldHit.meters, point.meters - [0, 0.875, 0]) <= 0.001
            else { throw RenderError.badCommand("Collision origin mismatch") }
            let snapshot = try scene(tick, position: point, origin: frameOrigin)
            guard snapshot.instances.filter({ $0.entityIdentifier == Self.boxID && $0.currentPose.position == point }).count == 1
            else { throw RenderError.resources }
            let reference = try await draw(scene(tick, position: point, origin: Self.base), display: false)
            let presented = try await draw(snapshot, display: window != nil)
            guard reference == presented, presented != previous else { throw RenderError.badCommand("Pixel discontinuity at \(tick)") }
            previous = presented
        }
        guard crossings == 2, frameOrigin == Self.base else { throw RenderError.resources }
        print("32 \(window == nil ? "offscreen" : "presented") ticks, 2 crossings, 2 invalid origins rejected, exact reference pixels")
    }

    static func run() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        var result: Result<Void, Error>?
        Task { @MainActor in
            do {
                let route = try ContinuityRoute(visible: true)
                defer { route.window?.close() }
                try await route.traverse()
                result = .success(())
            } catch { result = .failure(error) }
            app.stop(nil)
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                app.postEvent(event, atStart: true)
            }
        }
        app.run()
        guard let result else { throw RenderError.resources }
        try result.get()
    }
}
