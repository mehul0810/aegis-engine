import AegisAssets
import AegisCore
import Foundation

/// Signed artistic offsets from the selected pack. Never a claim about measured anatomy.
struct CharacterDesign: Equatable {
    enum Group: String, CaseIterable {
        case shape = "Head & jaw", eyes = "Eyes & brows", nose = "Nose & ears", mouth = "Lips & cheeks"
        case points = "Sculpt points", body = "Proportions", colors = "Color & hair"
        case planes = "Features & relief", figure = "Chest & build"
        case life = "Age & skin", styling = "Hair & brows"
    }

    enum Trait: Int, CaseIterable {
        case width, length, forehead, temples, jaw, chinWidth, chinLength, chinDepth
        case eyeGap, eyeHeight, eyeSize, eyeTilt, eyeDepth, browHeight, browArch, browRidge
        case noseWidth, noseLength, tipDepth, bridge, tipLift, earSize, earSpread, earHeight
        case lipWidth, lipHeight, upperLip, lowerLip, lipDepth, corners, cheeks, cheekHeight
        case stature, shoulders, chest, waist, hips, depth, thighs, calves, neck
        case skin, warmth, flush, iris, irisLight, hair, hairWarmth, volume, outfit, dye
        case cheekWidth, jawAngle, opening, socketFold, noseRoot, tipWidth, cupid, asymmetry
        case bust, bustHeight, bustSpacing, ribs, abdomen, seat, upperArm, shoulderDrop
        case age, wear, freckles, marks, fineLines, silver, eyeFinish, irides, limbus
        case cut, fringe, wave, sweep, browMass, browLength, browSlant, browTone, hairstyle
        case lipPress

        static let original = allCases.filter { $0 <= .dye }
        static let ageOrigin = 25
        static let ages = 18...80
        var extended: Bool { self > .dye }

        static func bounds(_ key: String) -> ClosedRange<Int> {
            if key == Trait.eyeFinish.key { return 0...100 }
            if key == Trait.hairstyle.key { return 0...(CharacterHaircut.Style.allCases.count - 1) }
            if key == Trait.age.key { return (ages.lowerBound - ageOrigin)...(ages.upperBound - ageOrigin) }
            return -100...100
        }

        // A 32-person block evaluates up to 249 proposals. Derive each
        // stable control name once, just as we index the control labels.
        private static let names = allCases.map { String(describing: $0) }
        var key: String { Self.names[rawValue] }
        var group: Group {
            switch self {
            case .width ... .chinDepth: .shape
            case .eyeGap ... .browRidge: .eyes
            case .noseWidth ... .earHeight: .nose
            case .lipWidth ... .cheekHeight: .mouth
            case .stature ... .neck: .body
            case .skin ... .dye: .colors
            case .cheekWidth ... .asymmetry, .lipPress: .planes
            case .bust ... .shoulderDrop: .figure
            case .age ... .limbus: .life
            default: .styling
            }
        }
        var label: String { Self.labels[rawValue] }
        private static let labels = [
            "Head width", "Face length", "Forehead", "Temple width", "Jaw width", "Chin width", "Chin length", "Chin projection",
            "Spacing", "Eye height", "Eye size", "Outer tilt", "Socket depth", "Brow height", "Brow arch", "Brow ridge",
            "Nose width", "Nose length", "Tip projection", "Bridge height", "Tip lift", "Ear size", "Ear spread", "Ear height",
            "Mouth width", "Mouth height", "Upper fullness", "Lower fullness", "Lip projection", "Corner lift", "Cheek fullness", "Cheek height",
            "Height", "Shoulders", "Chest", "Waist", "Hips", "Torso depth", "Thighs", "Calves", "Neck width",
            "Skin depth", "Undertone", "Rosiness", "Iris hue", "Iris lightness", "Hair lightness", "Hair warmth", "Hair volume", "Fabric lightness", "Fabric hue",
            "Cheek span", "Jaw angle", "Lid opening", "Lid fold", "Bridge width", "Tip width", "Cupid’s bow", "Asymmetry",
            "Chest fullness", "Chest height", "Chest spacing", "Rib cage", "Abdomen", "Seat", "Upper arms", "Shoulder slope",
            "Age in years", "Exposure", "Freckles", "Mark pattern", "Fine lines", "Silver strands", "Eye finish", "Iris pattern", "Iris rim",
            "Cut length", "Fringe", "Waves", "Sweep", "Brow fullness", "Brow length", "Brow slope", "Brow shade", "Hairstyle", "Lip pressure"
        ]
    }

