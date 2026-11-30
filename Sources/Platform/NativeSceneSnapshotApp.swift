import AegisCore
import AegisMetal
import AppKit
import MetalKit
import QuartzCore

public typealias NativeSceneSnapshotProvider = @MainActor (
    _ aspectRatio: Float,
    _ frameIdentifier: UInt64,
    _ elapsedSeconds: Double
) -> RenderSceneSnapshot?

/// Native host for a game-owned generic scene snapshot. This is an experimental integration seam,
/// not a stable engine SDK. Scene rules and asset ownership remain with the caller.
@MainActor
public enum NativeSceneSnapshotApp {
    public static func run(meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier,
                           title: String, snapshotProvider: @escaping NativeSceneSnapshotProvider) {
        let app = NSApplication.shared
        let delegate = SnapshotApplication(meshes: meshes, viewIdentifier: viewIdentifier,
                                           title: title, snapshotProvider: snapshotProvider)
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        delegate.shutdown()
        app.delegate = nil
    }
}

struct SnapshotTargetResizeRetryGate {
    static let retryIntervalSeconds = 1.0

    private struct Extent: Equatable {
        let width: Int
        let height: Int
    }

    private var failedExtent: Extent?
    private var nextRetryAt: Double?

    func shouldAttempt(width: Int, height: Int, now: Double) -> Bool {
        guard failedExtent == Extent(width: width, height: height), let nextRetryAt else { return true }
        return now >= nextRetryAt
    }

    mutating func recordFailure(width: Int, height: Int, now: Double) {
        failedExtent = Extent(width: width, height: height)
        nextRetryAt = now + Self.retryIntervalSeconds
    }

    mutating func recordSuccess() {
        failedExtent = nil
        nextRetryAt = nil
    }
}

struct SnapshotTargetResizeTiming {
    private struct Extent: Equatable {
        let width: Int
        let height: Int
    }

    private var pendingExtent: Extent?
    private var startedAt: Double?

    mutating func begin(width: Int, height: Int, at now: Double) {
        let extent = Extent(width: width, height: height)
        guard pendingExtent != extent else { return }
        pendingExtent = extent
        startedAt = now
    }

    func elapsedMilliseconds(width: Int, height: Int, at now: Double, fallback: Double) -> Double {
        guard pendingExtent == Extent(width: width, height: height), let startedAt else {
            return (now - fallback) * 1_000
        }
        return (now - startedAt) * 1_000
    }

    mutating func clear() {
        pendingExtent = nil
        startedAt = nil
    }
}

@MainActor
private final class SnapshotApplication: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let meshes: [SceneRenderMesh]
    private let viewIdentifier: SceneRenderIdentifier
    private let title: String
    private let snapshotProvider: NativeSceneSnapshotProvider
    private var runtime: EngineRuntime?
    private var view: MTKView?
    private var window: NSWindow?
    private var driver: SnapshotDriver?
    private var isShuttingDown = false

    init(meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier, title: String,
         snapshotProvider: @escaping NativeSceneSnapshotProvider) {
        self.meshes = meshes
        self.viewIdentifier = viewIdentifier
        self.title = title
        self.snapshotProvider = snapshotProvider
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let runtime = EngineRuntime(configuration: .nativeLab)
            try runtime.start()
            self.runtime = runtime
            let renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb, meshes: meshes)
            let rendererHandle = try runtime.retainResource(renderer)
            let sceneView = MTKView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800),
                                    device: renderer.device)
            sceneView.colorPixelFormat = .bgra8Unorm_srgb
            sceneView.depthStencilPixelFormat = .invalid
            sceneView.framebufferOnly = false
            sceneView.preferredFramesPerSecond = 60
            let coordinator = SnapshotDriver(renderer: rendererHandle, viewIdentifier: viewIdentifier,
                                             snapshotProvider: snapshotProvider)
            sceneView.delegate = coordinator

            let window = NSWindow(contentRect: sceneView.frame,
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.minSize = NSSize(width: 640, height: 400)
            window.title = title
            window.center()
            window.contentView = sceneView
            window.delegate = self
            view = sceneView
            self.window = window
            driver = coordinator
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            print("Generic scene host: requested 60 FPS; graph color/depth targets resize to the drawable.")
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        shutdown()
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        view?.delegate = nil
        view?.isPaused = true
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        driver = nil
        view = nil
        window = nil
        _ = runtime?.shutdown()
        runtime = nil
    }
}

