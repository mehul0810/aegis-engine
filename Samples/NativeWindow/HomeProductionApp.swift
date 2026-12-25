import AegisCore
import AegisMetal
import AegisPlatform
import AppKit
import MetalKit
import MetalFX
import simd

/// Interactive native macOS window running Courtyard House on the latest AEGIS
/// Forward+ V2 engine stack (CSM, Probe GI, Clustered Lights, Hi-Z, GTAO/SSR/Fog,
/// optional MetalFX 2×, HDR Bloom, AgX tone mapping, Spatial Audio, and live HUD).
@MainActor
final class HomeProductionApp: NSObject, NSApplicationDelegate, NSWindowDelegate, MTKViewDelegate {
    private let scene: HomeScene
    private let audio = HomeAudio()
    private var renderer: HomeProductionRenderer?
    private var cachedOutput: (any MTLTexture)?
    private var window: NSWindow?
    private var mtkView: MTKView?
    private var headingLabel: NSTextField?
    private var hintLabel: NSTextField?
    private var promptLabel: NSTextField?
    private var eventMonitors: [Any] = []
    private var pendingEvents: [ActionInputEvent] = []
    private var frameID: UInt64 = 1
    private var startTime = ContinuousClock.now
    private var lastFrameTime = 0.0
    private var lastHUDUpdate = 0.0
    private let useMetalFX: Bool

    init(scene: HomeScene, useMetalFX: Bool) {
        self.scene = scene
        self.useMetalFX = useMetalFX
    }

