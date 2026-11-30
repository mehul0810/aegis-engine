import Foundation
import Metal
import simd

/// Offscreen projection diagnostic. R/G are previous minus current pixels in
/// top-left coordinates. B marks a previous projection; A marks sampled visibility.
package final class RegisteredMeshMotionDiagnostic {
    package enum SurfaceEncoding {
        case packed, unpackedReference

        package var logicalBytesPerPixel: Int {
            self == .packed ? 26 : 34
        }
    }

    package static let packedActorLimit = 127

    package struct Frame {
        let ticket: RegisteredMeshVersion
        let staticVersion: RegisteredMeshVersion
        let poses: BoxSceneSnapshot.RegisteredMeshFrame
        let viewProjection: simd_float4x4
    }

    private struct Submission {
        let ticket: RegisteredMeshVersion
        let slot: Int
        let command: any MTLCommandBuffer
    }

    private var latest: Submission?
    let sampledSurface: [any MTLTexture]

    /// A receipt is usable only while its completed output is the latest one.
    /// Keep even an uncommitted command reserved until its owner submits it.
    func prepare(previous: Frame?) -> (previous: Frame?, slot: Int)? {
        guard let latest else { return (nil, 0) }
        guard latest.command.status == .completed || latest.command.status == .error else { return nil }
        self.latest = nil
        let usable = latest.command.status == .completed && previous?.ticket === latest.ticket
        return (usable ? previous : nil, 1 - latest.slot)
    }

    func submitted(_ frame: Frame, slot: Int, command: any MTLCommandBuffer) {
        latest = Submission(ticket: frame.ticket, slot: slot, command: command)
    }
    let pipeline: any MTLRenderPipelineState
    let staticPipeline: (any MTLRenderPipelineState)?
    let validatesStaticHistory: Bool
    let staticHistorySampling: StreetStaticHistorySampling
    let coverage: any MTLTexture
    let coveragePipeline: any MTLRenderPipelineState
    let tangentCoveragePipeline: any MTLRenderPipelineState
    let depthState: any MTLDepthStencilState
    package let texture: any MTLTexture

    /// Reuses scene depth. Wait for the retaining command before reading or reusing the targets.
    package init(device: any MTLDevice, width: Int, height: Int, encoding: SurfaceEncoding = .packed,
                 includeStaticProjections: Bool = false, validateStaticHistory: Bool = false,
                 staticHistorySampling: StreetStaticHistorySampling = .strictNearest) throws {
        guard !validateStaticHistory || (includeStaticProjections && encoding == .unpackedReference),
              validateStaticHistory || staticHistorySampling == .strictNearest else {
            throw StreetMotionDiagnosticError.invalidConfiguration
        }
        validatesStaticHistory = validateStaticHistory
        self.staticHistorySampling = staticHistorySampling
        guard (1...4096).contains(width), (1...2160).contains(height),
              encoding == .unpackedReference || BoxSceneSnapshot.maximumMeshPlacements <= Self.packedActorLimit else {
            throw StreetMotionDiagnosticError.invalidSize
        }
        let byteBudget = (encoding == .packed ? 224 : 288) * 1024 * 1024
        guard width * height * encoding.logicalBytesPerPixel <= byteBudget else {
            throw StreetMotionDiagnosticError.invalidSize
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let coverageDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float,
                                                                          width: width, height: height, mipmapped: false)
        coverageDescriptor.storageMode = .private
        coverageDescriptor.usage = [.renderTarget, .shaderRead]
        let sampledFormat: MTLPixelFormat = encoding == .packed ? .r32Uint : .rg32Uint
        let sampledDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: sampledFormat,
                                                                         width: width, height: height, mipmapped: false)
        sampledDescriptor.storageMode = .private
        sampledDescriptor.usage = [.renderTarget, .shaderRead]
        let compare = MTLDepthStencilDescriptor()
        compare.depthCompareFunction = .equal
        compare.isDepthWriteEnabled = false
        guard let url = Bundle.module.url(forResource: "StreetMotion", withExtension: "metal", subdirectory: "Geometry"),
              let geometryURL = Bundle.module.url(forResource: "Street", withExtension: "metal", subdirectory: "Geometry"),
              let texture = device.makeTexture(descriptor: descriptor),
              let coverage = device.makeTexture(descriptor: coverageDescriptor),
              let sampled0 = device.makeTexture(descriptor: sampledDescriptor),
              let sampled1 = device.makeTexture(descriptor: sampledDescriptor),
              let state = device.makeDepthStencilState(descriptor: compare) else { throw RenderError.resources }
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = library.makeFunction(name: "street_registered_motion_vertex")
        let constants = MTLFunctionConstantValues()
        var packed = encoding == .packed
        constants.setConstantValue(&packed, type: .bool, index: 13)
        pipelineDescriptor.fragmentFunction = try library.makeFunction(name: "street_registered_motion", constantValues: constants)
        pipelineDescriptor.colorAttachments[0].pixelFormat = descriptor.pixelFormat
        pipelineDescriptor.colorAttachments[1].pixelFormat = sampledDescriptor.pixelFormat
        pipelineDescriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
        pipeline = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        if includeStaticProjections {
            let vertex: String
            let fragment: String
            if staticHistorySampling == .conservativeSubpixel {
                vertex = "street_history_subpixel_vertex"
                fragment = "street_combined_motion_static_subpixel"
            } else if validateStaticHistory {
                vertex = "street_history_vertex"
                fragment = "street_combined_motion_static_history"
            } else {
                vertex = "street_motion_vertex"
                fragment = "street_combined_motion_static"
            }
            pipelineDescriptor.vertexFunction = library.makeFunction(name: vertex)
            pipelineDescriptor.fragmentFunction = library.makeFunction(name: fragment)
            staticPipeline = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        } else {
            staticPipeline = nil
        }
        let geometryLibrary = try device.makeLibrary(source: String(contentsOf: geometryURL, encoding: .utf8), options: nil)
        let coveragePipelineDescriptor = MTLRenderPipelineDescriptor()
        coveragePipelineDescriptor.vertexFunction = geometryLibrary.makeFunction(name: "street_vertex")
        coveragePipelineDescriptor.fragmentFunction = library.makeFunction(name: "registered_mesh_coverage")
        coveragePipelineDescriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
        let attachment = coveragePipelineDescriptor.colorAttachments[0]!
        attachment.pixelFormat = .r16Float
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .one
        coveragePipeline = try device.makeRenderPipelineState(descriptor: coveragePipelineDescriptor)
        coveragePipelineDescriptor.vertexFunction = geometryLibrary.makeFunction(name: "street_vertex_tangent")
        tangentCoveragePipeline = try device.makeRenderPipelineState(descriptor: coveragePipelineDescriptor)
        sampledSurface = [sampled0, sampled1]
        self.coverage = coverage
        self.texture = texture
        depthState = state
    }
}