@MainActor
private final class SnapshotDriver: NSObject, MTKViewDelegate {
    private let rendererHandle: EngineResourceHandle<SceneSnapshotRenderer>
    private let viewIdentifier: SceneRenderIdentifier
    private let snapshotProvider: NativeSceneSnapshotProvider
    private let submissionSlots = DispatchSemaphore(value: 3)
    private var targets: SceneSnapshotRenderTargetSet?
    private var resizeRetryGate = SnapshotTargetResizeRetryGate()
    private var resizeTiming = SnapshotTargetResizeTiming()
    private var frameIdentifier: UInt64 = 0
    private let startTime = CACurrentMediaTime()
    private var lastFailureReportAt: Double?

    init(renderer: EngineResourceHandle<SceneSnapshotRenderer>, viewIdentifier: SceneRenderIdentifier,
         snapshotProvider: @escaping NativeSceneSnapshotProvider) {
        rendererHandle = renderer
        self.viewIdentifier = viewIdentifier
        self.snapshotProvider = snapshotProvider
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let renderer = rendererHandle.resource,
              let drawable = view.currentDrawable else { return }
        let width = drawable.texture.width
        let height = drawable.texture.height
        guard let targets = targetSet(width: width, height: height, device: renderer.device) else { return }
        guard submissionSlots.wait(timeout: .now()) == .success else { return }

        guard width > 0, height > 0,
              let snapshot = snapshotProvider(Float(width) / Float(height), frameIdentifier,
                                              CACurrentMediaTime() - startTime),
              let command = renderer.queue.makeCommandBuffer() else {
            submissionSlots.signal()
            return
        }
        frameIdentifier &+= 1
        command.addCompletedHandler { [weak self, submissionSlots] completed in
            submissionSlots.signal()
            guard completed.status == .error else { return }
            let message = completed.error?.localizedDescription ?? "Metal command buffer failed without details."
            Task { @MainActor [weak self] in self?.reportFrameFailure(message) }
        }

        do {
            let pass = targets.makeRenderPassDescriptor(clearColor: MTLClearColorMake(0.035, 0.055, 0.085, 1))
            _ = try renderer.encode(snapshot: snapshot, viewIdentifier: viewIdentifier,
                                    renderTargets: targets, pass: pass, command: command)
            guard let blit = command.makeBlitCommandEncoder() else {
                reportFrameFailure("Metal could not create a blit encoder for the drawable.")
                command.commit()
                return
            }
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            command.present(drawable)
            command.commit()
        } catch {
            reportFrameFailure("Scene encode was rejected: \(error)")
            command.commit()
        }
    }

    private func targetSet(width: Int, height: Int, device: any MTLDevice)
        -> SceneSnapshotRenderTargetSet? {
        if let targets, targets.width == width, targets.height == height {
            resizeTiming.clear()
            return targets
        }
        let now = ProcessInfo.processInfo.systemUptime
        resizeTiming.begin(width: width, height: height, at: now)
        guard resizeRetryGate.shouldAttempt(width: width, height: height, now: now) else { return nil }

        // Wait without blocking AppKit. A retry proceeds only after every command using the old
        // generation has completed, bounding resize overlap to the old and new target sets.
        var drainedSlots = 0
        while drainedSlots < 3 {
            guard submissionSlots.wait(timeout: .now()) == .success else {
                for _ in 0..<drainedSlots { submissionSlots.signal() }
                return nil
            }
            drainedSlots += 1
        }
        defer { for _ in 0..<drainedSlots { submissionSlots.signal() } }

        let allocationStart = ProcessInfo.processInfo.systemUptime
        do {
            let next = try targets?.resized(width: width, height: height)
                ?? SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                width: width, height: height)
            self.targets = next
            resizeRetryGate.recordSuccess()
            let now = ProcessInfo.processInfo.systemUptime
            let allocationMilliseconds = (now - allocationStart) * 1_000
            let resizeMilliseconds = resizeTiming.elapsedMilliseconds(
                width: width, height: height, at: now, fallback: allocationStart
            )
            resizeTiming.clear()
            print(String(format: "Graph targets %dx%d: %.3f ms extent-to-ready, %.3f ms allocation, %d logical / %d heap bytes, %d reserved / %d peak aggregate bytes",
                         width, height, resizeMilliseconds, allocationMilliseconds,
                         next.logicalByteCount, next.allocatedByteCount,
                         next.residencyBudget.reservedByteCount,
                         next.residencyBudget.peakReservedByteCount))
            return next
        } catch {
            resizeRetryGate.recordFailure(width: width, height: height, now: ProcessInfo.processInfo.systemUptime)
            print("Graph targets \(width)x\(height) rejected: \(error)")
            return nil
        }
    }

    private func reportFrameFailure(_ message: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if let lastFailureReportAt, now - lastFailureReportAt < 1 { return }
        lastFailureReportAt = now
        print("Generic scene frame failed: \(message)")
    }
}
