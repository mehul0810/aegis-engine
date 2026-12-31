import AegisCore
import Foundation
import simd

/// Cast V2. Geography is an authored styling palette. A shared facial
/// structure requires an explicit family ID. No biographical inputs.
struct CharacterPopulation: Equatable, Encodable {
    typealias Trait = CharacterDesign.Trait

    enum Region: String, CaseIterable, Encodable {
        case mixed, coast, highlands, inland, city, custom

        var label: String {
            switch self {
            case .mixed: "Mixed"
            case .coast: "Coast"
            case .highlands: "Highlands"
            case .inland: "Inland"
            case .city: "City"
            case .custom: "Custom"
            }
        }
        // Exposure, fabric palette and cut length. These are editable art
        // directions for the sample world, never a map of real populations.
        var defaults: SIMD3<Int> {
            switch self {
            case .mixed, .custom: .zero
            case .coast: [55, -35, 15]
            case .highlands: [12, 48, 37]
            case .inland: [40, 25, -28]
            case .city: [-25, -12, -12]
            }
        }
    }

    let youngest: Int
    let oldest: Int
    let family: String?
    let region: Region
    let exposure: Int
    let palette: Int
    let length: Int
    var relatives: Bool { family != nil }

    static func parse(_ options: [String: String]) throws -> Self {
        let ages = (options["--ages"] ?? "20-65").split(separator: "-", omittingEmptySubsequences: false)
        let family = options["--family"].flatMap(CharacterCast.number)
        guard ages.count == 2, let first = Int(ages[0]), let last = Int(ages[1]),
              let region = Region(rawValue: options["--region"] ?? "mixed"),
              options["--family"] == nil || family != nil else { throw CharacterCast.Failure.invalidPopulation }
        func offset(_ key: String) throws -> Int? {
            guard let value = options[key] else { return nil }
            guard let amount = Int(value) else { throw CharacterCast.Failure.invalidPopulation }
            return amount
        }
        return try Self(youngest: first, oldest: last, family: family, region: region,
                        exposure: offset("--exposure"), palette: offset("--palette"), length: offset("--length"))
    }

    init(youngest: Int = 20, oldest: Int = 65, family: UInt64? = nil, region: Region = .mixed,
         exposure: Int? = nil, palette: Int? = nil, length: Int? = nil) throws {
        let defaults = region.defaults
        self.exposure = exposure ?? defaults.x
        self.palette = palette ?? defaults.y
        self.length = length ?? defaults.z
        self.youngest = youngest
        self.oldest = oldest
        self.family = family.map { String($0) }
        self.region = region
        guard Trait.ages.contains(youngest), Trait.ages.contains(oldest), youngest <= oldest,
              family != 0, [self.exposure, self.palette, self.length].allSatisfy({ (-100...100).contains($0) })
        else { throw CharacterCast.Failure.invalidPopulation }
    }

