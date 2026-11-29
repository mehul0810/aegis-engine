import AegisCore
import Foundation
import Metal
import simd

public enum RenderError: Error, LocalizedError {
    case unavailable, resources, badCommand(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable: "Metal is unavailable on this Mac."
        case .resources: "Could not allocate Metal resources or load the bundled shader."
        case let .badCommand(reason): "Metal command failed: \(reason)"
        }
    }
}

private struct Vertex {
    let point: SIMD4<Float>
    let normal: SIMD4<Float>
    let texcoord: SIMD4<Float>
}

// The opaque legacy path ignores color alpha. It carries a bounded surface tag
// for the opt-in instanced material pipeline without growing each instance.
private enum InstancedSurface: Int { case legacy = 1, road = 2, structures = 3, vehicleBody = 4 }

private struct Instance {
    var originHeading: SIMD4<Float>
    var scaleMaterial: SIMD4<Float>
    var color: SIMD4<Float>

    init(_ pos: SIMD3<Float>, _ scale: SIMD3<Float>, _ rgb: SIMD3<Float>,
         material: Float = 0, heading: Float = 0, surface: InstancedSurface = .legacy) {
        originHeading = SIMD4(pos, heading)
        scaleMaterial = SIMD4(scale, material)
        color = SIMD4(rgb, Float(surface.rawValue))
    }

    var visibilityBounds: StreetVisibilityBounds {
        let half = simd_abs(SIMD3(scaleMaterial.x, scaleMaterial.y, scaleMaterial.z)) * 0.5
        let cs = abs(cos(originHeading.w)), sn = abs(sin(originHeading.w))
        return StreetVisibilityBounds(center: SIMD3(originHeading.x, originHeading.y, originHeading.z),
                                      halfExtent: [cs * half.x + sn * half.z, half.y,
                                                   sn * half.x + cs * half.z])
    }
}

private struct Camera {
    let viewProjection: simd_float4x4
    let eye: SIMD4<Float>
    let lightPositionRange: SIMD4<Float>
    let lightColorIntensity: SIMD4<Float>
    let lightRegion: SIMD4<Float>
}

private struct ShadowUniform {
    var viewProjection: simd_float4x4
    var parameters: SIMD4<Float>
}

private struct EnvironmentUniform {
    var upper: SIMD4<Float>
    var lower: SIMD4<Float>
}

/// Counts only the static street instances in the camera pass, after a successful encode.
public struct StreetVisibilityStatistics: Equatable, Sendable {
    public let total: Int
    public let submitted: Int
    public let drawCalls: Int
    public let frustumUsable: Bool
    public var culled: Int { total - submitted }
}

/// Owns immutable GPU resources. Use one instance from a single render thread.
public final class StreetRenderer {
    public let device: any MTLDevice
    public let queue: any MTLCommandQueue
    public static let depthFormat: MTLPixelFormat = .depth32Float
    public static let sky = MTLClearColor(red: 0.53, green: 0.65, blue: 0.68, alpha: 1)
    private let pipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState
    private let mesh: any MTLBuffer
    private let street: any MTLBuffer
    private let instanceCount: Int
    private let staticBounds: [StreetVisibilityBounds]?
    private let motionDiagnosticsEnabled: Bool
    private var cameraEpoch: UInt64 = 0
    private weak var activeMotionDiagnostic: StreetMotionDiagnostic?
    private struct DecorationMaterial {
        let tint: SIMD3<Float>
        let texture: (any MTLTexture)?
        let metallicRoughnessMap: (any MTLTexture)?
        let normalMap: (any MTLTexture)?
        let materialPipeline: (any MTLRenderPipelineState)?
        let metallicRoughness: SIMD2<Float>?
        let mapped: Bool
        let hasNormalMap: Bool
        let normalDirections: [SIMD4<Float>]?
    }
    private struct DecorationDraw {
        let indexRange: Range<Int>
        let material: SceneMesh.MaterialHandle
    }
    private struct Decoration {
        let vertices: any MTLBuffer
        let indices: any MTLBuffer
        let indexCount: Int
        let tangents: (any MTLBuffer)?
        let materials: [SceneMesh.MaterialHandle: DecorationMaterial]
        let draws: [Decora