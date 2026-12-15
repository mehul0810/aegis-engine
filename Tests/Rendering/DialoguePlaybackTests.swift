import AegisCore
import AegisPlatform
import XCTest

final class DialoguePlaybackTests: XCTestCase {
    typealias Line = DialoguePlayback.Line

    func testLocalizedChoiceInterruptionAndRestore() throws {
        func script(_ captions: [String]) throws -> [Line] {
            try captions.enumerated().map { index, text in
                try XCTUnwrap(Line(caption: text, frames: 48000, choices: index == 0 ? [1,2] : []))
            }
        }
        let lines = try script(["Ready?", "Yes", "Later"])
        var player = try XCTUnwrap(DialoguePlayback(revision: 3, lines: lines, sampleRate: 48000))
        XCTAssertNil(Line(caption: String(repeating: "é", count: 129), frames: 1))
        XCTAssertNil(DialoguePlayback(revision: 3, lines: [lines[0]], sampleRate: 48000))
        XCTAssertFalse(player.choose(0))
        XCTAssertTrue(player.seek(to: 47999))
        XCTAssertEqual(player.caption, "Ready?")
        player.setInterrupted(true)
        XCTAssertNil(player.caption)
        XCTAssertFalse(player.seek(to: 48000))
        let bytes = try JSONEncoder().encode(player.cursor)
        XCTAssertLessThan(bytes.count, 256)
        let saved = try JSONDecoder().decode(DialoguePlayback.Cursor.self, from: bytes)
        XCTAssertNil(DialoguePlayback(revision: 4, lines: lines, sampleRate: 48000, restoring: saved))
        XCTAssertNil(DialoguePlayback(revision: 3, lines: lines, sampleRate: 44100, restoring: saved))
        let localized = try script(["Prêt ?", "Oui", "Plus tard"])
        var resumed = try XCTUnwrap(DialoguePlayback(revision: 3, lines: localized, sampleRate: 48000, restoring: saved))
        XCTAssertEqual(resumed.cursor, player.cursor)
        resumed.setInterrupted(false)
        let overlay = try XCTUnwrap(SceneOverlayContent(heading: "Guide", caption: try XCTUnwrap(resumed.caption),
                                                       textScale: 1.5, highContrast: true))
        XCTAssertEqual(overlay.caption, "Prêt ?")
        XCTAssertFalse(resumed.seek(to: 48001))
        XCTAssertTrue(resumed.seek(to: 48000))
        XCTAssertNil(resumed.caption)
        XCTAssertFalse(resumed.choose(2))
        for choice in 0...1 {
            var branch = resumed
            XCTAssertTrue(branch.choose(choice))
            XCTAssertFalse(branch.choose(choice))
            XCTAssertEqual(branch.caption, localized[choice + 1].caption)
            XCTAssertEqual(branch.cursor.frame, 0)
        }
    }

    func testOriginalFourAnchorRigAtPlayedFrames() throws {
        let take = try XCTUnwrap(FacialPerformance(expressions: [.init(tick: 0), .init(tick: 120, blink: 1, smile: 1, brow: 1),
            .init(tick: 240)], visemes: [.init(tick: 0), .init(tick: 60, jaw: 1),
            .init(tick: 120, round: 1), .init(tick: 180, jaw: 1), .init(tick: 240)], maximumKeys: 8))
        XCTAssertNil(FacialShapeVertex(rest: .zero, jaw: [.nan,0,0]))
        let rig = try [XCTUnwrap(FacialShapeVertex(rest: .zero, jaw: [0,-0.02,0], round: [0,0,0.01])),
                       XCTUnwrap(FacialShapeVertex(rest: [0.03,0,0], smile: [0,0.01,0])),
                       XCTUnwrap(FacialShapeVertex(rest: [0,0.04,0], blink: [0,-0.005,0])),
                       XCTUnwrap(FacialShapeVertex(rest: [0,0.05,0], brow: [0,0.003,0]))]
        XCTAssertLessThan(rig.count * MemoryLayout<FacialShapeVertex>.stride, 1024)
        let cue = try XCTUnwrap(Line(caption: "Ah, oh, ah", frames: 96000))
        var player = try XCTUnwrap(DialoguePlayback(revision: 1, lines: [cue], sampleRate: 48000))
        for strength: Float in [1, 0.25] {
            var times = [UInt64]()
            var previous: SIMD3<Float>?
            for tick in 0...240 {
                XCTAssertTrue(player.seek(to: UInt64(tick * 400)))
                let start = DispatchTime.now().uptimeNanoseconds
                let pose = try XCTUnwrap(take.sample(audioFrame: player.cursor.frame, sampleRate: 48000,
                                                     ticksPerSecond: 120, articulation: strength))
                let points = rig.map { $0.position(pose) }
                times.append(DispatchTime.now().uptimeNanoseconds - start)
                XCTAssertEqual(pose, take.sample(audioFrame: player.cursor.frame, sampleRate: 48000,
                                                  ticksPerSecond: 120, articulation: strength))
                if let previous { XCTAssertLessThan(abs(points[0].y - previous.y), 0.00051) }
                previous = points[0]
                if tick == 60 || tick == 180 { XCTAssertEqual(points[0].y, -0.02 * strength, accuracy: 1e-5) }
                if tick == 120 {
                    XCTAssertEqual(points[0].z, 0.01 * strength, accuracy: 1e-5)
                    XCTAssertEqual(points[1].y, 0.01, accuracy: 1e-5)
                    XCTAssertEqual(points[2].y, 0.035, accuracy: 1e-5)
                    XCTAssertEqual(points[3].y, 0.053, accuracy: 1e-5)
                }
                if tick == 240 { XCTAssertNil(player.caption); XCTAssertEqual(points[0], .zero) }
            }
            let p95 = times.sorted()[228]
            print("Face articulation \(strength) p95 ns \(p95)")
            if ProcessInfo.processInfo.environment["AEGIS_MEASURE_FACE"] == "1" { XCTAssertLessThan(p95, 1000000) }
        }
    }
}
