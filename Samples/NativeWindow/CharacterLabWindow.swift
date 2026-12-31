import AppKit
import MetalKit

/// Opt-in local viewer. Only the visible session and one replacement
/// candidate may overlap, sharing the same renderer residency budget.
@MainActor
final class CharacterLabWindow: MTKView, MTKViewDelegate, NSWindowDelegate, NSApplicationDelegate {
    private let state: CharacterLabInspectorState
    private let inspector: CharacterLabInspector
    private let guides = CharacterLabInspectorGuide()
    private var redraw = true
    private var viewportSamples = 1
    private let creator: CharacterCreator
    private var drag: (start: CGPoint, yaw: Float, design: CharacterDesign, point: CharacterDesign.Point?)?

    private init(state: CharacterLabInspectorState, size: CGSize) {
        self.state = state
        inspector = CharacterLabInspector(state: state)
        creator = CharacterCreator(state: state)
        super.init(frame: NSRect(origin: .zero, size: size), device: state.hero.renderer.device)
        colorPixelFormat = .bgra8Unorm_srgb
        depthStencilPixelFormat = .depth32Float
        preferredFramesPerSecond = 60
        autoResizeDrawable = false
        drawableSize = state.hero.model.detailed
            ? CGSize(width: 1280, height: 1792) : CGSize(width: 960, height: 1344)
        guides.frame = bounds
        guides.autoresizingMask = [.width, .height]
        guides.setAccessibilityElement(false)
        addSubview(guides)
        inspector.send = { [weak self] in self?.handle($0) }
        creator.send = inspector.send
        creator.snapshot = { [weak state] in
            guard let state else { throw CharacterLabAsset.Failure.invalidCapture }
            return try state.picture()
        }
        delegate = self
        setAccessibilityLabel("Character Lab viewport. Arrow keys select and orbit. Space plays or pauses.")
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError("No storyboard") }
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        let mark = state.showPoints ? guides.nearest(p) : nil
        drag = (p, state.yaw, state.design, mark)
        if let mark {
            handle(.beginEdit)
            handle(.point(mark))
            if !state.paused { handle(.seek(state.tick)) }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dx = p.x - drag.start.x, dy = p.y - drag.start.y
        if let mark = drag.point {
            let unit = 100 / CGFloat(CharacterSculpt.travel(mark))
            let pointsPerCM = max(1, bounds.height / 42)
            var next = drag.design
            func move(_ axis: Int, _ amount: CGFloat) {
                let value = drag.design[mark.key(axis)] + Int((amount * unit / pointsPerCM).rounded())
                guard value != drag.design[mark.key(axis)] else { return }
                next.set(mark, axis: axis, amount: value, mirror: state.mirror)
            }
            if event.modifierFlags.contains(.shift) { move(2, dy) }
            else { move(0, dx); move(1, dy / CGFloat(state.hero.heightScale)) }
            if next != state.design { handle(.edit(next)) }
        } else {
            handle(.orbit(drag.yaw - Float(dx / max(1, bounds.width)) * 3))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if drag?.point != nil { handle(.finishEdit) }
        drag = nil
    }

    static func run(url: URL, lashCoverage: Bool = false, project: CharacterDesign.Project? = nil) throws {
        let state = try CharacterLabInspectorState(
            url: url, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lashCoverage: lashCoverage, project: project)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1000, height: 800)
        let tools = CharacterStudioView.tools
        let height = min(800, visible.height - 46)
        let size = CGSize(width: min(visible.width - 12, tools + height / 1.4), height: height)
        let view = CharacterLabWindow(state: state, size: CGSize(width: height / 1.4, height: height))
        let root = CharacterStudioView(size: size, scenePanel: view.inspector, editorPanel: view.creator, viewport: view)
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        app.delegate = view
        view.creator.installMenus()
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = CGSize(width: min(size.width, tools + 280), height: min(size.height, 490))
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.delegate = view
        window.makeFirstResponder(view)
        try state.apply(.seek(0))
        try state.apply(.orbit(0))
        view.inspector.refresh()
        view.refreshTitle()
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        withExtendedLifetime(window) { app.run() }
    }

    private func refreshTitle() {
        let suffix = state.smoothMotion ? (viewportSamples == 4 ? " · Gaussian" : " · Single sample") : ""
        window?.title = "AEGIS Character Lab · \(state.hero.model.name) · \(state.scenario.label)" + suffix
    }

