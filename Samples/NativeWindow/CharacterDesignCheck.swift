import AppKit
import CryptoKit
import simd

extension CharacterCreator {
    enum DesignCheck {
        case editor
        case project(URL)
        case generate(seed: UInt64, actorID: UInt64)
        case cast(seed: UInt64, first: UInt64, count: Int, locked: Set<Trait>, project: URL?, population: CharacterPopulation?)
    }

    // A long bob on a broad neck used to clear the first shirt but
    // cross the raised collar on the other heads. Check both edges of
    // the fitted tips in model centimetres, without a lighting dependency.
    private static func checkBobLength(_ hero: CharacterLab) throws {
        var design = CharacterDesign()
        for (key, value) in ["hairstyle": CharacterHaircut.Style.bob.rawValue, "cut": 50, "volume": 12,
                             "wave": 63, "sweep": -40, "fringe": 28, "width": 44, "length": 11,
                             "neck": 22, "shoulderDrop": -25] {
            design[key] = value
        }
        let sculpt = CharacterSculpt(design, model: hero.model)
        guard let cut = try sculpt.fittedHair(in: hero) else { throw State.Failure.invalidCapture }
        var first = 0, tips = 0
        var collar = -Float.infinity, hem = Float.infinity
        for (_, part) in hero.model.bindings {
            let mesh = part.mesh
            switch mesh.materials[0].handle.rawValue {
            case 2:
                for v in mesh.vertices { collar = max(collar, sculpt.move(v.position, hair: false).y) }
            case 6 where CharacterLabAsset.isScalp(mesh):
                let rows = try cut.ribbons(mesh, first: first)
                for (i, v) in rows.enumerated() where i % 34 >= 32 {
                    let p = v.position
                    if (574..<908).contains(first + i/34), abs(p.x) < 10, p.z < sculpt.eye.z - 9*sculpt.units.z {
                        hem = min(hem, p.y)
                        tips += 1
                    }
                }
                first += rows.count/34
            default: break
            }
        }
        guard collar.isFinite, tips >= 200, hem - collar > 0.5 else { throw State.Failure.invalidCapture }
    }

    // Evaluate the fitted skin weights against the live weather pose in
    // centimetres. The renderer tests separately cover GPU installation.
    private static func checkHairMotion(_ state: State) throws {
        let hero = state.hero
        let failure = State.Failure.invalidCapture
        let hair = CharacterLabAsset.PerformanceJoint.hair.rawValue
        guard let cut = try hero.sculpt?.fittedHair(in: hero) else { return }
        let style = cut.style
        guard let pose = state.session.lastPose, let palette = hero.model.rig.skinningMatrices(for: pose),
              palette.indices.contains(hair) else { throw failure }
        let head = palette[4]
        let wind = simd_length(palette[hair].columns.3 - head.columns.3)
        guard wind > 0.001, wind <= 1.201 else { throw failure }
        var first = 0
        var peak: Float = 0
        for (_, part) in hero.model.bindings where CharacterLabAsset.isScalp(part.mesh) {
            guard let rows = try cut.motion(part, first: first) else { throw failure }
            let strips = part.mesh.materials[0].handle.rawValue == 6
            for (i, row) in rows.enumerated() {
                guard row.jointIndices.x == 4, Int(row.jointIndices.y) == hair,
                      row.weights.z == 0, row.weights.w == 0 else { throw failure }
                if strips && i % 2 == 1 && row.weights != rows[i-1].weights { throw failure }
                let fixed = !strips || i % 34 < 2 || first + i / 34 < 492 || style == .knot
                let p = SIMD4(part.mesh.vertices[i].position, 1)
                let pinned = head * p
                let moved = pinned * row.weights.x + (palette[hair] * p) * row.weights.y
                let delta = simd_distance(moved, pinned)
                guard delta <= (fixed ? 0.001 : 1.04) else { throw failure }
                peak = max(peak, delta)
            }
            if strips { first += rows.count / 34 }
        }
        guard first == 1_060, peak <= 0.86 * wind + 0.001,
              (style == .knot ? peak == 0 : peak > 0) else { throw failure }
        print("guides=\(first) windCM=\(wind) maxGuideShiftCM=\(peak)")
    }

