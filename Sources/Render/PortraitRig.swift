import AegisCore
import Metal
import simd

/// Optional data for the source-backed multipart renderer. One head shares
/// one detail chart across its mesh partitions. Coordinates are in neutral
/// bind space. No identity, mesh names or layout are inferred from a pack.
public struct PortraitRig: Sendable {
    public enum Region: Sendable {
        case face, globe, iris, browAndLashes, upperTeeth, lowerTeeth, tongue, lidMargin, eyelashes
        case hair, exposedSkin, garment

        var shape: PortraitAnatomy.Region? {
            switch self {
            case .face: .face
            case .globe: .globe
            case .iris: .iris
            case .browAndLashes: .browAndLashes
            case .upperTeeth: .upperTeeth
            case .lowerTeeth: .lowerTeeth
            case .tongue: .tongue
            case .lidMargin: .lidMargin
            case .eyelashes: .eyelashes
            default: nil
            }
        }

        func accepts(_ material: SceneSnapshotRenderer.PortraitMaterial?) -> Bool {
            switch (self, material) {
            case (.face, .complexion), (.exposedSkin, .complexion), (.lidMargin, .complexion),
                 (.globe, .eye), (.iris, .eye), (.browAndLashes, .fiber), (.hair, .fiber), (.eyelashes, .fiber),
                 (.upperTeeth, .complexion), (.lowerTeeth, .complexion), (.tongue, .complexion),
                 (.garment, .fiber): true
            default: false
            }
        }

        var shaderID: Float {
            switch self {
            case .face: 1
            case .globe, .iris: 2
            case .browAndLashes, .eyelashes: 3
            case .hair: 4
            case .exposedSkin: 5
            case .upperTeeth: 6
            case .lowerTeeth: 10
            case .tongue: 7
            case .garment: 8
            case .lidMargin: 9
            }
        }
    }

    /// Set the separation between the corneal apex and the iris plane on
    /// both eyes. Supply 45–65% of the fitted iris radius, in metres.
    /// A nil depth restores the original refraction and opaque lighting.
    public func fittingIris(apexDepthMetres: Float?) -> Self? {
        if let depth = apexDepthMetres {
            let radius = anatomy.irisRadius
            guard (0.45*radius...0.65*radius).contains(depth),
                  regions.values.contains(.globe) || regions.values.contains(.iris)
            else { return nil }
        }
        var result = self
        result.irisDepth = apexDepthMetres ?? 0
        return result
    }

    /// A matte woven textile in the part's unposed coordinates. The pitch
    /// is in metres. Relief controls only the resolved yarn. Sheen sets
    /// the strength of dry fibres and darkening applies at full saturation.
    public struct WovenFabric: Sendable, Equatable {
        public let threadSpacingMetres, relief, sheen, wetDarkening: Float

        public init?(threadSpacingMetres: Float, relief: Float, sheen: Float, wetDarkening: Float) {
            guard (0.00025...0.003).contains(threadSpacingMetres),
                  (0...1).contains(relief), (0...1).contains(sheen),
                  (0...0.65).contains(wetDarkening) else { return nil }
            self.threadSpacingMetres = threadSpacingMetres
            self.relief = relief
            self.sheen = sheen
            self.wetDarkening = wetDarkening
        }
    }

    /// Replace the set of woven garment parts on a copy. An empty table
    /// restores the original finish. The skin and material UVs never change.
    public func fittingFabrics(_ fabrics: [SceneRenderIdentifier: WovenFabric]) -> Self? {
        guard fabrics.count <= regions.count,
              fabrics.keys.allSatisfy({ regions[$0] == .garment }) else { return nil }
        var result = self
        result.fabrics = fabrics
        return result
    }

    /// Straight sRGB pigment, plus linear tangent-space normal XYZ and
    /// perceptual roughness in alpha. The normal map uses increasing UV axes.
    public struct FaceAtlas: Sendable {
        public let edge: Int
        public let pigment: [UInt8]
        public let normalRoughness: SceneMesh.LinearTexture

        /// One measured thickness per detail texel, in tenths of a millimetre.
        /// Zero denotes missing or opaque tissue. Omit the field for no transmission.
        public let thicknessTenthsMM: [UInt8]?

        public init?(edge: Int, pigment: [UInt8], normalRoughness: SceneMesh.LinearTexture,
                     thicknessTenthsMM: [UInt8]? = nil) {
            guard (1...2048).contains(edge), edge.nonzeroBitCount == 1,
                  pigment.count == edge * edge * 4,
                  thicknessTenthsMM.map({ $0.count == normalRoughness.rgba.count / 4 }) ?? true
            else { return nil }
            self.edge = edge
            self.pigment = pigment
            self.normalRoughness = normalRoughness
            self.thicknessTenthsMM = thicknessTenthsMM
        }

        /// Only XY is used for the normal perturbation. Store linear red
        /// transmittance in the spare channel so mip filtering averages
        /// transmitted energy. The original detail texture remains immutable.
        var packedDetail: [UInt8] {
            var data = normalRoughness.rgba
            if let thickness = thicknessTenthsMM {
                let table = (0...255).map { i in
                    i == 0 ? UInt8(0) : UInt8((255 * expf(-Float(i) / 24)).rounded())
                }
                for (i, sample) in thickness.enumerated() { data[4*i+2] = table[Int(sample)] }
            }
            return data
        }