    private func handle(_ action: CharacterLabInspectorState.Action) {
        do {
            // Release the scratch portrait before a possible model replacement.
            let cancelled = creator.stopCasting(before: action)
            try state.apply(action)
            inspector.refresh()
            creator.refresh(error: cancelled ? "Cast cancelled before changing models. No files were saved." : nil)
            isPaused = false
            redraw = true
            refreshTitle()
            // AppKit tracks a continuous slider in its own run-loop mode.
            // Present the changed geometry even while the playback clock is paused.
            if case .edit = action, window?.isVisible == true, NSApp.currentEvent?.type == .leftMouseDragged {
                draw()
            }
        } catch {
            let message: String
            switch action {
            case .edit, .select, .clearDesign, .undo, .redo, .compare, .cancelEdit:
                message = "That combination could not be fitted. Reduce the adjustment and try again."
            case .key("b"):
                message = "Smoothing requires a detailed solo model and portrait resolve support."
            case .key, .camera:
                message = "View unavailable. Eye, hairline and fingertip views require a detailed solo model."
            default:
                message = "Could not switch. Check the matching model files and available budget. Keeping the current view."
            }
            inspector.refresh(error: message)
            creator.refresh(error: message)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: handle(.orbit(state.yaw - 0.13))
        case 124: handle(.orbit(state.yaw + 0.13))
        case 125, 126:
            if !event.isARepeat { handle(.next(event.keyCode == 125 ? 1 : -1)) }
        case 49: if !event.isARepeat { handle(.play) }
        case 53:
            if drag?.point != nil { handle(.cancelEdit); drag = nil }
            else { window?.performClose(nil) }
        default:
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if key == "b" || (key == "d" && state.scenario == .conversation) {
                if !event.isARepeat { handle(.key(key)) }
            } else if ["p", "h", "e", "g", "f", "l", ".", "r"].contains(key) { handle(.key(key)) }
            else { super.keyDown(with: event) }
        }
    }

    /// Route a pointer gesture through the actual viewport without ordering a window.
    static func checkDrag(state: CharacterLabInspectorState) throws {
        let view = CharacterLabWindow(state: state, size: CGSize(width: 500, height: 700))
        let studio = CharacterStudioView(size: CGSize(width: 1232, height: 700), scenePanel: view.inspector,
                                        editorPanel: view.creator, viewport: view)
        let panel = NSPanel(contentRect: studio.bounds, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = studio
        defer { view.isPaused = true; view.delegate = nil }
        let failure = CharacterLabAsset.Failure.invalidCapture
        for size in [CGSize(width: 1012, height: 500), CGSize(width: 1232, height: 700)] {
            panel.setContentSize(size)
            studio.layoutSubtreeIfNeeded()
            guard studio.scene.frame.maxX <= view.frame.minX + 0.01,
                  studio.creation.frame.minX + 0.01 >= view.frame.maxX,
                  studio.bounds.contains(view.frame), !panel.isVisible else { throw failure }
        }
        view.guides.update(state)
        guard let location = view.guides.points[.leftCheek] else { throw failure }
        let start = view.convert(location, to: nil)
        func event(_ type: NSEvent.EventType, _ dx: CGFloat) throws -> NSEvent {
            let position = NSPoint(x: start.x + dx, y: start.y)
            guard let event = NSEvent.mouseEvent(with: type, location: position, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: 1) else { throw failure }
            return event
        }
        view.mouseDown(with: try event(.leftMouseDown, 0))
        view.mouseDragged(with: try event(.leftMouseDragged, 4))
        view.mouseDragged(with: try event(.leftMouseDragged, 8))
        view.mouseUp(with: try event(.leftMouseUp, 8))
        guard state.point == .leftCheek, state.design["leftCheek.x"] > 0,
              state.design["rightCheek.x"] == -state.design["leftCheek.x"] else { throw failure }
        try state.apply(.undo)
        guard state.design.neutral else { throw failure }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.makeFirstResponder(self)
        return creator.confirmDiscard()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        window?.makeFirstResponder(self)
        return creator.confirmDiscard() ? .terminateNow : .terminateCancel
    }

    func windowWillClose(_ notification: Notification) {
        isPaused = true
        delegate = nil
        NSApplication.shared.stop(nil)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { redraw = true }

    func draw(in view: MTKView) {
        guard redraw || !state.paused,
              let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        state.advance(now: ProcessInfo.processInfo.systemUptime)
        do {
            try state.session.draw(tick: state.tick, yaw: state.yaw, light: state.light,
                                   portrait: state.camera == 1, hand: state.camera == 2,
                                   detail: state.detail, smoothMotion: state.smoothMotion, pass: pass) { try $0.present(drawable) }
            // A still export can replace the shared scratch target between draws.
            if redraw || viewportSamples != state.hero.samples {
                viewportSamples = state.hero.samples
                refreshTitle()
            }
            redraw = false
            guides.update(state)
            inspector.updateFrame()
        } catch {
            isPaused = true
            creator.refresh(error: "Render failed. Choose another subject to retry.")
            inspector.refresh(error: "Render failed. Choose a different subject or scenario to retry.")
        }
    }
}
