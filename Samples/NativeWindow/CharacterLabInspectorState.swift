import AegisAssets
import Foundation

/// One action path for native controls, keyboard shortcuts and the headless
/// controls check. The state does not create any AppKit windows or views.
@MainActor
final class CharacterLabInspectorState {
    typealias Failure = CharacterLabAsset.Failure
    enum Action {
        case scenario(CharacterLabScenario), model(Int), next(Int), wardrobe, population(Int)
        case camera(Int), orbit(Float), light(CharacterLabLight), key(String), overlay
        case play, step, reset, seek(Int), speed(Int)
        case select(CharacterCast.Actor), clearDesign
        case edit(CharacterDesign), undo, redo, compare, finishEdit, restore(CharacterDesign.Project)
        case beginEdit, cancelEdit, group(CharacterDesign.Group), point(CharacterDesign.Point), mirror
    }

    static let speeds = [0.25, 0.5, 1.0, 1.5]
    static let counts = [4, 16, 32, 64]
    static let cameras = ["Full body", "Face", "Hand", "Eye", "Hairline", "Fingertips"]
    private let directory: URL
    let codes: [String]
    private(set) var smoothMotion = false
    private(set) var session: CharacterLabSession
    private(set) var alternate: Bool
    private(set) var paused: Bool
    private(set) var tick = 0
    private(set) var speed = 2
    private(set) var yaw: Float = 0.16
    private(set) var light = CharacterLabLight.studio
    private(set) var camera = 0
    private struct Entry: Equatable {
        let design: CharacterDesign
        let actor: CharacterCast.Actor?
    }
    private var current = Entry(design: .init(), actor: nil)
    var design: CharacterDesign { current.design }
    var actor: CharacterCast.Actor? { current.actor }
    private(set) var comparing = false
    private(set) var group = CharacterDesign.Group.shape
    private(set) var point = CharacterDesign.Point.tip
    private(set) var mirror = true
    var showPoints: Bool { group == .points && !comparing && camera == 1 && session.count == 1 }
    private var past = [Entry]()
    private var future = [Entry]()
    private var gesture: Entry?
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var project: CharacterDesign.Project { .init(design: design, pack: hero.pack, alternate: alternate) }
    private var previousFraming = 0
    private(set) var overlay = false
    private var last: TimeInterval?
    var detail: CharacterLab.Detail? { camera > 2 ? CharacterLab.Detail.allCases[camera - 3] : nil }
    var hero: CharacterLab { session.hero }
    var scenario: CharacterLabScenario { session.scenario }
    var cameraCount: Int {
        if scenario == .conversation { return 2 }
        return session.count > 1 ? 1 : hero.model.detailed ? 6 : 3
    }
    var canChangeWardrobe: Bool {
        FileManager.default.fileExists(atPath: file(hero.model.name, alternate: !alternate).path)
    }

    init(url: URL, reduceMotion: Bool, lashCoverage: Bool = false,
         project: CharacterDesign.Project? = nil) throws {
        let first = try CharacterLabSession(url: url, scenario: .portrait, ledger: CharacterLabSession.budget(),
                                            lashCoverage: lashCoverage)
        let name = first.hero.model.name
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem == name || stem == name + "-alt" else { throw Failure.invalidPack }
        let folder = url.deletingLastPathComponent()
        let labels = first.hero.model.detailed ? ["M00", "F00", "M01"] : (0...10).flatMap { i in
            ["M", "F"].map { $0 + String(format: "%02d", i) }
        }
        codes = labels.filter {
            $0 == name || FileManager.default.fileExists(atPath: folder.appendingPathComponent($0 + ".acl").path)
        }
        directory = folder
        session = first
        alternate = stem != name
        paused = reduceMotion
        camera = first.hero.model.detailed ? 1 : 0
        previousFraming = camera
        if let project { try apply(.restore(project)) }
    }

    private func file(_ code: String, alternate: Bool) -> URL {
        directory.appendingPathComponent(code + (alternate ? "-alt.acl" : ".acl"))
    }

    /// Projects reopen from the canonical filename. A renamed, replaced
    /// or removed input must not silently create an unusable cast.
    func verifyCastSource() throws {
        let name = hero.pack.name
        guard let current = try? CharacterAssetPack(url: file(name, alternate: alternate)),
              current.sha256 == hero.pack.sha256 else { throw CharacterCast.Failure.source }
    }