        public var mipByteCount: Int {
            PortraitRig.mipBytes(edge, edge) + PortraitRig.mipBytes(normalRoughness.width, normalRoughness.height)
        }
    }

    /// Linear depth masks in the skin's UV chart, packed in RGBA order.
    /// Each channel is keyed by an authored wrinkle target ID. Unused
    /// trailing channels receive zero weight, including alpha.
    public struct FaceCreases: Sendable {
        public let masks: SceneMesh.LinearTexture
        public let targetIDs: [UInt32]

        public init?(masks: SceneMesh.LinearTexture, targetIDs: [UInt32]) {
            guard (1...4).contains(targetIDs.count), Set(targetIDs).count == targetIDs.count else { return nil }
            self.masks = masks
            self.targetIDs = targetIDs
        }

        public var mipByteCount: Int { PortraitRig.mipBytes(masks.width, masks.height) }
    }

    private static func mipBytes(_ w: Int, _ h: Int) -> Int {
        w * h * 4 + (w == 1 && h == 1 ? 0 : mipBytes(max(1, w/2), max(1, h/2)))
    }

    public let anatomy: PortraitAnatomy
    public let regions: [SceneRenderIdentifier: Region]
    public let atlas: FaceAtlas?
    public let hairline: HairlineGuide?
    public let trianglePolicy: SceneMesh.TrianglePolicy
    /// One mode across all partitions, including attachments and seam copies.
    public let deformation: StreetMeshSkin.Deformation
    public let correctives: [SceneRenderIdentifier: PoseCorrectives]
    public let creases: FaceCreases?
    var skinVisibility = [SceneRenderIdentifier: PortraitSkinVisibility]()
    var groom = [SceneRenderIdentifier: PortraitGroom]()
    var rootTransmission: SIMD3<Float>?
    fileprivate var irisDepth: Float = 0
    fileprivate var fabrics = [SceneRenderIdentifier: WovenFabric]()

    public init?(anatomy: PortraitAnatomy, regions: [SceneRenderIdentifier: Region],
                 atlas: FaceAtlas? = nil, hairline: HairlineGuide? = nil,
                 trianglePolicy: SceneMesh.TrianglePolicy = .standard,
                 deformation: StreetMeshSkin.Deformation = .linear) {
        self.init(anatomy: anatomy, regions: regions, atlas: atlas, hairline: hairline,
                  trianglePolicy: trianglePolicy, deformation: deformation, correctives: [:])
    }

    /// Corrections are authored against the final partition, after any
    /// seam or topology edits. All partitions share a single actor budget.
    public init?(anatomy: PortraitAnatomy, regions: [SceneRenderIdentifier: Region],
                 atlas: FaceAtlas? = nil, hairline: HairlineGuide? = nil,
                 trianglePolicy: SceneMesh.TrianglePolicy = .standard,
                 deformation: StreetMeshSkin.Deformation = .linear,
                 correctives: [SceneRenderIdentifier: PoseCorrectives], creases: FaceCreases? = nil) {
        guard (1...24).contains(regions.count), atlas == nil || regions.values.contains(.face),
              correctives.count <= regions.count else { return nil }
        var remainingTargets = 32, remainingDeltas = 32_768
        var channels = Set<UInt32>()
        for (id, program) in correctives {
            let wrinkles = program.creaseIDs
            guard let region = regions[id], region == .face || region == .exposedSkin || region == .garment,
                  region == .face || wrinkles.isEmpty,
                  program.peakDisplacement <= Double(Float(0.025)),
                  program.targetCount <= remainingTargets, program.deltaCount <= remainingDeltas
            else { return nil }
            remainingTargets -= program.targetCount
            remainingDeltas -= program.deltaCount
            channels.formUnion(wrinkles)
        }
        guard channels == Set(creases?.targetIDs ?? []) else { return nil }
        self.correctives = correctives
        self.creases = creases
        self.anatomy = anatomy
        self.regions = regions
        self.atlas = atlas
        self.hairline = hairline
        self.trianglePolicy = trianglePolicy
        self.deformation = deformation
    }
}

extension PortraitRig {
    func rootDistance(_ id: SceneRenderIdentifier, _ vertex: SceneMesh.Vertex) -> Float {
        guard let zone = regions[id], zone == .face || zone == .hair else { return 0 }
        guard let sample = hairline?.sample(at: vertex.position) else { return zone == .face ? -0.024 : 0.024 }
        let fitted = zone == .face ? rootTransmission != nil : groom[id] != nil
        guard fitted else { return sample.distance }
        // Fade toward the unshaded side both at the ends of the guide
        // and before its 20 mm cutoff. The bed needs unsigned distance:
        // crossing zero during interpolation would paint a second root.
        let t = min(1, sample.endInset / 0.014, max(0, (0.020-sample.radius) / 0.006))
        let density = t*t*(3-2*t)
        if zone == .hair { return 0.016 + (sample.radius - 0.016)*density }
        return -0.016 + (min(0.003,sample.distance) + 0.016)*density
    }
}

