import AegisCore
import AegisMetal
import AppKit
import MetalKit
import QuartzCore

@MainActor
private final class StreetView: MTKView {
    private var down: Set<UInt16> = []
    private var interaction = false
    private var wantsReset = false
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 0, 1, 2, 13, 123...126: down.insert(event.keyCode)
        case 14: if !event.isARepeat { interaction = true }
        case 15: if !event.isARepeat { wantsReset = true }
        case 53: window?.close()
        default: super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if down.remove(event.keyCode) == nil { super.keyUp(with: event) }
    }

    override func resignFirstResponder() -> Bool {
        clearInput()
        return super.resignFirstResponder()
    }

    func clearInput() {
        down.removeAll(keepingCapacity: true)
        interaction = false
        wantsReset = false
    }

    func takeInput() -> (Controls, Bool) {
        let throttle = (down.contains(13) || down.contains(126) ? 1 : 0)
            - (down.contains(1) || down.contains(125) ? 1 : 0)
        let steer = (down.contains(2) || down.contains(124) ? 1 : 0)
            - (down.contains(0) || down.contains(123) ? 1 : 0)
        let input = Controls(throttle: Float(throttle), steer: Float(steer), interact: interaction)
        let reset = wantsReset
        interaction = false
        wantsReset = false
        return (input, reset)
    }
}

@MainActor
private final class Driver: NSObject, @preconcurrency MTKViewDelegate {
    let renderer: StreetRenderer
    private let title: String
    var simulation: StreetSimulation
    private var lastFrame = CACurrentMediaTime()
    private let submissionSlots = DispatchSemaphore(value: 3)

    init(renderer: StreetRenderer, layout: StreetLayout, title: String) {
        self.renderer = renderer
        self.title = title
        simulation = StreetSimulation(layout: layout)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let view = view as? StreetView else { return }
        let now = CACurrentMediaTime()
        let dt = now - lastFrame
        lastFrame = now
        let (input, restart) = view.takeInput()
        if restart { simulation = StreetSimulation(layout: simulation.layout) }
        simulation.advance(elapsed: dt, controls: input)
        // Clear one-shot buttons even if two independent presses arrive on adjacent render frames.
        simulation.advance(elapsed: 0, controls: Controls())
        let scene = simulation.snapshot
        let stage = scene.goalReached ? "Route complete • R to replay" :
            (scene.driving ? "Drive to the green road markers" : "Walk to the car and press E")
        let title = "\(title)   |   \(stage)   |   WASD / arrows · E enter/exit"
        if view.window?.title != title { view.window?.title = title }
        guard view.drawableSize.height > 0, submissionSlots.wait(timeout: .now()) == .success else { return }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let command = renderer.queue.makeCommandBuffer(),
              renderer.encode(scene: scene, aspect: Float(view.drawableSize.width / view.drawableSize.height),
                              pass: pass, command: command) else {
            submissionSlots.signal()
            return
        }
        let slots = submissionSlots
        command.addCompletedHandler { _ in slots.signal() }
        command.present(drawable)
        command.commit()
    }
}

@MainActor
private final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let layout: StreetLayout
    private let title: String
    private var view: StreetView?
    private var window: NSWindow?
    private var driver: Driver?

    init(layout: StreetLayout, title: String) {
        self.layout = layout
        self.title = title
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let renderer = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout)
            let scene = StreetView(frame: NSRect(x: 0, y: 0, width: 1200, height: 760), device: renderer.device)
            scene.colorPixelFormat = .bgra8Unorm_srgb
            scene.depthStencilPixelFormat = StreetRenderer.depthFormat
            scene.clearColor = StreetRenderer.sky
            scene.preferredFramesPerSecond = 30
            let coordinator = Driver(renderer: renderer, layout: layout, title: title)
            scene.delegate = coordinator
            let w = NSWindow(contentRect: scene.frame, styleMask: [.titled,.closable,.resizable,.miniaturizable],
                             backing: .buffered, defer: false)
            w.minSize = NSSize(width: 640, height: 400)
            w.title = title
            w.center()
            w.contentView = scene
            w.delegate = self
            view = scene
            window = w
            driver = coordinator
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(scene)
            NSApp.activate(ignoringOtherApps: true)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func windowDidResignKey(_ notification: Notification) { view?.clearInput() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Native AppKit host for the current street lab. Call on the main thread; this owns the app loop.
/// This is the first consumer seam, not a stable or general-purpose engine SDK.
@MainActor
public enum NativeStreetApp {
    public static func run(layout: StreetLayout, title: String) {
        let app = NSApplication.shared
        let delegate = Application(layout: layout, title: title)
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