    private func load(_ code: String, alternate next: Bool, scenario target: CharacterLabScenario, count: Int?,
                      project: CharacterDesign.Project? = nil) throws {
        guard codes.contains(code) else { throw Failure.invalidPack }
        let candidate = try CharacterLabSession(url: file(code, alternate: next), scenario: target,
                                               count: count, ledger: session.ledger, replacing: session)
        try install(candidate, code: code, alternate: next, project: project)
    }

    private func install(_ candidate: CharacterLabSession, code: String, alternate next: Bool,
                         project: CharacterDesign.Project?) throws {
        let target = candidate.scenario
        let item = candidate.hero
        // A scenario change reloads the same actor, not a compatible recook.
        // Check this before mutating the pose, comparison or playback cursor.
        if project == nil, code == hero.model.name, next == alternate,
           item.pack.sha256 != hero.pack.sha256 { throw Failure.invalidPack }
        guard item.model.name == code, item.model.detailed == hero.model.detailed,
              item.renderer.device.registryID == hero.renderer.device.registryID,
              code != hero.model.name || hero.pack.acceptsWardrobe(item.pack),
              target != .interaction || item.model.motorPalm != nil else { throw Failure.invalidPack }
        if let project, project.source != item.pack.sha256 { throw Failure.invalidPack }
        let nextDesign = try project?.design() ?? design
        try item.apply(nextDesign)
        if project != nil { current = .init(design: nextDesign, actor: nil) }
        comparing = false
        gesture = nil
        if project != nil { past.removeAll(); future.removeAll() }
        if target != scenario {
            tick = 0
            camera = target == .portrait && item.model.detailed ? 1 : 0
            previousFraming = camera
        }
        // A former speaker may stay in the pool as a background actor.
        // Frames have completed, so it no longer needs a resolution pair.
        if session.hero !== candidate.hero || target != scenario {
            session.hero.releaseSamplingTargets()
        }
        session = candidate
        if candidate.count != 1 || !candidate.hero.model.detailed || !candidate.hero.renderer.canResolvePortrait {
            smoothMotion = false
        }
        alternate = next
        last = nil
    }

    func checkRejectedRecook() throws {
        guard canChangeWardrobe else { return }
        let before = session
        let cursor = tick
        let edits = design
        let code = hero.pack.name
        let other = try CharacterLabSession(url: file(code, alternate: !alternate),
                                            scenario: .portrait, ledger: session.ledger, lashCoverage: hero.lashCoverage)
        guard hero.pack.acceptsWardrobe(other.hero.pack),
              hero.pack.sha256 != other.hero.pack.sha256 else { throw Failure.invalidCapture }
        do {
            // Pass a different, compatible pack under the current outfit ID.
            try install(other, code: code, alternate: alternate, project: nil)
            throw Failure.invalidCapture
        } catch Failure.invalidPack {}
        guard session === before, tick == cursor, design == edits else { throw Failure.invalidCapture }
    }

    private func remember(_ old: Entry) {
        guard old != current else { return }
        if past.count == 64 { past.removeFirst() }
        past.append(old)
        future.removeAll()
    }

    private func display(_ next: Entry) throws {
        try hero.apply(next.design)
        comparing = false
        current = next
    }