/// Stored by the serial renderer. The immutable mesh buffer also supplies
/// bind coordinates to Metal, so pores and expression masks survive skinning.
final class PortraitPlayer {
    typealias ID = SceneRenderIdentifier
    let anatomy: PortraitAnatomy
    let regions: [ID: PortraitRig.Region]
    let policy: SceneMesh.TrianglePolicy
    let bind: [ID: [SceneMesh.Vertex]]
    let pigment, detail, creases: (any MTLTexture)?
    let correctives: [ID: PoseCorrectives]
    let creaseIDs: [UInt32]
    var creaseWeights = [ID: SIMD4<Float>]()
    var skeletonPose: Skeleton.Pose?
    private let reference: SkinBinding
    private let deformation: StreetMeshSkin.Deformation
    private let transmits: Bool
    private let roots: SIMD4<Float>
    private let irisDepth: Float
    private let fabrics: [ID: PortraitRig.WovenFabric]
    var pose = PortraitExpression.neutral
    var condition = CharacterSurfaceState()
    var adjusted = Set<ID>()

    init(rig: PortraitRig, parts: [(ID, SkinBinding)], correctives: [ID: PoseCorrectives],
         pigment: (any MTLTexture)?, detail: (any MTLTexture)?, creases: (any MTLTexture)?) {
        reference = parts[0].1
        deformation = rig.deformation
        self.correctives = correctives
        self.creases = creases
        creaseIDs = rig.creases?.targetIDs ?? []
        roots = rig.rootTransmission.map { SIMD4($0,1) } ?? .zero
        irisDepth = rig.irisDepth
        fabrics = rig.fabrics
        anatomy = rig.anatomy
        regions = rig.regions
        policy = rig.trianglePolicy
        transmits = rig.atlas?.thicknessTenthsMM != nil
        self.pigment = pigment
        self.detail = detail
        var vertices = [ID: [SceneMesh.Vertex]]()
        for (id, part) in parts where rig.regions[id] != nil { vertices[id] = part.mesh.vertices }
        bind = vertices
    }

    func palette(for pose: Skeleton.Pose) throws -> [simd_float4x4] {
        guard let palette = deformation.palette(skin: reference, pose: pose)
        else { throw SceneSnapshotRendererError.invalidPose }
        return palette
    }

    struct Uniforms {
        var left = SIMD4<Float>.zero
        var right = SIMD4<Float>.zero
        var mouth = SIMD4<Float>.zero
        var aperture = SIMD4<Float>.zero
        var expression = SIMD4<Float>.zero
        var eyes = SIMD4<Float>.zero
        var response = SIMD4<Float>.zero
        var surface = SIMD4<Float>.zero
        var margins = SIMD4<Float>.zero
        var negativeRotation = SIMD4<Float>.zero
        var positiveRotation = SIMD4<Float>.zero
        var creases = SIMD4<Float>.zero
        var roots = SIMD4<Float>.zero
        var textile = SIMD4<Float>.zero
        var chartOrigin = SIMD4<Float>.zero
        var proportions = SIMD4<Float>.zero
        var detail = SIMD4<Float>.zero
        var optics = SIMD4<Float>.zero
        var groom = SIMD4<Float>.zero
        var chart: UInt32 = 0
        var browDensity: Float = 0
        var eyeFinish: Float = 0
    }

    func uniforms(_ id: ID) -> Uniforms {
        guard let zone = regions[id] else { return .init() }
        let textile = fabrics[id].map {
            SIMD4($0.threadSpacingMetres * 1000, $0.relief, $0.sheen, $0.wetDarkening)
        } ?? .zero
        let a = anatomy, s = pose.sample
        let low = a.lidMargins(positive: false, across: 0, pose: pose)!
        let high = a.lidMargins(positive: true, across: 0, pose: pose)!
        return .init(left: SIMD4(a.negativeEye, a.globeRadius),
                     right: SIMD4(a.positiveEye, a.irisRadius),
                     mouth: SIMD4(a.mouth, a.mouthHalfWidth),
                     aperture: [a.lidHalfWidth, a.upperOpening, a.lowerOpening, zone.shaderID],
                     expression: [s.brow, s.smile, pose.jawOpening, s.round],
                     eyes: [pose.closure(positive: false), pose.closure(positive: true), pose.pupil, irisDepth],
                     response: [pose.asymmetry, pose.squint, pose.lipPress, pigment == nil ? 0 : (transmits ? 2 : 1)],
                     surface: [condition.rain, condition.sweat, condition.soil, condition.fabric],
                     margins: [low.x,low.y,high.x,high.y],
                     negativeRotation: anatomy.eyeRotation(positive: false, pose: pose).vector,
                     positiveRotation: anatomy.eyeRotation(positive: true, pose: pose).vector,
                     creases: creaseWeights[id] ?? .zero, roots: roots, textile: textile)
    }
}
