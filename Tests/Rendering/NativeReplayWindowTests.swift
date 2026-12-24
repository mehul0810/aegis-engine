@testable import AegisPlatform
import AppKit
import MetalKit
import XCTest

@MainActor
final class NativeReplayWindowTests: XCTestCase {
    private func target(width: Int = 1920, height: Int = 1080, fps: Int = 60,
                        mode: NativeFrameDiagnosticCaptureSession.OutputMode = .native,
                        internalWidth: Int? = nil) -> NativeReplayWindow.Target {
        .init(targetFPS: fps, outputMode: mode, internalWidth: internalWidth ?? width, internalHeight: height,
              outputWidth: width, outputHeight: height)
    }

    func testPointsAreDerivedFromNativePixelsOnlyForMatchingCadence() throws {
        for rate in [NativeStreetFrameRate.thirty, .sixty] {
            let value = target(fps: rate.rawValue)
            XCTAssertEqual(try NativeReplayWindow.contentSize(target: value, rate: rate, scale: 1),
                           CGSize(width: 1920, height: 1080))
            XCTAssertEqual(try NativeReplayWindow.contentSize(target: value, rate: rate, scale: 2),
                           CGSize(width: 960, height: 540))
        }
        for invalid in [target(width: 0), target(width: Int.max), target(height: 2161),
                        target(fps: 30), target(mode: .reconstructed), target(internalWidth: 960)] {
            XCTAssertThrowsError(try NativeReplayWindow.contentSize(target: invalid, rate: .sixty, scale: 2))
        }
        for scale in [CGFloat.nan, .infinity, 0, -1] {
            XCTAssertThrowsError(try NativeReplayWindow.contentSize(target: target(), rate: .sixty, scale: scale))
        }
        XCTAssertThrowsError(try NativeReplayWindow(target: target(), rate: .sixty, screen: nil))
    }

    func testHiddenReplayRejectsStaleDrawableAndCadenceThenRecovers() throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice(), let screen = NSScreen.main,
              let display = NativeHardwareReport(device: device, screen: screen).display,
              (display.modeRefreshHz ?? 0) >= 60, (display.advertisedMaximumFPS ?? 0) >= 60,
              (display.modeWidthPixels ?? 0) >= 1920, (display.modeHeightPixels ?? 0) >= 1080
        else { throw XCTSkip("Requires a 1080p60 display and Metal") }
        let binding = try NativeReplayWindow(target: target(), rate: .sixty, screen: screen)
        let view = MTKView(frame: CGRect(origin: .zero, size: binding.points), device: device)
        let window = try binding.attach(view)
        defer { window.close() }
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertTrue(window.styleMask.isEmpty)
        XCTAssertTrue(view.isPaused)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(view.drawableSize, CGSize(width: 1920, height: 1080))
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 2400, height: 1520)
        XCTAssertThrowsError(try binding.validate(view))
        view.drawableSize = binding.pixels
        view.preferredFramesPerSecond = 30
        XCTAssertThrowsError(try binding.validate(view))
        view.preferredFramesPerSecond = 60
        XCTAssertNoThrow(try binding.validate(view))
        XCTAssertFalse(window.isVisible)
    }
}