    func apply(_ action: Action) throws {
        switch action {
        case .restore(let project):
            try load(project.base, alternate: project.alternate, scenario: .portrait, count: nil, project: project)
            try apply(.seek(0))
            try apply(.camera(group == .body || group == .figure ? 0 : 1))
            yaw = 0
        case .group(let target):
            if session.count > 1 || target == .points && scenario != .portrait { try apply(.scenario(.portrait)) }
            if target != .colors { try apply(.camera(target == .body || target == .figure ? 0 : 1)) }
            if target == .points { try apply(.seek(0)); yaw = 0 }
            if comparing { try apply(.compare) }
            group = target
        case .point(let selected): point = selected
        case .mirror: mirror.toggle()
        case .beginEdit:
            if gesture == nil { gesture = current }
        case .cancelEdit:
            if let gesture { try display(gesture) }
            gesture = nil
        case .finishEdit:
            if let gesture { remember(gesture) }
            gesture = nil
        case .select(let person):
            guard session.count == 1, gesture == nil, !comparing else { throw Failure.invalidPose }
            let old = current
            try display(.init(design: person.design, actor: person))
            remember(old)
        case .clearDesign:
            let old = current
            try display(.init(design: .init(), actor: nil))
            if gesture == nil { remember(old) }
        case .edit(let next):
            let old = current
            try display(.init(design: next, actor: actor))
            if gesture == nil { remember(old) }
        case .compare:
            try hero.apply(comparing ? design : CharacterDesign())
            comparing.toggle()
        case .undo:
            guard let next = past.last else { return }
            let old = current
            try display(next)
            past.removeLast()
            future.append(old)
        case .redo:
            guard let next = future.last else { return }
            let old = current
            try display(next)
            future.removeLast()
            past.append(old)
        case .scenario(let target):
            if target != scenario { try load(hero.model.name, alternate: alternate, scenario: target, count: nil) }
        case .model(let index):
            guard codes.indices.contains(index) else { throw Failure.invalidPack }
            let code = codes[index]
            let keep = alternate && FileManager.default.fileExists(atPath: file(code, alternate: true).path)
            try load(code, alternate: keep, scenario: scenario, count: session.count)
        case .next(let delta):
            guard let i = codes.firstIndex(of: hero.model.name), [-1, 1].contains(delta), codes.count > 1
            else { throw Failure.invalidPack }
            try apply(.model((i + delta + codes.count) % codes.count))
        case .wardrobe:
            try load(hero.model.name, alternate: !alternate, scenario: scenario, count: session.count)
        case .population(let count):
            guard scenario == .population, Self.counts.contains(count) else { throw Failure.invalidPack }
            try load(hero.model.name, alternate: alternate, scenario: .population, count: count)
        case .camera(let index):
            guard (0..<cameraCount).contains(index) else { throw Failure.invalidCapture }
            camera = index
            if index < 2 { previousFraming = index }
        case .light(let value): light = value
        case .orbit(let value):
            guard value.isFinite else { throw Failure.invalidCapture }
            yaw = min(1.25, max(-1.25, value))
        case .key(let key):
            switch key {
            case "b":
                guard session.count == 1, hero.model.detailed, hero.renderer.canResolvePortrait else {
                    throw Failure.invalidCapture
                }
                smoothMotion.toggle()
            case "d": try session.cueDistraction(at: tick)
            case "p": try apply(.camera(camera == 1 ? 0 : 1))
            case "h": try apply(.camera(camera == 2 ? previousFraming : 2))
            case "e", "g", "f":
                let next = key == "e" ? 3 : key == "g" ? 4 : 5
                try apply(.camera(camera == next ? previousFraming : next))
            case "l": try apply(.light(light == .grazing ? .studio : .grazing))
            case ".": try apply(.step)
            case "r": try apply(.reset)
            default: throw Failure.invalidCapture
            }
        case .overlay: overlay.toggle()
        case .play:
            if paused && scenario.endsAtRest && tick == 95 { tick = 0 }
            paused.toggle()
            last = nil
        case .step: try apply(.seek((tick + 1) % 96))
        case .reset:
            if scenario == .conversation { try session.cueDistraction(at: nil) }
            tick = 0; yaw = 0.16; last = nil
        case .seek(let frame):
            guard (0..<96).contains(frame) else { throw Failure.invalidPose }
            paused = true
            tick = frame
            last = nil
        case .speed(let index):
            guard Self.speeds.indices.contains(index) else { throw Failure.invalidPose }
            speed = index
            last = nil
        }
    }

    func advance(now: TimeInterval) {
        guard now.isFinite else { return }
        guard !paused, let last, now >= last else { last = now; return }
        let rate = 24 * Self.speeds[speed]
        let elapsed = min(0.25, now - last)
        let frames = Int(elapsed * rate)
        if scenario.endsAtRest && tick + frames >= 95 {
            tick = 95
            paused = true
            self.last = nil
            return
        }
        tick = (tick + frames) % 96
        self.last = now - last > 0.25 ? now : last + Double(frames) / rate
    }
}