    // Coupled, bounded directions. Within a group, a column moves several
    // structures together. Each group is shuffled independently. The first
    // eight rows control framing and jaw without forcing a particular nose,
    // mouth, eyelid, build, complexion or hairstyle.
    private static let faces: CharacterVariation? = {
        let rows: [(Trait, UInt32, [Int], Int)] = [
            (.width,        1, [-40, 40,-23, 31, 46,-54, 12, -8], 9),
            (.length,       1, [ 40,-30,-20, 15,  2, -3, 47,-44], 9),
            (.temples,      1, [ 26,  7, 53,-38,-24, 32,  2,-16], 16),
            (.jaw,          1, [-33,-28,-50, 38, -9, 34, 12, 27], 15),
            (.chinWidth,    1, [ 14, 28,-30, 38,-42,  2,-26, 18], 18),
            (.chinLength,   1, [  8,-17,-28,-10, 41, -5, 17,-17], 14),
            (.cheekWidth,   1, [ 15, 10, 44,-18, 20,  0,-24,-32], 16),
            (.jawAngle,     1, [ 24,-30, 34,-45, 18,-22, 40,-42], 14),
            (.forehead,     2, [ 26,-31, 10,-14, 36,  4], 20),
            (.chinDepth,    2, [ 28,-20,-27, 31,-14,  0], 16),
            (.cheeks,       2, [-32, 42, -9,  0, 26,-21], 11),
            (.cheekHeight,  2, [ 31, -9, 42,-39, 21,-20], 12),
            (.eyeGap,       3, [ 34,-25, 20, -4,-39, 27,  6,-16], 11),
            (.eyeSize,      3, [-14,  6, 28,-24, -6, 21, 37,-34], 11),
            (.eyeTilt,      3, [ 22,-23, -9, 14, 29,-24,  8, -9], 8),
            (.opening,      3, [-38, 28,-26,  8,-13, 18, 19,-35], 13),
            (.socketFold,   3, [ 29,  9, 35,-36, 36,-17,-42,  8], 21),
            (.eyeHeight,    4, [-36, 30, -8, 40,-15,  0], 14),
            (.eyeDepth,     4, [-23, 16, 27,-36, 11,-21], 11),
            (.browHeight,   4, [-23, 35, 41, -9,  8,-38], 11),
            (.browRidge,    4, [ 39,-10,-20, 17,-30, 40], 18),
            (.browArch,     5, [ 34, 19,-46, 55,-28,  7], 16),
            (.browSlant,    5, [ 30,-40, 18,-21,-15, 29], 17),
            (.browMass,     5, [ 44,-23, 64,-12, 24, 10], 18),
            (.browLength,   5, [ 18,-35, 28,  6, 32,-19], 12),
            (.noseWidth,    6, [-46, 37,-26, 52,-22, 20, 11,-39], 12),
            (.noseRoot,     6, [-28, 24, -9, 16, 40,-45, 46,-12], 13),
            (.tipWidth,     6, [-26, -8, 25, 24,-43, 36,-26, 40], 13),
            (.tipDepth,     7, [ 38,-14,-23, 10, 39,-16, 12, -6], 12),
            (.noseLength,   7, [ 34,-32, 11, -4, -8, 31,-43, 21], 12),
            (.tipLift,      7, [-30, 15, 34,-35, 25, -7, 34, -9], 12),
            (.bridge,       7, [ 42,-18,-17, 35, 13,-34,  6, 33], 18),
            (.lipWidth,     8, [-36, 33,-19, 44, -5,-38, 14, 35], 12),
            (.upperLip,     8, [ 45, 31,-41,-30, 40,  5,-52, -5], 15),
            (.lowerLip,     8, [ 28, 57, -6,-48,-22,-41,  6, 32], 15),
            (.lipDepth,     8, [ 19, -4,-22,  3,-12,-29,  1, 24], 12),
            (.cupid,        8, [ 40,-26,-14, 16, 46,-38, 30, -2], 19),
            (.lipHeight,    9, [-35, 17, 38,-31, 11, 37,-13,  6], 15),
            (.corners,      9, [ 16,-17,  7,-13, 30,-24, -4, 12], 9),
            (.earSize,     10, [ 17,-28, 39,  2], 20),
            (.earSpread,   10, [-23, 17, 35,-14], 14),
            (.earHeight,   10, [ 19,-28, -4, 11], 12),
            (.asymmetry,   11, [-48, 42,-18, 25], 11)
        ]
        return profile(rows)
    }()

    private static func profile(_ rows: [(Trait, UInt32, [Int], Int)]) -> CharacterVariation? {
        let controls = rows.compactMap { CharacterVariation.Control(key: $0.0.key, group: $0.1,
                                                                    centers: $0.2, spread: $0.3) }
        guard controls.count == rows.count else { return nil }
        return CharacterVariation(controls: controls)
    }

