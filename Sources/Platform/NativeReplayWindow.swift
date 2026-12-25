import AegisMetal
import AppKit
import MetalKit

/// Fixed native replay uses output pixels. Ordinary street windows use points.
@MainActor
struct NativeReplayWindow {
    typealias Target = NativeFrameDiagnosticCaptureSession.Target
    let screen: NSScreen
    let displayID: UInt32
    let points: CGSize
    let pixels: CGSize
    let rate: NativeStreetFrameRate
    private let scale: CGFloat
    private let mode: NativeReconstructedDisplay.ModeSummary

    static func contentSize(target: Target, rate: NativeStreetFrameRate, scale: CGFloat) throws -> CGSize {
        guard target.outputMode == .native, target.targetFPS == rate.rawValue,
              target.internalWidth == target.outputWidth, target.internalHeight == target.outputHeight,
              (1...3840).contains(target.outputWidth), (1...2160).contains(target.outputHeight),
              scale.isFinite, scale >= 1 else {
            throw RenderError.badCommand("Replay requires a matching fixed native output and cadence")
        }
        return CGSize(width: CGFloat(target.outputWidth) / scale, height: CGFloat(target.outputHeight) / scale)
    }

    init(target: Target, rate: NativeStreetFrameRate, screen: NSScreen?) throws {
        guard let screen else { throw RenderError.badCommand("Replay requires an active display") }
        let scale = screen.backingScaleFactor
        points = try Self.contentSize(target: target, rate: rate, scale: scale)
        let mode = NativeReconstructedDisplay.modePreflight(screen: screen)
        guard let id = mode.displayID, let active = mode.currentMode, active.usableForDesktopGUI,
              let refresh = active.refreshHz, refresh >= Double(rate.rawValue),
              screen.maximumFramesPerSecond >= rate.rawValue,
              active.pixelWidth >= target.outputWidth, active.pixelHeight >= target.outputHeight else {
            throw RenderError.badCommand("Active display does not support the replay target")
        }
        self.screen = screen
        self.scale = scale
        self.mode = active
        self.rate = rate
        displayID = id
        pixels = CGSize(width: target.outputWidth, height: target.outputHeight)
    }

    func matches(_ report: NativeHardwareReport.Display) -> Bool {
        report.displayID == displayID && report.modeWidthPixels == mode.pixelWidth
            && report.modeHeightPixels == mode.pixelHeight && report.modeRefreshHz == mode.refreshHz
    }

    func validate(_ view: MTKView) throws {
        guard let window = view.window, let current = window.screen,
              let number = current.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              number.uint32Value == displayID, window.backingScaleFactor == scale,
              let active = CGDisplayCopyDisplayMode(displayID), active.isUsableForDesktopGUI(),
              active.pixelWidth == mode.pixelWidth, active.pixelHeight == mode.pixelHeight,
              active.refreshRate == mode.refreshHz,
              current.maximumFramesPerSecond >= rate.rawValue,
              view.preferredFramesPerSecond == rate.rawValue,
              view.convertToBacking(view.bounds).size == pixels, view.drawableSize == pixels,
              current.frame.contains(window.convertToScreen(view.convert(view.bounds, to: nil))) else {
            throw RenderError.badCommand("Replay display, cadence or drawable changed")
        }
    }

    func attach(_ view: MTKView) throws -> NSWindow {
        view.isPaused = true
        view.preferredFramesPerSecond = rate.rawValue
        // A title bar would displace the requested pixels on an exact-fit display.
        let frame = CGRect(x: screen.frame.midX - points.width / 2, y: screen.frame.midY - points.height / 2,
                           width: points.width, height: points.height)
        guard screen.frame.contains(frame) else { throw RenderError.badCommand("Replay exceeds screen backing") }
        let window = NativeCaptureWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrame(frame, display: false)
        do {
            try validate(view)
            return window
        } catch {
            window.close()
            throw error
        }
    }
}
