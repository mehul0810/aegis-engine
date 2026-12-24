import AppKit
import CoreGraphics
import MetalKit

/// Opt-in, exact-screen geometry for the reconstructed 4K snapshot host.
/// Admission checks the active mode and backing pixels. It cannot certify presentation.
@MainActor
public struct NativeReconstructedDisplay {
    package struct ModeSummary: Codable, Equatable, Hashable, Sendable {
        package let pixelWidth: Int
        package let pixelHeight: Int
        package let refreshHz: Double?
        package let usableForDesktopGUI: Bool

        package init(pixelWidth: Int, pixelHeight: Int, refreshHz: Double?, usableForDesktopGUI: Bool = true) {
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.refreshHz = refreshHz.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            self.usableForDesktopGUI = usableForDesktopGUI
        }

        fileprivate init(_ mode: CGDisplayMode) {
            self.init(pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight, refreshHz: mode.refreshRate,
                      usableForDesktopGUI: mode.isUsableForDesktopGUI())
        }

        fileprivate var isEligibleForTarget: Bool {
            usableForDesktopGUI && pixelWidth == 3840 && pixelHeight == 2160 && (refreshHz ?? 0) >= 60
        }
    }

    package struct ModePreflight: Codable, Equatable, Sendable {
        package let schemaVersion: Int
        package let displayID: UInt32?
        package let currentMode: ModeSummary?
        package let available4K60Modes: [ModeSummary]
        package let modeEnumerationSucceeded: Bool
        package let modeListTruncated: Bool
        package let backingPixelWidth: Int?
        package let backingPixelHeight: Int?
        package let advertisedMaximumFPS: Int?
        package let currentModeMatchesTarget: Bool
        package let currentModeAccepted: Bool
    }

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
    package static let maximumPreflightModeCount = 128

    /// Reads the selected screen's current mode and supported modes without changing the display
    /// or creating a window. A matching available mode does not mean it is active or presented.
    package static func modePreflight(screen: NSScreen?) -> ModePreflight {
        guard let screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              number.uint32Value != 0 else {
            return ModePreflight(schemaVersion: 1, displayID: nil, currentMode: nil,
                                 available4K60Modes: [], modeEnumerationSucceeded: false,
                                 modeListTruncated: false, backingPixelWidth: nil, backingPixelHeight: nil,
                                 advertisedMaximumFPS: nil, currentModeMatchesTarget: false,
                                 currentModeAccepted: false)
        }

        let displayID = number.uint32Value
        let activeMode = CGDisplayCopyDisplayMode(displayID).map(ModeSummary.init)
        let activeFPS = screen.maximumFramesPerSecond
        let scale = screen.backingScaleFactor
        let backingWidth = screen.frame.width * scale
        let backingHeight = screen.frame.height * scale
        let backingPixelWidth = backingWidth.isFinite && backingWidth > 0 ? Int(exactly: backingWidth.rounded()) : nil
        let backingPixelHeight = backingHeight.isFinite && backingHeight > 0 ? Int(exactly: backingHeight.rounded()) : nil
        let activeAccepted = activeMode.map {
            accepts(frame: screen.frame, scale: scale, width: $0.pixelWidth, height: $0.pixelHeight,
                    refresh: $0.refreshHz, maximumFPS: activeFPS,
                    usableForDesktopGUI: $0.usableForDesktopGUI)
        } ?? false

        guard let modes = CGDisplayCopyAllDisplayModes(displayID, nil),
              let rawModes = (modes as NSArray).subarray(with: NSRange(
                  location: 0, length: min(CFArrayGetCount(modes), maximumPreflightModeCount)
              )) as? [CGDisplayMode] else {
            return ModePreflight(schemaVersion: 1, displayID: displayID, currentMode: activeMode,
                                 available4K60Modes: [], modeEnumerationSucceeded: false,
                                 modeListTruncated: false, backingPixelWidth: backingPixelWidth,
                                 backingPixelHeight: backingPixelHeight,
                                 advertisedMaximumFPS: activeFPS > 0 ? activeFPS : nil,
                                 currentModeMatchesTarget: activeMode?.isEligibleForTarget ?? false,
                                 currentModeAccepted: activeAccepted)
        }

        let modeListTruncated = CFArrayGetCount(modes) > maximumPreflightModeCount
        let summaries = rawModes.map(ModeSummary.init)
        let candidates = eligibleModes(summaries)
        return ModePreflight(schemaVersion: 1, displayID: displayID, currentMode: activeMode,
                             available4K60Modes: candidates,
                             modeEnumerationSucceeded: true, modeListTruncated: modeListTruncated,
                             backingPixelWidth: backingPixelWidth, backingPixelHeight: backingPixelHeight,
                             advertisedMaximumFPS: activeFPS > 0 ? activeFPS : nil,
                             currentModeMatchesTarget: activeMode?.isEligibleForTarget ?? false,
                             currentModeAccepted: activeAccepted)
    }

    /// Filters and sorts eligible candidate modes for deterministic preflight output.
    package static func eligibleModes(_ modes: [ModeSummary]) -> [ModeSummary] {
        var unique = [ModeSummary]()
        for mode in modes where mode.isEligibleForTarget && !unique.contains(mode) {
            unique.append(mode)
        }
        return unique.sorted { ($0.refreshHz ?? 0) < ($1.refreshHz ?? 0) }
    }

    package static func accepts(frame: CGRect, scale: CGFloat, width: Int?, height: Int?,
                                refresh: Double?, maximumFPS: Int?, usableForDesktopGUI: Bool = true) -> Bool {
        guard usableForDesktopGUI, let refresh, refresh.isFinite, refresh >= 60,
              let maximumFPS, maximumFPS >= 60,
              width == 3840, height == 2160, scale.isFinite, scale > 0,
              frame.origin.x.isFinite, frame.origin.y.isFinite else { return false }
        return frame.size.width * scale == pixels.width && frame.size.height * scale == pixels.height
    }

    public init(device: any MTLDevice, screen: NSScreen? = NSScreen.main) throws {
        let report = NativeHardwareReport(device: device, screen: screen)
        guard let screen, let display = report.display, let id = display.displayID, id != 0,
              report.gpu?.supportsMetalFXSpatial == true else { throw Failure.unavailableDisplayOrSpatialScaler }
        guard CGDisplayCopyDisplayMode(id)?.isUsableForDesktopGUI() == true else {
            throw Failure.incompatibleModeOrBacking
        }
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