    // Sample expression after choosing a face. It is editable through
    // New face and New person but never decides a tie or family likeness.
    private static let expression = profile([
        (.lipPress, 37, [82, 38, -17, 67, 12, 49], 14)
    ])

    private static let details = profile([
        (.bust,          20, [-54, 62, 15,-31, 35,  2], 20),
        (.bustHeight,    20, [ 15,-12, 28,  8,-28,-15], 18),
        (.bustSpacing,   20, [-35, 18, 30, -8,-18, 11], 14),
        (.ribs,          21, [-29, 15, 27, -8], 18),
        (.abdomen,       21, [-31,  7, 59, 17], 18),
        (.seat,          22, [ 38,-29,  5, 24], 19),
        (.upperArm,      22, [  4, 34,-35, 16], 21),
        (.shoulderDrop,  23, [-42, 30,-26, 18], 16),
        (.wear,          24, [-42, 29,  6,-27, 21, 37], 15),
        (.fineLines,     25, [ 34, 10,-35,-12], 17),
        (.freckles,      26, [-25, 36,-40, 53,-69,-29, 14,  4], 21),
        (.marks,         27, [  0], 100),
        (.silver,        28, [-20,-44, 10,-18, 21, -8], 15),
        (.eyeFinish,     36, [94, 98, 100, 96], 0),
        (.irides,        29, [-38, 17, 52,-25], 27),
        (.limbus,        30, [-25,  4, 15, 40], 19),
        (.cut,           31, [-63, 67, 26,-25,-58,  2], 20),
        (.fringe,        31, [-15, 21, 46,-55, 38,-31], 18),
        (.wave,          32, [-58, 72, 16,-10], 24),
        (.sweep,         32, [ 31,-26, 46,-41], 24),
        (.browTone,      33, [ 29,  5,-16,-19], 19),
        (.hairstyle,     35, CharacterHaircut.Style.allCases.dropFirst().map(\.rawValue), 0)
    ])

    private static let generation = CharacterVariation.Control(key: "life", group: 34,
        centers: (0..<16).map { -94 + ($0 * 188 + 7) / 15 }, spread: 6)
        .flatMap { CharacterVariation(controls: [$0]) }

    // Approximate face-space distances for choosing between proposals. Only
    // internal proportions and bone landmarks enter the score. Values for
    // hair, clothing, age and tint cannot break a tie between similar faces.
    private struct Shape {
        let coordinates: [Int]
        let features: [Int]
        init(_ design: CharacterDesign) {
            func t(_ key: Trait) -> Int { design[key.key] }
            // The mouth has a smaller travel range than the other controls.
            features = [t(.width), t(.length), t(.eyeGap), t(.opening), t(.browHeight),
                        t(.noseWidth), t(.noseLength), t(.tipDepth), 2 * t(.lipWidth), t(.lipHeight),
                        2 * t(.corners), t(.jawAngle)]
            let eye = 65 * t(.eyeGap) + 34 * t(.width)
            let length = t(.length)
            let nose = 32 * length + 74 * t(.noseLength) - 42 * t(.tipLift)
            let mouth = 60 * length - 58 * t(.lipHeight)
            coordinates = [
                eye, 62 * t(.eyeHeight), 36 * t(.eyeSize) + 21 * t(.opening), 55 * t(.eyeTilt),
                64 * t(.browHeight), 30 * t(.browArch) + 20 * t(.browSlant),
                50 * t(.noseWidth) + 22 * t(.tipWidth), nose, 33 * t(.bridge) + 26 * t(.tipDepth),
                66 * t(.lipWidth) + 19 * t(.width), mouth, 17 * (t(.upperLip) + t(.lowerLip)),
                55 * t(.width) + 28 * t(.cheekWidth), 38 * t(.cheeks), 40 * t(.cheekHeight),
                41 * t(.jaw) + 27 * t(.width), 44 * length + 38 * t(.chinLength)
            ]
        }

