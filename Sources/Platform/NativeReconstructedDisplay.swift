import AppKit
import MetalKit

/// Opt-in, exact-screen geometry for the reconstructed 4K snapshot host.
/// Admission checks the active mode and backing pixels. It cannot certify presentation.
@MainActor
public struct NativeReconstructedDisplay {
    public enum Failure: Error {
        case unavailableDisplayOrSpatialScaler
        case incompatibleModeOrBacking
        case changedDisplayOrDevice
    }

    public let displayID: UInt32
    public let frame: NSRect
    public let scale: CGFloat
    public let refreshHz: Double
    private let deviceID: UInt64
    private static let pixels = CGSize(width: 3840, height: 2160)

    package static func accepts(frame: CGRect, scale: CGFloat, width: Int?, height: Int?,
                                refresh: Double?, maximumFPS: Int?) -> Bool {
        guard let refresh, refresh.isFinite, refresh >= 60, let maximumFPS, maximumFPS >= 60,
              width == 3840, height == 2160, scale.isFinite, scale > 0,
              frame.origin.x.isFinite, frame.origin.y.isFinite else { return false }
        return frame.size.width * scale == pixels.width && frame.size.height * scale == pixels.height
    }

    public init(device: any MTLDevice, screen: NSScreen? = NSScreen.main) throws {
        let report = NativeHardwareReport(device: device, screen: screen)
        guard let screen, let display = report.display, let id = display.displayID, id != 0,
              report.gpu?.supportsMetalFXSpatial == true else { throw Failure.unavailableDisplayOrSpatialScaler }
        guard let hz = display.modeRefreshHz,
              Self.accepts(frame: screen.frame, scale: screen.backingScaleFactor,
                           width: display.modeWidthPixels, height: display.modeHeightPixels,
                           refresh: hz, maximumFPS: display.advertisedMaximumFPS)
        else { throw Failure.incompatibleModeOrBacking }
        displayID = id
        frame = screen.frame
        scale = screen.backingScaleFactor
        refreshHz = hz
        deviceID = device.registryID
    }

    package func validate(_ view: MTKView) throws {
        guard let window = view.window, let screen = window.screen, let device = view.device,
              window.frame == frame, window.backingScaleFactor == scale,
              view.convertToBacking(view.bounds).size == Self.pixels, view.drawableSize == Self.pixels,
              device.registryID == deviceID else { throw Failure.changedDisplayOrDevice }
        let current = try Self(device: device, screen: screen)
        guard current.displayID == displayID, current.frame == frame, current.scale == scale,
              current.refreshHz == refreshHz else { throw Failure.changedDisplayOrDevice }
    }

    package func makeWindow(view: MTKView) throws -> NSWindow {
        let window = ReconstructedWindow(contentRect: frame, styleMask: .borderless,
                                         backing: .buffered, defer: false)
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

    /// Exercise AppKit placement without ordering the window or requesting a drawable.
    package func checkHiddenView(device: any MTLDevice) throws -> CGSize {
        _ = NSApplication.shared
        let view = MTKView(frame: CGRect(origin: .zero, size: frame.size), device: device)
        view.isPaused = true
        let window = try makeWindow(view: view)
        defer { window.close() }
        guard !window.isVisible else { throw Failure.changedDisplayOrDevice }
        return view.drawableSize
    }
}

private final class ReconstructedWindow: NSWindow {
    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