    enum Point: String, CaseIterable {
        case forehead, bridge, tip, lip, chin
        case leftBrow, rightBrow, leftEye, rightEye, leftCheek, rightCheek
        case leftNostril, rightNostril, leftCorner, rightCorner, leftJaw, rightJaw, leftEar, rightEar

        var twin: Point? {
            if rawValue.hasPrefix("left") { return Point(rawValue: "right" + rawValue.dropFirst(4)) }
            if rawValue.hasPrefix("right") { return Point(rawValue: "left" + rawValue.dropFirst(5)) }
            return nil
        }
        var side: Float { rawValue.hasPrefix("left") ? 1 : rawValue.hasPrefix("right") ? -1 : 0 }
        var label: String {
            let prefix = side > 0 ? "Left " : side < 0 ? "Right " : ""
            return prefix + rawValue.dropFirst(prefix.isEmpty ? 0 : prefix.count - 1).lowercased().capitalized
        }
        func key(_ axis: Int) -> String { rawValue + "." + ["x", "y", "z"][axis] }
    }

    static let keys = Set(Trait.allCases.map(\.key) + Point.allCases.flatMap { p in (0..<3).map(p.key) })
    private static let additional = Set(Trait.allCases.filter(\.extended).map(\.key))
    private(set) var values = [String: Int]()
    var neutral: Bool { values.isEmpty }
    var extended: Bool { !Self.additional.isDisjoint(with: values.keys) }
    var age: Int { self[Trait.age.key] + Trait.ageOrigin }

    subscript(_ key: String) -> Int {
        get { values[key] ?? 0 }
        set {
            let limits = Trait.bounds(key)
            let clamped = min(limits.upperBound, max(limits.lowerBound, newValue))
            values[key] = clamped == 0 ? nil : clamped
        }
    }

    mutating func set(_ point: Point, axis: Int, amount: Int, mirror: Bool) {
        self[point.key(axis)] = amount
        if mirror, let twin = point.twin { self[twin.key(axis)] = axis == 0 ? -amount : amount }
    }

    mutating func reset(_ group: Group) {
        if group == .points {
            for point in Point.allCases { for i in 0..<3 { self[point.key(i)] = 0 } }
        } else {
            for t in Trait.allCases where t.group == group { self[t.key] = 0 }
        }
    }

    // The templates change shape only. Pigment, clothing, proportions and point edits survive.
    enum Template: String, CaseIterable {
        case oval = "Oval", angular = "Angular", round = "Round", heart = "Heart", long = "Long", square = "Square"
        var traits: [Trait: Int] {
            switch self {
            case .oval: [.width: -28, .length: 25, .jaw: -34, .eyeSize: 19, .lipWidth: 20, .chinWidth: -15]
            case .angular: [.width: -25, .length: 48, .jaw: 45, .cheekHeight: 62, .cheeks: -57, .chinDepth: 44,
                            .eyeTilt: 36, .browRidge: 58, .browHeight: -25, .tipDepth: 40, .noseWidth: -42, .lipWidth: 34]
            case .round: [.width: 68, .length: -52, .cheeks: 70, .eyeSize: 45, .eyeGap: 32, .chinLength: -42,
                          .browArch: 20, .noseLength: -40, .noseWidth: 48, .lipHeight: 26, .lowerLip: 50]
            case .heart: [.temples: 54, .jaw: -68, .chinWidth: -61, .cheekHeight: 38, .browArch: 65,
                          .eyeTilt: 30, .upperLip: 41, .lowerLip: 25, .corners: 31, .tipLift: 35]
            case .long: [.length: 85, .chinLength: 33, .width: -46, .noseLength: 50, .bridge: 40, .lipWidth: -15,
                         .browHeight: 29, .eyeGap: -32, .eyeDepth: -27]
            case .square: [.length: -12, .jaw: 78, .chinWidth: 57, .chinDepth: 24, .width: 45, .eyeGap: -21,
                           .eyeTilt: -32, .browRidge: 40, .noseWidth: 51, .lipWidth: 55, .lowerLip: -30]
            }
        }
    }

