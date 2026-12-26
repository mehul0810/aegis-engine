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
            func count(_ w: Int, _ h: Int) -> Int {
                w * h * 4 + (w == 1 && h == 1 ? 0 : count(max(1, w/2), max(1, h/2)))
            }
            return count(edge, edge) + count(normalRoughness.width, normalRoughness.height)
        }
    }

    public let anatomy: PortraitAnatomy
    public let regions: [SceneRenderIdentifier: Region]
    public let atlas: FaceAtlas?
    public let hairline: HairlineGuide?
    public let trianglePolicy: SceneMesh.TrianglePolicy
    /// One mode across all partitions, including attachments and seam copies.
    public let deformation: StreetMeshSkin.Deformation

    public init?(anatomy: PortraitAnatomy, regions: [SceneRenderIdentifier: Region],
                 atlas: FaceAtlas? = nil, hairline: HairlineGuide? = nil,
                 trianglePolicy: SceneMesh.TrianglePolicy = .standard,
                 deformation: StreetMeshSkin.Deformation = .linear) {
        guard (1...24).contains(regions.count), atlas == nil || regions.values.contains(.face)
        else { return nil }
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
        return hairline?.distance(at: vertex.position) ?? (zone == .face ? -0.024 : 0.024)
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
    let pigment, detail: (any MTLTexture)?
    private let transmits: Bool
    var pose = PortraitExpression.neutral
    var condition = CharacterSurfaceState()
    var adjusted = Set<ID>()

    init(rig: PortraitRig, parts: [(ID, SkinBinding)], pigment: (any MTLTexture)?, detail: (any MTLTexture)?) {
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
    }

    func uniforms(_ id: ID) -> Uniforms {
        guard let zone = regions[id] else { return .init() }
        let a = anatomy, s = pose.sample
        let low = a.lidMargins(positive: false, across: 0, pose: pose)!
        let high = a.lidMargins(positive: true, across: 0, pose: pose)!
        return .init(left: SIMD4(a.negativeEye, a.globeRadius),
                     right: SIMD4(a.positiveEye, a.irisRadius),
                     mouth: SIMD4(a.mouth, a.mouthHalfWidth),
                     aperture: [a.lidHalfWidth, a.upperOpening, a.lowerOpening, zone.shaderID],
                     expression: [s.brow, s.smile, pose.jawOpening, s.round],
                     eyes: [pose.closure(positive: false), pose.closure(positive: true), pose.pupil, s.gaze.y],
                     response: [pose.asymmetry, pose.squint, pose.lipPress, pigment == nil ? 0 : (transmits ? 2 : 1)],
                     surface: [condition.rain, condition.sweat, condition.soil, condition.fabric],
                     margins: [low.x,low.y,high.x,high.y],
                     negativeRotation: anatomy.eyeRotation(positive: false, pose: pose).vector,
                     positiveRotation: anatomy.eyeRotation(positive: true, pose: pose).vector)
    }
}