        // A high overall distance can still leave four broad, identical
        // mouths in a row. Reward the spread in a four-person preview.
        // Stop rewarding a cue once it already spans most of its range.
        func contrast(_ previous: [Self]) -> Int {
            var sum = 0
            for i in features.indices {
                var lo = features[i], hi = features[i]
                for p in previous {
                    lo = min(lo, p.features[i])
                    hi = max(hi, p.features[i])
                }
                sum += min(61, hi - lo)
            }
            return sum
        }
        func distance(_ other: Self) -> Int {
            // A single extreme feature cannot compensate for every other
            // region matching. Clamp each squared distance before adding.
            var sum = 0
            for (a, b) in zip(coordinates, other.coordinates) {
                let d = min(4_000, abs(a - b))
                sum += d * d
            }
            return sum
        }
    }

    private static func proposal(_ features: [String: Int]) -> CharacterDesign {
        var result = CharacterDesign()
        for (key, value) in features { result[key] = value }
        func t(_ key: Trait) -> Int { features[key.key] ?? 0 }
        func set(_ key: Trait, _ value: Int, _ limit: Int) {
            result[key.key] = min(limit, max(-limit, value))
        }
        // Keep the orbital centres within their sockets on narrow heads.
        // Leave a small philtrum between a lowered nose and a raised mouth.
        set(.eyeGap, t(.eyeGap) - t(.width) / 6, 37)
        set(.eyeTilt, t(.eyeTilt), 27)
        set(.width, t(.width), 44)
        set(.length, t(.length), 43)
        set(.cheeks, t(.cheeks), 34)
        set(.cheekWidth, t(.cheekWidth), 38)
        // Soften the two corners when a short face and low gonial angle
        // coincide. Keep some chin structure under very broad cheeks.
        let jaw = t(.jaw) - t(.width) / 4
        set(.jaw, jaw, 34)
        set(.jawAngle, t(.jawAngle) - min(0,t(.length)) / 5, 39)
        set(.chinWidth, t(.chinWidth) - t(.jaw) / 5, 35)
        set(.eyeSize, t(.eyeSize) - t(.opening) / 5, 33)
        set(.opening, t(.opening) - max(0,t(.eyeSize)) / 5, 35)
        set(.browHeight, t(.browHeight) + t(.eyeHeight) / 4, 40)
        set(.noseWidth, t(.noseWidth), 48)
        set(.noseLength, t(.noseLength) + t(.tipLift) / 5, 42)
        set(.lipHeight, t(.lipHeight) - t(.noseLength) / 3, 48)
        // Do not stack a narrow mouth on a compressed lower face or
        // pull both corners right out towards the ears on a broad jaw.
        let lower = result[Trait.jaw.key] + result[Trait.width.key] / 2
        let fullness = max(0, t(.upperLip) + t(.lowerLip))
        let low = -25 + max(0, -lower) / 3 + fullness / 7
        let mouth = max(low, t(.lipWidth) * 2 / 3 - lower / 6)
        set(.lipWidth, mouth, 26)
        // The corners travel with the upper lip. Leaving them behind on
        // a high or wide mouth would turn the resting pose into a frown.
        let corner = t(.corners) * 4 / 5 + max(0, result[Trait.lipHeight.key]) / 4
        set(.corners, max(-6,corner) + max(0, mouth) / 8 + 5, 32)
        // A narrow mouth should still be wider than a broad nose.
        let width = result[Trait.lipWidth.key]
        if width < 0 {
            set(.noseWidth, min(t(.noseWidth), 48 + width / 2), 48)
        }
        set(.chinLength, t(.chinLength) - t(.lipHeight) / 5, 50)
        return result
    }