    static func verify(url: URL, mode: DesignCheck, lashCoverage: Bool = false) throws {
        let initial: CharacterDesign.Project?
        if case .project(let url) = mode { initial = try CharacterDesign.Project.read(url) } else { initial = nil }
        let state = try State(url: url, reduceMotion: true, lashCoverage: lashCoverage, project: initial)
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
        if case let .cast(seed, first, count, locked, project, population) = mode {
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
                                             base: base, model: state.hero.model, population: population)
                let writer = try CharacterCastExport(cast: cast, state: state, folder: folder)
                for _ in cast.designs { try autoreleasepool { try writer.append() } }
                _ = try writer.publish()
                print("cast=v\(population == nil ? 1 : 2) first=\(first) count=\(count) locked=\(locked.count) presented=0")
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
        if let saved = initial {
            let image = try frame("reopened")
            // The same saved design must survive camera, expression and route changes.
            if folder != nil {
                try state.apply(.orbit(-0.74))
                _ = try frame("three-quarter")
                if state.design.extended {
                    try state.apply(.orbit(1.25))
                    _ = try frame("side")
                    try state.apply(.orbit(0))
                    try state.apply(.camera(4))
                    _ = try frame("hairline")
                    try state.apply(.camera(3))
                    _ = try frame("eye")
                    for light in [CharacterLabLight.daylight, .interior, .night] {
                        try state.apply(.light(light))
                        _ = try frame("eye-" + light.rawValue)
                    }
                    try state.apply(.light(.studio))
                    try state.apply(.seek(19))
                    _ = try frame("closed-eye")
                    try state.apply(.seek(0))
                    try state.apply(.camera(1))
                    try check(try frame("camera-return") == image, "camera return")
                }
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
                if state.design.extended {
                    try state.apply(.orbit(1.25))
                    _ = try frame("side-body")
                    try state.apply(.orbit(0))
                }
                for (scenario, tick) in [(CharacterLabScenario.movement, 34), (.interaction, 44),
                                         (.recovery, 58), (.environment, 48)] {
                    if scenario == .interaction && state.hero.model.motorPalm == nil { continue }
                    try state.apply(.scenario(scenario))
                    try state.apply(.seek(tick))
                    try check(state.hero.design == (try saved.design()) && state.hero.lashCoverage == lashCoverage,
                              "retained design and lash coverage")
                    _ = try frame(scenario.rawValue)
                    if scenario == .environment { try checkHairMotion(state) }
                }
            }
            if state.hero.model.detailed { print("browAnchors=\(state.hero.browFit?.count ?? 0)") }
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
        if state.hero.model.detailed {
            let asset = state.hero.model
            let joints = asset.joints, scale = asset.height / 166
            let length = joints[8].y - joints[0].y
            // Body-only edits cannot opt an existing project into different
            // eye optics, complexion or hair geometry.
            var prior = CharacterDesign()
            prior["iris"] = 31
            prior["irisLight"] = 15
            prior["volume"] = -21
            prior["hair"] = 46
            try install(prior)
            // The shirt is visible at the bottom of the portrait. Compare
            // the two head-only cameras, including the original iris mask.
            try state.apply(.camera(3))
            let eye = try state.picture()
            try state.apply(.camera(4))
            let forehead = try state.picture()
            var bodyOnly = prior
            bodyOnly["bust"] = 21
            try install(bodyOnly)
            try check(try state.picture() == forehead, "isolated torso and hair")
            try state.apply(.camera(3))
            try check(try state.picture() == eye, "isolated torso and eyes")
            try state.apply(.camera(1))
            // An otherwise valid mesh can contain an in-range link
            // between two unrelated guides. Reject it before recombing.
            guard let strips = asset.bindings.first(where: {
                $0.1.mesh.materials[0].handle.rawValue == 6 && CharacterLabAsset.isScalp($0.1.mesh)
            })?.1.mesh else { throw failure }
            let count = strips.vertices.count
            var indices = strips.indices
            try check(CharacterHaircut.connected(indices, vertices: count), "guide layout")
            try checkBobLength(state.hero)
            if let fit = state.hero.browFit {
                guard let mesh = asset.bindings.first(where: {
                    $0.1.mesh.materials[0].handle.rawValue == 6 && !CharacterLabAsset.isScalp($0.1.mesh)
                })?.1.mesh else { throw failure }
                var face = CharacterDesign()
                face["browHeight"] = 47
                face["browRidge"] = 33
                let original = try CharacterSculpt(face, model: asset).brows(mesh, fit: fit)
                face["lipPress"] = 1
                let lips = try CharacterSculpt(face, model: asset).brows(mesh, fit: fit)
                try check(zip(original, lips).allSatisfy { $0.position == $1.position && $0.normal == $1.normal },
                          "mouth-only brow stability")
                // Scaling the head must carry each surface anchor with it
                // while preserving the physical lift at the end of the hair.
                let enlarged = try fit.fitted(mesh) { 2 * $0 }
                for i in stride(from: 6, to: enlarged.count, by: 8) {
                    let expected = mesh.vertices[i].position + mesh.vertices[i+1].position
                    let centre = (enlarged[i].position + enlarged[i+1].position) * 0.5
                    try check(abs(simd_distance(expected, centre) - 0.038) < 0.0004, "brow tip clearance")
                }
            }
            indices[2] = 34
            try check(!CharacterHaircut.connected(indices, vertices: count), "guide cross-link")
            var full = CharacterDesign()
            full["hips"] = 100
            try check(CharacterSculpt(full, model: asset).swingAllowance == 0, "legacy wrist aim")
            full["bustHeight"] = 1
            try check(CharacterSculpt(full, model: asset).swingAllowance <= 0.025, "first build step")
            full["bustHeight"] = 35
            try check((0.5...5).contains(CharacterSculpt(full, model: asset).swingAllowance), "wrist clearance")
            var eyeFit = CharacterDesign()
            eyeFit["length"] = 80
            eyeFit["eyeSize"] = 72
            for level in [0, 39] {
                eyeFit["opening"] = level
                let travel = CharacterSculpt(eyeFit, model: asset).lidTravel
                for key in ["irides", "limbus", "eyeFinish"] {
                    for value in [1, 100] {
                        var recolored = eyeFit
                        recolored[key] = value
                        try check(CharacterSculpt(recolored, model: asset).lidTravel == travel, "color changed blink")
                    }
                }
            }
            // A near-minimum depth once folded the shirt through itself.
            // Test all inward combinations across front and rear transitions.
            for shrink in [-100, 100] {
                var tight = CharacterDesign()
                for key in ["bust", "abdomen", "seat", "thighs", "hips", "upperArm"] { tight[key] = -100 }
                for key in ["waist", "depth", "chest"] { tight[key] = shrink }
                let sculpt = CharacterSculpt(tight, model: asset)
                for x: Float in [-0.65, -0.43, 0, 0.43, 0.65] {
                    for t: Float in [-0.16, -0.075, 0, 0.16, 0.34, 0.48, 0.58, 0.66, 0.755, 0.82] {
                        var previous = -Float.infinity
                        for depth in -48...64 {
                            let p = SIMD3<Float>(x * abs(joints[8].x), joints[0].y + t*length,
                                                 Float(depth)*0.25*scale)
                            let z = sculpt.move(p, hair: false).z
                            try check(z.isFinite && z > previous, "ordered torso samples")
                            previous = z
                        }
                    }
                }
            }
            var long = CharacterDesign()
            long["wave"] = 100
            long["cut"] = 100
            let sculpt = CharacterSculpt(long, model: asset)
            for position: SIMD3<Float> in [[0,8.265,-7.3], [6,-15,-2], [-15,3.4,-9]] {
                let p = sculpt.eye + position * sculpt.units
                let delta = SIMD3<Float>(0.001,0.001,0)
                let d = sculpt.move(p+delta, hair: true) - sculpt.move(p-delta, hair: true)
                try check(abs(d.x)+abs(d.y)+abs(d.z) < 0.03, "continuous haircut")
            }
        }
        for direction in [-1,1] {
            var extremes = CharacterDesign()
            for t in Trait.original { extremes[t.key] = 100 * direction }
            try install(extremes)
            _ = try frame(direction < 0 ? "low" : "high")
            if state.hero.model.detailed {
                for t in Trait.allCases where t.extended { extremes[t.key] = 100 * direction }
                try install(extremes)
                _ = try frame(direction < 0 ? "people-low" : "people-high")
            }
        }
        try state.apply(.edit(CharacterDesign()))
        try check(try state.picture() == base, "reset")
        print("design=passed subject=\(project.base) templates=\(results.count) traits=\(Trait.allCases.count) points=\(Point.allCases.count) edited=\(digest(edited)) reset=exact presented=0")
        print("edits=\(changes.count) medianMS=\(changes.sorted()[changes.count/2]) maxMS=\(changes.max() ?? 0)")
    }
}