extension CharacterLabWindow {
    static func verifyControls(url: URL, lashCoverage: Bool = false, project: CharacterDesign.Project? = nil) throws -> String {
        let state = try CharacterLabInspectorState(url: url, reduceMotion: true, lashCoverage: lashCoverage,
                                                  project: project)
        let failure = CharacterLabAsset.Failure.invalidCapture
        if let project {
            guard state.design == (try project.design()), state.hero.pack.sha256 == project.source,
                  state.hero.model.name == project.base, state.alternate == project.alternate,
                  state.hero.lashCoverage == lashCoverage, !state.canUndo, !state.canRedo else { throw failure }
        }
        func checkPanel() throws {
            if let dir = ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"] {
                try CharacterLabInspector.verifyLayout(state, directory: URL(fileURLWithPath: dir))
            }
        }
        try checkPanel()
        guard state.paused, state.scenario == .portrait else { throw failure }
        if state.hero.model.detailed && state.hero.renderer.canResolvePortrait {
            for camera in [3, 4, 0, 1] {
                try state.apply(.camera(camera))
                let original = try state.picture()
                try state.apply(.key("b"))
                let filtered = try state.picture()
                guard state.smoothMotion, state.hero.samples == 4, filtered != original else { throw failure }
                try state.apply(.key("b"))
                guard try state.picture() == original, state.tick == 0, state.paused else { throw failure }
            }
        }
        try state.apply(.seek(95))
        try state.apply(.key("."))
        guard state.tick == 0, state.paused else { throw failure }
        try state.apply(.speed(1))
        try state.apply(.play)
        state.advance(now: 1)
        state.advance(now: 1.25)
        guard state.tick == 3 else { throw failure }
        try state.apply(.key("h"))
        try state.apply(.key("l"))
        try state.apply(.orbit(-0.6))
        try state.apply(.overlay)
        guard state.camera == 2, state.light == .grazing, state.overlay, state.yaw == -0.6 else { throw failure }
        try state.apply(.key("r"))
        guard state.tick == 0, state.yaw == 0.16 else { throw failure }
        let available = state.canChangeWardrobe
        if available {
            let old = state.alternate
            try state.apply(.wardrobe)
            guard state.alternate != old else { throw failure }
            try state.apply(.wardrobe)
        }
        if state.codes.count > 1 {
            let name = state.hero.model.name
            try state.apply(.next(1))
            guard state.hero.model.name != name else { throw failure }
            try state.apply(.next(-1))
            guard state.hero.model.name == name else { throw failure }
        }
        try state.apply(.scenario(.movement))
        try state.apply(.seek(94))
        try state.apply(.play)
        state.advance(now: 2)
        state.advance(now: 2.25)
        guard state.tick == 95, state.paused else { throw failure }
        try state.apply(.play)
        guard state.tick == 0, !state.paused else { throw failure }
        try state.apply(.seek(52))
        try checkPanel()
        let original = state.session
        for command: CharacterLabInspectorState.Action in [.model(-1), .seek(96), .population(7), .camera(6)] {
            do { try state.apply(command) }
            catch is CharacterLabAsset.Failure {
                guard state.session === original, state.tick == 52 else { throw failure }
                continue
            }
            throw failure
        }
        if state.codes.count >= 3 {
            try state.apply(.scenario(.conversation))
            try state.apply(.key("p"))
            guard state.camera == 1 else { throw failure }
            // The first draw refits attention to the edited eye heights.
            let originalScene = try state.picture()
            let originalAttention = state.session.attention[1].map(\.pose)
            try state.apply(.seek(93))
            try state.apply(.key("d"))
            let distracted = state.session.attention[1].map(\.pose)
            guard distracted[95].targetID != 5, distracted[0].targetID == 5,
                  distracted[5].targetID == 5, distracted[6].targetID == 1,
                  distracted[2].eyes.y > originalAttention[2].eyes.y else { throw failure }
            try state.apply(.key("r"))
            guard state.session.attention[1].map(\.pose) == originalAttention,
                  try state.picture() == originalScene else { throw failure }
            try state.apply(.scenario(.population))
            let first = state.hero
            try state.apply(.population(64))
            guard state.hero === first, state.session.count == 64 else { throw failure }
            try checkPanel()
            try state.apply(.scenario(.conversation))
            guard state.session.count == 3 else { throw failure }
        }
        return "shared-actions=passed catalog=\(state.codes.count) wardrobe=\(available ? "swapped" : "unavailable") native-window=not-opened"
    }
}