    // Fit combinations after selecting individual proportions. A high
    // gonial angle, broad cheekbones and a narrow jaw otherwise all
    // pull the lower face in the same direction. Apply once before
    // explicit locks, with the same limits on the family contribution.
    private static func balance(_ input: CharacterDesign) -> CharacterDesign {
        func t(_ key: Trait) -> Int { input[key.key] }
        var result = input
        let taper = -t(.jaw) + max(0,t(.cheekWidth))/2 + max(0,t(.jawAngle))/2 - min(0,t(.width))/4
        let ease = max(0, taper - 39)
        result[Trait.jaw.key] += ease * 3 / 5
        result[Trait.chinWidth.key] += min(max(0, 6-t(.chinWidth)), ease/3)
        result[Trait.jawAngle.key] -= min(max(0,t(.jawAngle)), ease/4)

        // Ease the downward pull on a full lower lip. Reduce the
        // crease at raised corners on thinner vermilion.
        let excess = max(0, -t(.lipHeight) - 25)
        result[Trait.lipHeight.key] += excess*2/3
        result[Trait.lowerLip.key] -= min(excess, max(0, t(.lowerLip)-37)/2)
        let thin = max(0, -t(.upperLip)-t(.lowerLip)-22)
        result[Trait.corners.key] -= min(max(0,t(.corners)-12), thin/3)
        return result
    }

    // The camera follows the eyes. Measure shifts in the visible ridges and
    // creases in that frame, rather than rewarding an entire face moving
    // together. These integer approximations are calibrated on the three
    // neutral lab heads. No images or actor history are needed at runtime.
    private struct Proposal {
        let design: CharacterDesign
        let shape: Shape
        private struct Cue {
            let value: Int
            let weight: Int
            let adjustment: (key: Trait, steps: Int, range: ClosedRange<Int>)?

            init(_ value: Int, weight: Int = 1, adjust: (Trait, Int, ClosedRange<Int>)? = nil) {
                self.value = value
                self.weight = weight
                self.adjustment = adjust
            }
        }

        private let portrait: [Cue]

        init(_ raw: [String: Int]) {
            let initial = CharacterPopulation.proposal(raw)
            shape = Shape(initial)
            let fit = CharacterPopulation.balance(initial)
            design = fit
            func t(_ trait: Trait) -> Int { fit[trait.key] }
            let h = t(.eyeHeight), d = t(.eyeDepth), e = t(.eyeSize)
            let l = t(.length), w = t(.width), j = t(.jaw)
            let open = t(.opening), cheek = t(.cheeks), span = t(.cheekWidth)
            let brow = t(.browHeight), forehead = t(.forehead)
            let socket = 6*d - 4*t(.browRidge) - 4*forehead + 3*e
            let lips = 9*l + 10*h - 7*t(.lipHeight) - 3*t(.corners)
            portrait = [
                Cue(15*t(.eyeGap) + 8*w + 6*t(.temples) + 2*d - e,
                    weight: 2, adjust: (.eyeGap, 6, -37...37)),
                Cue(11*brow + 3*t(.browArch) - 7*h + 3*l - 2*open,
                    weight: 3, adjust: (.browHeight, 7, -40...40)),
                Cue(socket - 3*t(.cheekHeight) + 2*brow - 2*cheek,
                    weight: 2, adjust: (.eyeDepth, 7, -47...38)),
                Cue(8*t(.noseLength) + 8*h + 5*l - 3*t(.tipLift) + open,
                    weight: 4, adjust: (.noseLength, 7, -42...42)),
                Cue(lips + 2*open + t(.lowerLip), weight: 5, adjust: (.lipHeight, -7, -33...48)),
                Cue(6*t(.noseWidth) + 4*w + 5*t(.tipDepth) + 3*cheek,
                    adjust: (.tipDepth, 5, -35...51)),
                Cue(10*cheek + 3*t(.cheekHeight) - 2*d + 3*span - 2*j - 2*forehead,
                    adjust: (.cheeks, 6, -34...34)),
                Cue(8*j + 4*w - 6*t(.jawAngle) - 2*span + 2*t(.chinLength) + 2*l),
                Cue(3*t(.eyeTilt) + t(.browSlant) + 2*e + 7*h + 2*open,
                    adjust: (.eyeTilt, 4, -27...27)),
                Cue(11*t(.lipWidth) + 3*w + 5*j + 2*t(.upperLip))
            ]
        }