    static func run(scene: HomeScene, useMetalFX: Bool = true) throws {
        let delegate = HomeProductionApp(scene: scene, useMetalFX: useMetalFX)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let device = MTLCreateSystemDefaultDevice() else {
            fputs("Metal device unavailable\n", stderr)
            NSApp.terminate(nil)
            return
        }
        let rect = NSRect(x: 120, y: 120, width: 1280, height: 720)
        let win = NSWindow(contentRect: rect,
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = "AEGIS · Courtyard House (Forward+ V2)"
        win.delegate = self

        let container = NSView(frame: rect)
        container.autoresizingMask = [.width, .height]
        let view = MTKView(frame: container.bounds, device: device)
        view.autoresizingMask = [.width, .height]
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 60
        view.delegate = self
        container.addSubview(view)

        let hud = buildHUD(width: rect.width)
        container.addSubview(hud)
        win.contentView = container
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
        self.mtkView = view

        installKeyboardMonitors()

        let settings: HomeProductionRenderer.Settings = useMetalFX && MTLFXTemporalScalerDescriptor.supportsDevice(device)
            ? HomeProductionRenderer.Settings(
                renderWidth: 960, renderHeight: 540, useMetalFX2x: true, useHiZOcclusion: true,
                enableCSM: true, enableProbeGI: true, enableScreenSpaceEffects: true, shadowResolution: 2048)
            : .interactive1080p
        do {
            let built = try HomeProductionRenderer(device: device, home: scene, settings: settings)
            self.renderer = built
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm_srgb,
                width: settings.outputWidth, height: settings.outputHeight, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            guard let output = device.makeTexture(descriptor: desc) else {
                throw HomeCheckError.failed("Could not allocate the presentation target")
            }
            self.cachedOutput = output
            // Keep a complete fixed-resolution drawable. The layer scales it to the view.
            view.autoResizeDrawable = false
            view.drawableSize = CGSize(width: output.width, height: output.height)
            view.layer?.contentsGravity = .resize
            audio.startIfAvailable()
            audio.reset(walk: scene.walk)
            pendingEvents.append(.focus(true))
        } catch {
            fputs("Courtyard House V2 startup failed: \(error)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    private func buildHUD(width: CGFloat) -> NSView {
        let bar = NSView(frame: NSRect(x: 16, y: 16, width: min(width - 32, 860), height: 64))
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(calibratedWhite: 0.04, alpha: 0.62).cgColor
        bar.layer?.cornerRadius = 10
        bar.autoresizingMask = [.maxXMargin, .maxYMargin]

        let heading = NSTextField(labelWithString: scene.walk.state.goal)
        heading.frame = NSRect(x: 14, y: 36, width: 520, height: 20)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.textColor = .white
        bar.addSubview(heading)
        headingLabel = heading

        let prompt = NSTextField(labelWithString: "")
        prompt.frame = NSRect(x: 540, y: 36, width: 300, height: 20)
        prompt.alignment = .right
        prompt.font = .systemFont(ofSize: 12, weight: .semibold)
        prompt.textColor = NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.45, alpha: 1.0)
        bar.addSubview(prompt)
        promptLabel = prompt

        let hint = NSTextField(labelWithString: "WASD move · Arrows look · Space run · E interact · C view · G swap · T weather · L lamps · R reset")
        hint.frame = NSRect(x: 14, y: 12, width: 830, height: 18)
        hint.font = .systemFont(ofSize: 11, weight: .regular)
        hint.textColor = NSColor(calibratedWhite: 0.88, alpha: 0.9)
        bar.addSubview(hint)
        hintLabel = hint

        return bar
    }

    private func installKeyboardMonitors() {
        if let downMon = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            if event.keyCode == 53 { // Escape closes cleanly
                NSApp.terminate(nil)
                return nil
            }
            if !event.isARepeat {
                self?.pendingEvents.append(.key(event.keyCode, down: true))
            }
            return nil
        }) {
            eventMonitors.append(downMon)
        }
        if let upMon = NSEvent.addLocalMonitorForEvents(matching: .keyUp, handler: { [weak self] event in
            self?.pendingEvents.append(.key(event.keyCode, down: false))
            return nil
        }) {
            eventMonitors.append(upMon)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        pendingEvents.append(.focus(true))
    }

    func windowDidResignKey(_ notification: Notification) {
        pendingEvents.append(.focus(false))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        for mon in eventMonitors { NSEvent.removeMonitor(mon) }
        eventMonitors.removeAll()
        audio.stop()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let renderer, let target = cachedOutput, let drawable = view.currentDrawable else { return }
        let d = startTime.duration(to: .now)
        let elapsed = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        let dt = Float(max(1.0 / 240.0, min(0.1, elapsed - lastFrameTime)))
        lastFrameTime = elapsed

        let events = pendingEvents
        pendingEvents.removeAll(keepingCapacity: true)
        try? scene.walk.update(events, time: elapsed)

        let aspect = Float(max(view.bounds.width, 1) / max(view.bounds.height, 1))
        if let snap = scene.snapshot(aspect, frameID), let v = snap.views.first {
            let pos = SIMD3<Float>(v.currentCameraPose.position.meters)
            let fwd = simd_quatf(vector: v.currentCameraPose.orientation.xyzw).act(SIMD3<Float>(0, 0, -1))
            audio.update(walk: scene.walk, cameraPos: pos, cameraForward: fwd,
                         weather: renderer.weatherState, elapsedSeconds: elapsed)
        }

        if let tel = try? renderer.renderFrame(
            home: scene, output: target, aspect: aspect, frameID: frameID, snapWeatherToMode: false, dt: dt) {
            if let cmd = renderer.queue.makeCommandBuffer(),
               let blit = cmd.makeBlitCommandEncoder() {
                blit.copy(from: target, to: drawable.texture)
                blit.endEncoding()
                cmd.present(drawable)
                cmd.commit()
            }
            if elapsed - lastHUDUpdate >= 0.15 {
                lastHUDUpdate = elapsed
                let weatherLabel = scene.walk.state.weather == 1 ? "Rain" : (scene.walk.state.weather == 2 ? "Night" : "Clear")
                headingLabel?.stringValue = "\(scene.walk.state.goal)  ·  \(weatherLabel)"
                promptLabel?.stringValue = scene.walk.interaction.map { "E  \($0)" } ?? scene.walk.companionActivity
                hintLabel?.stringValue = String(
                    format: "WASD move · Arrows look · Space run · C view · G swap · T sky · L lights · R reset  [GPU %.1f ms · %d lights] %@",
                    tel.gpuMilliseconds, tel.localLightCount, scene.walk.saveMessage)
            }
        }
        frameID &+= 1
    }
}
