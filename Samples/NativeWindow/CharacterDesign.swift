import AegisAssets
import Foundation

/// Signed artistic offsets from the selected pack. Never a claim about measured anatomy.
struct CharacterDesign: Equatable {
    enum Group: String, CaseIterable {
        case shape = "Head & jaw", eyes = "Eyes & brows", nose = "Nose & ears", mouth = "Lips & cheeks"
        case points = "Sculpt points", body = "Proportions", colors = "Color & hair"
    }

    enum Trait: Int, CaseIterable {
        case width, length, forehead, temples, jaw, chinWidth, chinLength, chinDepth
        case eyeGap, eyeHeight, eyeSize, eyeTilt, eyeDepth, browHeight, browArch, browRidge
        case noseWidth, noseLength, tipDepth, bridge, tipLift, earSize, earSpread, earHeight
        case lipWidth, lipHeight, upperLip, lowerLip, lipDepth, corners, cheeks, cheekHeight
        case stature, shoulders, chest, waist, hips, depth, thighs, calves, neck
        case skin, warmth, flush, iris, irisLight, hair, hairWarmth, volume, outfit, dye

        var key: String { String(describing: self) }
        var group: Group {
            switch self {
            case .width ... .chinDepth: .shape
            case .eyeGap ... .browRidge: .eyes
            case .noseWidth ... .earHeight: .nose
            case .lipWidth ... .cheekHeight: .mouth
            case .stature ... .neck: .body
            default: .colors
            }
        }
        var label: String { Self.labels[rawValue] }
        private static let labels = [
            "Head width", "Face length", "Forehead", "Temple width", "Jaw width", "Chin width", "Chin length", "Chin projection",
            "Spacing", "Eye height", "Eye size", "Outer tilt", "Socket depth", "Brow height", "Brow arch", "Brow ridge",
            "Nose width", "Nose length", "Tip projection", "Bridge height", "Tip lift", "Ear size", "Ear spread", "Ear height",
            "Mouth width", "Mouth height", "Upper fullness", "Lower fullness", "Lip projection", "Corner lift", "Cheek fullness", "Cheek height",
            "Height", "Shoulders", "Chest", "Waist", "Hips", "Torso depth", "Thighs", "Calves", "Neck width",
            "Skin depth", "Undertone", "Rosiness", "Iris hue", "Iris lightness", "Hair lightness", "Hair warmth", "Hair volume", "Fabric lightness", "Fabric hue"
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
    private(set) var values = [String: Int]()
    var neutral: Bool { values.isEmpty }

    subscript(_ key: String) -> Int {
        get { values[key] ?? 0 }
        set {
            let clamped = min(100, max(-100, newValue))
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

    mutating func shape(_ template: Template?) {
        let preset = template?.traits
        for t in Trait.allCases where t.group != .colors && t.group != .body {
            self[t.key] = preset?[t] ?? (template == nil ? Int.random(in: -72...72) : 0)
        }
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
            version = 1
            base = pack.name
            self.alternate = alternate
            source = pack.sha256
            settings = design.values
        }

        func design() throws -> CharacterDesign {
            guard version == 1, source.count == 32, settings.count <= keys.count,
                  settings.allSatisfy({ keys.contains($0.key) && (-100...100).contains($0.value) })
            else { throw CharacterLabAsset.Failure.invalidPack }
            var result = CharacterDesign()
            for (key, value) in settings { result[key] = value }
            return result
        }

        static let limit = 16 * 1024
        static func read(_ url: URL) throws -> Project {
            let data = try BoundedAssetFile.read(url, maximumBytes: limit)
            let file = try JSONDecoder().decode(Project.self, from: data)
            _ = try file.design()
            return file
        }

        func write(_ url: URL, replace: Bool = true) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(self)
            guard data.count <= Self.limit, url.isFileURL, url.pathExtension.lowercased() == "json" else {
                throw CharacterLabAsset.Failure.invalidPack
            }
            try data.write(to: url, options: replace ? .atomic : .withoutOverwriting)
        }
    }
}

extension CharacterDesign.Trait: Comparable {
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
