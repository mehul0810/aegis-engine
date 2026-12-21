import AegisMetal
import AppKit
import Metal
import QuartzCore
import os

/// Serial diagnostic only. A GPU completion cannot stand in for a displayed frame.
@MainActor
final class RoutePresentation {
    struct Ticket {
        let drawable: any CAMetalDrawable
        let registered = CACurrentMediaTime()
        let time = OSAllocatedUnfairLock<Double?>(initialState: nil)
    }

    let window: NSWindow
    private let layer = CAMetalLayer()
    private(set) var count = 0
    enum Failure: String, Error {
        case unavailableDrawable, zeroPresentationTime, invalidPresentationTime, presentationTimeout
    }
    private(set) var failure: Failure?
    private(set) var previous = 0.0

    init(device: any MTLDevice, width: Int, height: Int, preview: Bool) throws {
        guard let screen = NSScreen.main else { throw RenderError.badCommand("No active screen") }
        let scale = preview ? screen.backingScaleFactor : 1
        let rect = NSRect(x: screen.visibleFrame.minX + 12, y: screen.visibleFrame.minY + 12,
                          width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        if preview {
            let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false, screen: screen)
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.level = .floating
            panel.hasShadow = false
            window = panel
        } else {
            window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
            window.center()
        }
        window.isReleasedWhenClosed = false
        window.title = "AEGIS · Origin continuity"
        layer.device = device
        layer.pixelFormat = .bgra8Unorm_srgb
        layer.framebufferOnly = false
        layer.contentsScale = scale
        layer.frame = window.contentView?.bounds ?? .zero
        window.contentView?.layer = layer
        window.contentView?.wantsLayer = true
        layer.drawableSize = CGSize(width: width, height: height)
        if preview { window.orderFrontRegardless() } else { window.makeKeyAndOrderFront(nil) }
        window.displayIfNeeded()
        CATransaction.flush()
    }

    private var visible: Bool {
        window.isVisible && window.screen != nil && window.occlusionState.contains(.visible)
            && !layer.bounds.isEmpty
    }

    private var presentationState: String {
        let displayID = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let installedLayer = window.contentView?.layer === layer
        let display = displayID?.stringValue ?? "unknown"
        return "window=\(window.windowNumber) visible=\(window.isVisible) "
            + "occlusionVisible=\(window.occlusionState.contains(.visible)) "
            + "displayID=\(display) layerInstalled=\(installedLayer) "
            + "layerBounds=\(layer.bounds) drawableSize=\(layer.drawableSize)"
    }

    func acquire(width: Int, height: Int) async throws -> Ticket {
        layer.drawableSize = CGSize(width: width, height: height)
        CATransaction.flush()
        if count == 0 {
            for _ in 0..<100 {
                if visible { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        guard visible, let drawable = layer.nextDrawable(),
              drawable.texture.width == width, drawable.texture.height == height else {
            failure = .unavailableDrawable
            throw RenderError.badCommand("No visible drawable at \(width)x\(height); \(presentationState)")
        }
        let ticket = Ticket(drawable: drawable)
        drawable.addPresentedHandler { [stamp = ticket.time] frame in
            let value = frame.presentedTime
            stamp.withLock { $0 = value }
        }
        return ticket
    }

    private func callbackTime(_ ticket: Ticket) async throws -> Double {
        CATransaction.flush()
        for _ in 0..<150 {
            if let time = ticket.time.withLock({ $0 }) { return time }
            try await Task.sleep(for: .milliseconds(10))
        }
        failure = .presentationTimeout
        throw RenderError.badCommand("Missing presentation callback after \(count) frames; \(presentationState)")
    }

    /// One neutral clear before the snapshot workload, never a scene retry.
    /// A zero callback here is diagnostic only. No scene ticket takes this path.
    func clearBeforeTraversal(renderer: SceneSnapshotRenderer, width: Int, height: Int) async throws {
        guard count == 0 else { throw RenderError.resources }
        let ticket = try await acquire(width: width, height: height)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = ticket.drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.05, 1)
        let frame = try renderer.beginFrame()
        try frame.withRenderCommandEncoder(descriptor: pass) { _ in }
        try frame.present(ticket.drawable)
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw RenderError.resources }
        let time = try await callbackTime(ticket)
        print("Startup clear callback (outside route)", time)
        guard visible, time == 0 || (time.isFinite && time >= ticket.registered) else {
            throw RenderError.badCommand("Invalid startup clear; \(presentationState)")
        }
    }

    func confirm(_ ticket: Ticket) async throws {
        let time = try await callbackTime(ticket)
        guard visible, time.isFinite, time >= ticket.registered, time > previous else {
            failure = time == 0 ? .zeroPresentationTime : .invalidPresentationTime
            throw RenderError.badCommand("Invalid presentation \(time) after \(previous); \(presentationState)")
        }
        if count == 0 { FileHandle.standardError.write(Data("First presented drawable \(time)\n".utf8)) }
        previous = time
        count += 1
    }

    func verifySnapshotRoute() throws {
        // 32 simulation + 5 weather + 4 lights + 10 exposure + 2 denied-resize recovery.
        guard count == 53 else { throw RenderError.badCommand("Incomplete presentation set: \(count)") }
        print("Joined drawable callbacks", count, "last", previous)
    }
}
