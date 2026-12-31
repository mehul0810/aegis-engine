import AegisCore
import Foundation

/// One V1 casting decision. The lab owns these ranges and part assignments.
struct CharacterCast: Equatable {
    typealias Trait = CharacterDesign.Trait
    enum Failure: Error {
        case invalidRange, invalidLocks, duplicate, cannotFit, destination, source, invalidPopulation, similar
    }

    enum Region: String, CaseIterable {
        case head = "Head", eyes = "Eyes", nose = "Nose & ears", mouth = "Mouth", body = "Build"
        case skin = "Skin", pigment = "Irises", hair = "Hair", fabric = "Clothes"

        var traits: Set<Trait> {
            let range: ClosedRange<Trait>
            switch self {
            case .head: range = .width ... .chinDepth
            case .eyes: range = .eyeGap ... .browRidge
            case .nose: range = .noseWidth ... .earHeight
            case .mouth: range = .lipWidth ... .cheekHeight
            case .body: range = .stature ... .neck
            case .skin: range = .skin ... .flush
            case .pigment: range = .iris ... .irisLight
            case .hair: range = .hair ... .volume
            case .fabric: range = .outfit ... .dye
            }
            var result = Set(Trait.allCases.filter(range.contains))
            switch self {
            case .head: result.formUnion([.cheekWidth, .jawAngle, .asymmetry])
            case .eyes: result.formUnion([.opening, .socketFold, .browLength, .browSlant, .browMass, .browTone])
            case .nose: result.formUnion([.tipWidth, .noseRoot])
            case .mouth: result.formUnion([.cupid, .lipPress])
            case .body: result.formUnion(Trait.allCases.filter { $0.group == .figure })
            case .skin: result.formUnion([.age, .wear, .freckles, .marks, .fineLines])
            case .pigment: result.formUnion([.eyeFinish, .irides, .limbus])
            case .hair: result.formUnion([.silver, .cut, .wave, .fringe, .sweep, .hairstyle])
            case .fabric: break
            }
            return result
        }
    }

    static func supported(detailed: Bool, extended: Bool = true) -> Set<Trait> {
        let all = Set(detailed && extended ? Trait.allCases : Trait.original)
        return detailed ? all : all.subtracting(Region.pigment.traits)
    }

    static func number(_ raw: String) -> UInt64? {
        guard (1...20).contains(raw.utf8.count),
              raw.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt64(raw)
    }

    // Use the existing face columns verbatim. On the body, sample shoulder,
    // torso and limb widths together. Neither build nor pigmentation is
    // inferred from the head, outfit, actor name or selected base.
    private static let profile: CharacterVariation? = {
        let rows: [(Trait, UInt32, [Int], Int)] = [
            (.stature,   6, [-52, -30, -8, 10, 32, 54], 12),
            (.shoulders, 7, [-40, -18,  0,  36,  51,  18], 14),
            (.chest,     7, [-33,  10, -9,  23,  39,  42], 12),
            (.waist,     7, [-26,  16, -8, -17,  12,  48], 12),
            (.hips,      7, [-20,  37, 10,   3,  14,  41], 13),
            (.depth,     7, [-25,  16, -5,  14,  26,  40], 10),
            (.thighs,    7, [-18,  25, -3,  16,  27,  34], 10),
            (.calves,    7, [-24,  12, -4,  13,  30,  24], 10),
            (.neck,      7, [-18,   3, -6,  12,  28,  17], 10),
            (.skin,      8, [-23, -8, 12, 28, 51, 76], 8),
            (.warmth,    9, [-32, -12, 8, 28, 42], 10),
            (.flush,    10, [-22, 0, 17, 28], 8),
            (.iris,     11, [-25, -10, 8, 29, 50], 10),
            (.irisLight,11, [-17,   9, 1, 21, 26], 12),
            (.hair,     12, [-54, -30, -10, 12, 34, 60], 10),
            (.hairWarmth,13, [-54, -28, -7, 11, 21], 12),
            (.volume,   14, [-32, -14, 7, 28], 10),
            (.outfit,   15, [-53, -20, 10, 35, 64], 12),
            (.dye,      16, [-73, -38, 0, 42, 73], 17)
        ]
        let controls = rows.compactMap { CharacterVariation.Control(key: $0.0.key, group: $0.1,
                                                                    centers: $0.2, spread: $0.3) }
        guard controls.count == rows.count else { return nil }
        return CharacterVariation(controls: controls)
    }()

    // The original templates are useful at full strength for hand editing.
    // Avoid stacking extreme width, length and jaw displacements when
    // generating a population. Scale per control so locking a neighbour
    // never perturbs any of the remaining streams.
    private static func fitted(_ trait: Trait, _ value: Int) -> Int {
        let percent: Int
        switch trait {
        case .width, .length, .jaw, .chinWidth, .chinLength: percent = 64
        case .eyeGap, .eyeTilt, .eyeSize, .temples, .cheeks, .lipWidth: percent = 74
        default: percent = 90
        }
        return value * percent / 100
    }

    static func style(seed: UInt64, actorID: UInt64) -> [String: Int]? {
        profile?.offsets(seed: seed, actorID: actorID)
    }

    struct Actor: Equatable {
        let seed: UInt64
        let id: UInt64
        let design: CharacterDesign
    }

    func actor(at index: Int) -> Actor {
        .init(seed: seed, id: first + UInt64(index), design: designs[index])
    }

    let seed: UInt64
    let first: UInt64
    let locked: Set<Trait>
    let template: CharacterDesign
    let designs: [CharacterDesign]
    let population: CharacterPopulation?
    let separation: CharacterPopulation.Separation?

    init(seed: UInt64, first: UInt64, count: Int, locked: Set<Trait>,
         base: CharacterDesign, model: CharacterLabAsset, population: CharacterPopulation? = nil) throws {
        let detailed = model.detailed
        guard first > 0, (1...32).contains(count), first <= UInt64.max - UInt64(count - 1)
        else { throw Failure.invalidRange }
        guard population == nil ? !base.extended : detailed else { throw Failure.invalidPopulation }
        let supported = Self.supported(detailed: detailed, extended: population != nil)
        guard locked.isStrictSubset(of: supported) else { throw Failure.invalidLocks }
        let varying = supported.subtracting(locked)
        // Keep artist-sculpted points, including deliberate asymmetry. A
        // zero-valued lock is meaningful even if absent from the V1 project.
        var template = base
        for trait in varying { template[trait.key] = 0 }
        var designs = [CharacterDesign]()
        var seen = Set<[String: Int]>()
        let faces = try population?.faces(seed: seed, first: first, count: count)
        for index in 0..<count {
            let id = first + UInt64(index)
            guard let style = Self.style(seed: seed, actorID: id) else { throw Failure.cannotFit }
            var next = template
            if let population, let faces {
                let person = try population.design(seed: seed, id: id, face: faces[index], style: style)
                for trait in varying { next[trait.key] = person[trait.key] }
            } else {
                var face = CharacterDesign()
                guard face.varyFace(seed: seed, actorID: id) else { throw Failure.cannotFit }
                for trait in varying {
                    next[trait.key] = style[trait.key] ?? Self.fitted(trait, face[trait.key])
                }
            }
            // A narrowly constrained selection can collide. Never silently
            // change a stable ID or rewrite a pinned trait to force a result.
            guard seen.insert(next.values).inserted else { throw Failure.duplicate }
            designs.append(next)
        }
        self.seed = seed
        self.first = first
        self.locked = locked
        self.template = template
        self.designs = designs
        separation = try population?.check(designs, model: model)
        self.population = population
    }
}