        // Give more weight to brow, nose and mouth position. A gap of
        // 680 internal units contributes half the limit. Doubling a large
        // offset cannot dominate the other features.
        private func difference(_ other: Self) -> Int {
            var result = 0
            for i in portrait.indices {
                let d = portrait[i].value - other.portrait[i].value
                let square = d*d
                result += portrait[i].weight * (10_000 * square / (680*680 + square))
            }
            return result
        }

        // A block still contains some close neighbours. Make one small,
        // simultaneous spacing adjustment to their common projections.
        // Only nearby faces exert pressure. The first draw is the anchor.
        // The maximum influence occurs at a gap of 360 internal units.
        // A large existing difference needs no further amplification.
        func spaced(in block: [Self], at position: Int) -> CharacterDesign {
            guard position != 0 else { return design }
            var pressure = Array(repeating: 0, count: portrait.count)
            var total = 0
            for (i, other) in block.enumerated() where i != position {
                let reach = max(0, 36_000 - difference(other)) / 100
                if reach == 0 { continue }
                let weight = reach * reach
                total += weight
                for j in portrait.indices {
                    let gap = portrait[j].value - other.portrait[j].value
                    let influence = 2 * 360 * 1024 * gap / (360*360 + gap*gap)
                    pressure[j] += weight * influence
                }
            }
            // Fade the last distant neighbour out. Round symmetrically.
            let scale = max(1_000, total) * 1024
            var result = design
            for (index, cue) in portrait.enumerated() {
                guard let (key, steps, limits) = cue.adjustment else { continue }
                let amount = pressure[index] * steps
                let delta = amount.signum() * ((abs(amount) + scale / 2) / scale)
                let value = design[key.key] + delta
                result[key.key] = min(limits.upperBound, max(limits.lowerBound, value))
            }
            return result
        }

        func score(among others: [Self], preview: [Shape]) -> Int {
            guard !others.isEmpty else { return 0 }
            var nearest = Int.max, first = Int.max, second = Int.max
            for other in others {
                nearest = min(nearest, shape.distance(other.shape))
                let delta = difference(other)
                second = min(second, max(first, delta))
                first = min(first, delta)
            }
            // A strong cue shared with one person should not result in a
            // cluster of near matches. Keep the closest pair most important.
            let separation = others.count == 1 ? first : (2*first + second) / 3
            return nearest + shape.contrast(preview) * 380_000 + separation * 5_000
        }
    }

    // One block is independent of the request window. Preserve the first
    // option as its anchor. Fill the other positions, then revisit each
    // once because its closest neighbour may have arrived later. At most
    // 1 + 31*8 proposals per block. A request touches at most two blocks.
    private static func block(_ model: CharacterVariation, seed: UInt64, start: UInt64) throws -> [Proposal] {
        let size = 1 + Int(min(31, UInt64.max - start))
        var choices = [[Proposal]]()
        var selected = [Proposal]()
        for i in 0..<size {
            var row = [Proposal]()
            let window = selected.suffix(3).map(\.shape)
            var best = Int.min, pick = 0
            for candidate in 0..<(i == 0 ? 1 : 8) {
                let world = seed &+ (UInt64(candidate) &* 0x9e3779b97f4a7c15)
                guard let raw = model.offsets(seed: world, actorID: start + UInt64(i)) else {
                    throw CharacterCast.Failure.cannotFit
                }
                let entry = Proposal(raw)
                let score = entry.score(among: selected, preview: window)
                if score > best { best = score; pick = candidate }
                row.append(entry)
            }
            choices.append(row)
            selected.append(row[pick])
        }
        for i in 1..<size {
            var others = selected
            others.remove(at: i)
            let group = (i / 4) * 4
            let window = others[group..<min(group + 3, others.count)].map(\.shape)
            var best = selected[i].score(among: others, preview: window)
            for candidate in choices[i] {
                let score = candidate.score(among: others, preview: window)
                if score > best { selected[i] = candidate; best = score }
            }
        }
        return selected
    }

