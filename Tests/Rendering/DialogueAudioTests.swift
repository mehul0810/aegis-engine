import AppKit
import AVFoundation
import AegisCore
@testable import AegisPlatform
import XCTest

@MainActor
final class DialogueAudioTests: XCTestCase {
    func testOfflineAudioCursorDrivesNativeSubtitle() throws {
        _ = NSApplication.shared
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let engine = AVAudioEngine()
        let source = AVAudioPlayerNode()
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let cue = try XCTUnwrap(DialoguePlayback.Line(caption: "Signal reçu", frames: 48000))
        var player = try XCTUnwrap(DialoguePlayback(revision: 1, lines: [cue], sampleRate: 48000))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
        audio.frameLength = 48000
        let samples = try XCTUnwrap(audio.floatChannelData)[0]
        for i in 0..<48000 { samples[i] = i.isMultiple(of: 2) ? 0.125 : -0.125 }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        source.scheduleBuffer(audio)
        try engine.start()
        defer { source.stop(); engine.stop() }
        source.play()
        let overlay = NativeSceneOverlay()
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        overlay.install(on: parent)
        defer { overlay.detach() }
        for end in [47999, 48000, 48001] {
            while Int(engine.manualRenderingSampleTime) < end {
                let remaining = end - Int(engine.manualRenderingSampleTime)
                let count = AVAudioFrameCount(min(512, remaining))
                guard try engine.renderOffline(count, to: buffer) == .success,
                      buffer.frameLength == count else { return XCTFail("Offline render stalled") }
            }
            let output = try XCTUnwrap(buffer.floatChannelData)[0]
            XCTAssertEqual(abs(output[Int(buffer.frameLength)-1]), end <= 48000 ? 0.125 : 0, accuracy: 0.00001)
            XCTAssertTrue(player.seek(to: min(UInt64(engine.manualRenderingSampleTime), cue.frames)))
            overlay.present(try XCTUnwrap(SceneOverlayContent(heading: "Guide", caption: player.caption ?? "",
                                                             textScale: 1.5, highContrast: true)))
            let surface = try XCTUnwrap(parent.subviews.first)
            surface.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? NSScrollView }.first)
            let view = try XCTUnwrap(scroll.documentView)
            let captions = view.subviews.compactMap { $0 as? NSTextField }.filter { $0.stringValue == cue.caption }
            XCTAssertEqual(captions.count, end < 48000 ? 1 : 0)
            if let label = captions.first {
                XCTAssertTrue(view.bounds.contains(label.frame))
                XCTAssertTrue(try XCTUnwrap(label.font).pointSize >= 22)
            }
        }
    }
}
