import AegisCore
import AegisPlatform
import AppKit
import Foundation

private enum CinemaFault: Error { case invalid }

@MainActor
func checkCinema() throws {
    guard let url = Bundle.module.url(forResource: "cinema", withExtension: "tsv") else { throw CinemaFault.invalid }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    guard let data = try file.read(upToCount: 262145),
          let catalog = CaptionCatalog(tsv: data, fallback: .en),
          catalog.caption(1, language: .en, count: 1) == "One stop",
          catalog.caption(2, language: .ja) == "Arrival",
          catalog.caption(3, language: .ar) == nil,
          CaptionCatalog(tsv: data + data, fallback: .en) == nil,
          var edit = CinematicTimeline(sampleRate: 48000, shots: [
              .init(frames: 24000, camera: 1, animation: 9, audio: 1, dialogue: 1),
              .init(frames: 24000, camera: 2, animation: 9, audio: 2, dialogue: 2)],
              markers: [.init(frame: 24000, id: 1), .init(frame: 48000, id: 2)]),
          edit.logicalBytes <= 65536,
          let expression = FacialPerformance(expressions: [.init(tick: 0), .init(tick: 60, smile: 1)],
                                             visemes: [], maximumKeys: 2)
    else { throw CinemaFault.invalid }
    var timings = [Double]()
    var events = [UInt32]()
    for tick in 0..<120 {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let s = edit.sample, s.index == tick / 60,
              s.localFrame == UInt64(tick % 60 * 400), s.shot.camera == UInt32(s.index + 1),
              s.shot.audio == s.shot.camera, s.shot.animation == 9,
              let id = s.shot.dialogue, let text = catalog.caption(id, language: .ar),
              let line = DialoguePlayback.Line(caption: text, frames: s.shot.frames),
              var cue = DialoguePlayback(revision: 1, lines: [line], sampleRate: edit.sampleRate),
              cue.seek(to: s.localFrame), cue.caption == text,
              let pose = expression.sample(audioFrame: cue.cursor.frame, sampleRate: edit.sampleRate, ticksPerSecond: 120),
              (tick % 60 == 0 ? pose.smile == 0 : pose.smile > 0),
              let crossed = edit.advance(to: UInt64((tick+1)*400))
        else { throw CinemaFault.invalid }
        events += crossed.map(\.id)
        timings.append(Double(DispatchTime.now().uptimeNanoseconds-start) / 1e6)
    }
    guard edit.sample == nil, events == [1,2], timings.sorted()[113] < 1 else { throw CinemaFault.invalid }
    edit.restart()
    edit.paused = true
    guard edit.advance(to: 5) == nil, edit.seek(to: 24000) else { throw CinemaFault.invalid }
    edit.interrupted = true
    guard edit.sample == nil, !edit.seek(to: 0) else { throw CinemaFault.invalid }
    edit.interrupted = false
    edit.paused = false
    guard edit.advance(to: .max) == nil, edit.advance(to: 48000)?.map(\.id) == [2] else { throw CinemaFault.invalid }
    edit.restart()
    edit.skip()
    guard edit.sample == nil, edit.seek(to: 0), edit.advance(to: 48000)?.isEmpty == true else { throw CinemaFault.invalid }
    _ = NSApplication.shared
    let overlay = NativeSceneOverlay()
    defer { overlay.present(nil) }
    let languages: [CaptionCatalog.Language] = [.en,.es,.ja,.ar]
    let captions = ["Platform 12","Andén 12","ホーム 12","الرصيف 12 A"]
    var swaps = [Double]()
    for i in 0..<84 {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let caption = catalog.caption(1, language: languages[i%4]), caption == captions[i%4],
              let content = SceneOverlayContent(heading: "12", caption: caption, textScale: 1.5, highContrast: true)
        else { throw CinemaFault.invalid }
        overlay.present(content)
        if i >= 4 { swaps.append(Double(DispatchTime.now().uptimeNanoseconds-start) / 1e6) }
    }
    guard swaps.sorted()[75] < 10 else { throw CinemaFault.invalid }
    print("cinema timeline bytes \(edit.logicalBytes) catalog bytes \(catalog.byteCount) p95 ms update \(timings.sorted()[113]) present-only \(swaps.sorted()[75])")
}