    func faces(seed: UInt64, first: UInt64, count: Int) throws -> [CharacterDesign] {
        guard (1...32).contains(count), first > 0, first <= .max - UInt64(count - 1),
              let model = Self.faces else { throw CharacterCast.Failure.cannotFit }
        let shared = family.flatMap(UInt64.init).flatMap {
            model.offsets(seed: seed ^ 0x2ee61b6b7df874c7, actorID: $0)
        }.map { Self.balance(Self.proposal($0)) }
        var selected = [CharacterDesign]()
        while selected.count < count {
            let next = first + UInt64(selected.count)
            let skip = Int((next - 1) % 32)
            let block = try Self.block(model, seed: seed, start: next - UInt64(skip))
            for i in skip..<min(block.count, skip + count - selected.count) {
                let id = first + UInt64(selected.count)
                // Family resemblance only affects the declared traits.
                var design = block[i].spaced(in: block, at: i)
                if let shared {
                    for (key, weight) in Self.resemblance where weight > 0 {
                        design[key] = (design[key] * (100 - weight) + shared[key] * weight) / 100
                    }
                }
                guard let rest = Self.expression?.offsets(seed: seed, actorID: id) else {
                    throw CharacterCast.Failure.cannotFit
                }
                for (key, value) in rest { design[key] = value }
                selected.append(design)
            }
        }
        return selected
    }

    private static let resemblance: [String: Int] = {
        var values = [String: Int]()
        for trait in Trait.allCases {
            let amount: Int
            switch trait {
            case .eyeGap, .eyeSize, .eyeTilt, .opening, .socketFold, .noseRoot, .tipWidth, .noseWidth ... .tipLift:
                amount = 66
            case .width ... .chinDepth, .cheekWidth, .jawAngle: amount = 58
            case .lipWidth ... .lipDepth, .cupid, .browArch, .eyeDepth: amount = 53
            case .asymmetry, .corners: amount = 0
            default: amount = 33
            }
            values[trait.key] = amount
        }
        return values
    }()

    func design(seed: UInt64, id: UInt64, face: CharacterDesign, style: [String: Int]) throws -> CharacterDesign {
        guard let details = Self.details?.offsets(seed: seed, actorID: id),
              let draw = Self.generation?.offsets(seed: seed, actorID: id)?["life"]
        else { throw CharacterCast.Failure.cannotFit }
        var result = face
        for (key, value) in style { result[key] = value }
        for (key, value) in details { result[key] = value }
        let years = youngest + (draw + 100) * (oldest - youngest + 1) / 201
        result[Trait.age.key] = years - Trait.ageOrigin
        result[Trait.dye.key] += palette / 2
        result[Trait.wear.key] += exposure / 2
        result[Trait.cut.key] += length / 2
        result[Trait.upperArm.key] += (result[Trait.shoulders.key] + result[Trait.chest.key]) / 4
        result[Trait.neck.key] += result[Trait.shoulders.key] / 5
        // Offset appearance within a family, without copying age,
        // build, hair style or clothing from any relative.
        if let family, let number = UInt64(family),
           let base = CharacterCast.style(seed: seed ^ 0x6f6b9ad11bc1c6ad, actorID: number) {
            for t: Trait in [.skin, .warmth, .iris, .irisLight, .hair, .hairWarmth] {
                if let common = base[t.key] { result[t.key] = (3 * common + 2 * result[t.key]) / 5 }
            }
        }
        return result
    }