    // V1 uses stable trait keys and a fixed column order, independent of the
    // template menu. Keep cheek and jaw shape together. Let the other regions
    // vary independently, with less movement near the lid and lip contacts.
    private static let face = Trait.original.filter { $0.group != .colors && $0.group != .body }
    private static let variation: CharacterVariation? = {
        let anchors: [Template] = [.oval, .angular, .round, .heart, .long, .square]
        var controls = [CharacterVariation.Control]()
        for trait in face {
            let group: UInt32
            let spread: Int
            // Head width already moves the outer cheek. Limit the local
            // bulge and the vertical pull below the eyes on broad faces.
            let cheek = trait == .cheeks || trait == .cheekHeight
            switch trait {
            case .width ... .chinDepth, .cheeks, .cheekHeight: (group, spread) = (1, cheek ? 10 : 20)
            case .eyeGap ... .browRidge: (group, spread) = (2, 17)
            case .noseWidth ... .tipLift: (group, spread) = (3, 22)
            case .earSize ... .earHeight: (group, spread) = (4, 30)
            case .lipWidth ... .corners: (group, spread) = (5, 16)
            default: return nil
            }
            let centers = anchors.map { ($0.traits[trait] ?? 0) * (cheek ? 3 : 9) / 10 }
            guard let control = CharacterVariation.Control(key: trait.key, group: group,
                                                          centers: centers, spread: spread) else { return nil }
            controls.append(control)
        }
        return CharacterVariation(controls: controls)
    }()

    mutating func shape(_ template: Template) {
        let preset = template.traits
        for t in Self.face { self[t.key] = preset[t] ?? 0 }
    }

    mutating func varyFace(seed: UInt64, actorID: UInt64) -> Bool {
        guard let offsets = Self.variation?.offsets(seed: seed, actorID: actorID) else { return false }
        for (key, offset) in offsets { self[key] = offset }
        return true
    }

    /// Small, local and relative to a specific cooked base. No paths, executable
    /// data, external references, or mutable file identifiers inside this format.
    struct Project: Codable {
        let version: Int
        let base: String
        let alternate: Bool
        let source: [UInt8]
        let settings: [String: Int]

        init(design: CharacterDesign, pack: CharacterAssetPack, alternate: Bool) {
            version = design.extended ? 2 : 1
            base = pack.name
            self.alternate = alternate
            source = pack.sha256
            settings = design.values
        }

        func design() throws -> CharacterDesign {
            guard version == (additional.isDisjoint(with: settings.keys) ? 1 : 2),
                  source.count == 32, settings.count <= keys.count,
                  settings.allSatisfy({ keys.contains($0.key) && Trait.bounds($0.key).contains($0.value) })
            else { throw CharacterLabAsset.Failure.invalidPack }
            var result = CharacterDesign()
            for (key, value) in settings { result[key] = value }
            guard version == 1 || result.extended else { throw CharacterLabAsset.Failure.invalidPack }
            return result
        }

        static let limit = 16 * 1024
        static func read(_ url: URL) throws -> Project {
            try readWithBytes(url).project
        }

        // Keep the bytes whose identity was checked. Never reopen a mutable
        // input for the receipt after it has already been decoded.
        static func readWithBytes(_ url: URL) throws -> (project: Project, bytes: Data) {
            // DecodingError can include untrusted field names in its
            // coding path. Keep both filenames and JSON out of CLI errors.
            guard let data = try? BoundedAssetFile.read(url, maximumBytes: limit),
                  let file = try? JSONDecoder().decode(Project.self, from: data)
            else { throw CharacterLabAsset.Failure.invalidPack }
            _ = try file.design()
            return (file, data)
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(self)
            guard data.count <= Self.limit else { throw CharacterLabAsset.Failure.invalidPack }
            return data
        }

        func write(_ url: URL, replace: Bool = true) throws {
            let data = try encoded()
            guard url.isFileURL, url.pathExtension.lowercased() == "json" else {
                throw CharacterLabAsset.Failure.invalidPack
            }
            try data.write(to: url, options: replace ? .atomic : .withoutOverwriting)
        }
    }
}

extension CharacterDesign.Trait: Comparable {
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
