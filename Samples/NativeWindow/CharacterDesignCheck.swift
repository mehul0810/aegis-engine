import AppKit
import CryptoKit

extension CharacterCreator {
    enum DesignCheck {
        case editor
        case project(URL)
        case generate(seed: UInt64, actorID: UInt64)
        case cast(seed: UInt64, first: UInt64, count: Int, locked: Set<Trait>, project: URL?)
    }

    static func verify(url: URL, mode: DesignCheck) throws {
        let state = try State(url: url, reduceMotion: true)
        let folder = ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"].map { URL(fileURLWithPath: $0) }
        let failure = State.Failure.invalidCapture
        func check(_ condition: Bool, _ name: String) throws {
            if !condition { print("failed=\(name)"); throw failure }
        }
        func frame(_ name: String) throws -> Data {
            let data = try state.picture()
            if let folder {
                try data.write(to: folder.appendingPathComponent(name + ".png"), options: .withoutOverwriting)
            }
            return data
        }
        func digest(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        if case let .cast(seed, first, count, locked, project) = mode {
            guard let folder else { throw failure }
            do {
                var base = state.design
                if let project {
                    let saved = try CharacterDesign.Project.read(project)
                    guard saved.base == state.hero.pack.name, saved.alternate == state.alternate,
                          saved.source == state.hero.pack.sha256 else { throw failure }
                    base = try saved.design()
                }
                let cast = try CharacterCast(seed: seed, first: first, count: count, locked: locked,
                                             base: base, detailed: state.hero.model.detailed)
                let writer = try CharacterCastExport(cast: cast, state: state, folder: folder)
                for _ in cast.designs { try autoreleasepool { try writer.append() } }
                _ = try writer.publish()
                print("cast=v1 first=\(first) count=\(count) locked=\(locked.count) presented=0")
            } catch let error as CharacterCast.Failure { throw error }
            catch { throw failure }
            return
        }
        if case .generate(let seed, let actor) = mode {
            guard let folder else { throw failure }
            var design = state.design
            guard design.varyFace(seed: seed, actorID: actor) else { throw failure }
            let original = state.hero
            let bytes = original.renderer.logicalResourceByteCount
            try state.apply(.group(.shape))
            try state.apply(.orbit(0))
            try state.apply(.edit(design))
            try check(state.hero === original && state.hero.design == design &&
                      original.renderer.logicalResourceByteCount == bytes, "generated design")
            let image = try state.picture()
            let project = state.project
            try check(try project.design() == design, "generated settings")
            if state.canChangeWardrobe {
                try state.apply(.wardrobe)
                try check(state.hero.design == design && state.alternate != project.alternate, "generated wardrobe")
                try state.apply(.wardrobe)
                try check(try state.picture() == image, "generated return")
            }
            // One no-clobber output after all checks. Reopen it with --project
            // to capture the complete set of views in another process.
            do { try project.write(folder.appendingPathComponent("generated.character.json"), replace: false) }
            catch { throw failure }
            print("generated=v1 actor=\(actor) png=\(digest(image)) resources=\(bytes) presented=0")
            return
        }
        if case .project(let project) = mode {
            let saved = try CharacterDesign.Project.read(project)
            try state.apply(.restore(saved))
            let image = try frame("reopened")
            // The same saved design must survive camera, expression and route changes.
            if folder != nil {
                try state.apply(.orbit(-0.74))
                _ = try frame("three-quarter")
                try state.apply(.orbit(0))
                for (tick, name) in [(19, "closed"), (68, "expression")] {
                    try state.apply(.seek(tick))
                    _ = try frame(name)
                }
                try state.apply(.seek(0))
                for light in [CharacterLabLight.daylight, .interior, .night] {
                    try state.apply(.light(light))
                    _ = try frame(light.rawValue)
                }
                try state.apply(.light(.studio))
                try state.apply(.camera(0))
                _ = try frame("standing")
                for (scenario, tick) in [(CharacterLabScenario.movement, 34), (.interaction, 44),
                                         (.recovery, 58), (.environment, 48)] {
                    if scenario == .interaction && state.hero.model.motorPalm == nil { continue }
                    try state.apply(.scenario(scenario))
                    try state.apply(.seek(tick))
                    try check(state.hero.design == (try saved.design()), "retained design")
                    _ = try frame(scenario.rawValue)
                }
            }
            print("opened=\(state.hero.model.name) png=\(digest(image)) presented=0")
            return
        }
        try exercisePanel(state, folder: folder)
        try state.apply(.orbit(0))
        let base = try frame("base")
        let original = state.hero
        let resources = original.renderer.logicalResourceByteCount
        var changes = [Double]()
        func install(_ d: CharacterDesign) throws {
            let start = ProcessInfo.processInfo.systemUptime
            try state.apply(.edit(d))
            changes.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        var design = CharacterDesign()
        var results = Set<Data>()
        for t in CharacterDesign.Template.allCases {
            design.shape(t)
            try install(design)
            let pixels = try frame(t.rawValue.lowercased())
            try check(pixels != base && results.insert(pixels).inserted, t.rawValue)
        }
        design.shape(.heart)
        try install(design)
        try state.apply(.beginEdit)
        for value in [24,52,81] {
            design.set(.leftCheek, axis: 0, amount: value, mirror: true)
            try install(design)
        }
        try check(state.design["rightCheek.x"] == -81, "paired")
        try state.apply(.finishEdit)
        try state.apply(.undo)
        try check(state.design["rightCheek.x"] == 0, "undo")
        try state.apply(.redo)
        try check(state.design == design, "redo")
        design.set(.rightBrow, axis: 1, amount: 66, mirror: false)
        design.set(.tip, axis: 2, amount: -45, mirror: false)
        try install(design)
        try check(state.design["leftBrow.y"] == 0, "asymmetric")
        let shaped = try frame("sculpt")
        if state.hero.model.detailed {
            design["iris"] = 90
            design["irisLight"] = 88
            try install(design)
            try check(try frame("iris") != shaped, "iris")
        }
        design["skin"] = 44
        design["hair"] = -31
        design["hairWarmth"] = -36
        design["volume"] = 38
        design["dye"] = -93
        design["outfit"] = 43
        try install(design)
        let dressed = try frame("dressed")
        try check(dressed != shaped, "color")
        try state.apply(.group(.body))
        let natural = try frame("natural")
        design["stature"] = -55
        design["shoulders"] = 53
        design["waist"] = -67
        design["hips"] = 58
        design["thighs"] = 46
        try install(design)
        try check(try frame("figure") != natural, "proportions")
        try state.apply(.group(.shape))
        try state.apply(.orbit(-0.83))
        _ = try frame("profile")
        try state.apply(.orbit(0))
        let edited = try frame("edited")
        try check(edited != base && original === state.hero &&
                  state.hero.renderer.logicalResourceByteCount == resources, "in-place")
        try state.apply(.compare)
        try check(try state.picture() == base && state.design == design, "compare")
        try state.apply(.compare)
        try check(try state.picture() == edited, "return")
        let project = state.project
        if let folder { try project.write(folder.appendingPathComponent("example.character.json"), replace: false) }
        try state.apply(.seek(19))
        _ = try frame("blink")
        try state.apply(.seek(68))
        _ = try frame("smile")
        try state.apply(.seek(0))
        if state.canChangeWardrobe {
            try state.apply(.wardrobe)
            try check(state.hero.design == design && state.alternate != project.alternate, "wardrobe")
            _ = try frame("outfit")
            try state.apply(.wardrobe)
            try check(try state.picture() == edited, "wardrobe-return")
        }
        try state.apply(.scenario(.movement))
        try state.apply(.seek(34))
        try check(state.hero.design == design, "movement")
        _ = try frame("walk")
        try state.apply(.restore(project))
        try check(try state.picture() == edited, "restore")
        let bad = CharacterDesign.Project(design: design, pack: state.hero.pack, alternate: !state.alternate)
        do {
            try state.apply(.restore(bad))
            throw State.Failure.invalidCapture
        } catch State.Failure.invalidPack {} catch {
            if let bad = error as? State.Failure, case .invalidCapture = bad { throw error }
        }
        try check(try state.picture() == edited, "failed-load")
        for direction in [-1,1] {
            var extremes = CharacterDesign()
            for t in Trait.allCases { extremes[t.key] = 100 * direction }
            try install(extremes)
            _ = try frame(direction < 0 ? "low" : "high")
        }
        try state.apply(.edit(CharacterDesign()))
        try check(try state.picture() == base, "reset")
        print("design=passed subject=\(project.base) templates=\(results.count) traits=\(Trait.allCases.count) points=\(Point.allCases.count) edited=\(digest(edited)) reset=exact presented=0")
        print("edits=\(changes.count) medianMS=\(changes.sorted()[changes.count/2]) maxMS=\(changes.max() ?? 0)")
    }
}