    struct Separation: Encodable, Equatable {
        let minimumRMSMicrometers: Int
        let minimumChangedRegions: Int
    }

    /// Sample actual rest vertices on this pack, once per batch. Use the
    /// entire face chart, including vertices on either side of UV seams.
    /// Only aggregate lower bounds for the batch go into the manifest.
    private static func anchors(_ model: CharacterLabAsset) throws -> [[SIMD3<Float>]] {
        let groups: [[CharacterDesign.Point]] = [
            [.forehead, .chin, .leftJaw, .rightJaw],
            [.leftBrow, .rightBrow, .leftEye, .rightEye],
            [.bridge, .tip, .leftNostril, .rightNostril],
            [.leftCheek, .rightCheek], [.lip, .leftCorner, .rightCorner]
        ]
        let bind = CharacterSculpt(.init(), model: model)
        let face = model.bindings.filter { $0.1.mesh.materials[0].handle.rawValue == 0 }
        let count = face.reduce(0) { $0 + $1.1.mesh.vertices.count }
        guard (17...12_000).contains(count) else { throw CharacterCast.Failure.cannotFit }
        let vertices = face.flatMap { $0.1.mesh.vertices.map(\.position) }
        return try groups.map { group in
            try group.map { point in
                let target = bind.landmark(point)
                guard let best = vertices.min(by: {
                    simd_distance_squared($0, target) < simd_distance_squared($1, target)
                }) else { throw CharacterCast.Failure.cannotFit }
                return best
            }
        }
    }

    /// Evaluate the final locked designs on the same fitted surface used
    /// by the editor. A change of age or clothing cannot pass this test.
    /// Give each region equal weight and ignore overall translation.
    @discardableResult
    func check(_ designs: [CharacterDesign], model: CharacterLabAsset) throws -> Separation? {
        guard (1...32).contains(designs.count) else { throw CharacterCast.Failure.invalidRange }
        if designs.count == 1 { return nil }
        let points = try Self.anchors(model)
        let floor: Float = relatives ? 0.065 : 0.15
        let local: Float = relatives ? 0.045 : 0.10
        let minimum = relatives ? 500_000 : 6_000_000
        var results = [(Shape, [[SIMD3<Float>]])]()
        var least = Float.greatestFiniteMagnitude
        var fewest = points.count
        for design in designs {
            let shape = Shape(design)
            var neutral = design
            neutral[Trait.lipPress.key] = 0
            for t in Trait.allCases where ![.shape, .eyes, .nose, .mouth, .planes].contains(t.group) {
                if t != .browLength && t != .browMass && t != .browSlant { neutral[t.key] = 0 }
            }
            let sculpt = CharacterSculpt(neutral, model: model)
            let surface = points.map { group in group.map { sculpt.move($0, hair: false) } }
            for (other, previous) in results {
                guard other.distance(shape) >= minimum else { throw CharacterCast.Failure.similar }
                var shift = SIMD3<Float>.zero
                var error: Float = 0
                var changed = 0
                for (a, b) in zip(surface, previous) {
                    var mean = SIMD3<Float>.zero
                    var square: Float = 0
                    for (x, y) in zip(a,b) {
                        mean += x - y
                        square += simd_distance_squared(x,y)
                    }
                    shift += mean / Float(a.count)
                    error += square / Float(a.count)
                    if square >= local * local * Float(a.count) { changed += 1 }
                }
                let variance = error / Float(points.count) - simd_length_squared(shift / Float(points.count))
                guard variance.isFinite, variance >= floor * floor, changed >= 2
                else { throw CharacterCast.Failure.similar }
                least = min(least, sqrt(variance))
                fewest = min(fewest, changed)
            }
            results.append((shape, surface))
        }
        return Separation(minimumRMSMicrometers: Int(least * 10_000), minimumChangedRegions: fewest)
    }
}
