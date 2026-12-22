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

    package static let packedActorLimit = 63
    package static let packedStaticFaceLimit = 8191

    package struct Frame {
        package let hasPreviousFrame: Bool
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
    private var latestIsUsable = false
    private var pending: [any MTLCommandBuffer] = []
    private let framesInFlight: Int
    let sampledSurface: [any MTLTexture]

    /// Check before choosing jitter. A false result must also discard the
    /// receipt so completion during encoding cannot pair a reset frame.
    package func canReuse(_ previous: Frame?) -> Bool {
        guard let latest else { return false }
        return latestIsUsable && latest.command.status == .completed && previous?.ticket === latest.ticket
    }

    /// Only the latest completed receipt can supply history. A queued predecessor
    /// reserves its slot and causes the new command to use current-only output.
    func prepare(previous: Frame?, command: any MTLCommandBuffer) -> (previous: Frame?, slot: Int)? {
        pending.removeAll { $0.status == .completed || $0.status == .error }
        guard pending.count < framesInFlight, pending.allSatisfy({ pendingCommand in
            pendingCommand.commandQueue === command.commandQueue &&
                pendingCommand.status != .notEnqueued && pendingCommand.status != .enqueued
        }) else { return nil }
        guard let latest else { return (nil, 0) }
        let usable = canReuse(previous)
        latestIsUsable = false
        return (usable ? previous : nil, 1 - latest.slot)
    }

    func submitted(_ frame: Frame, slot: Int, command: any MTLCommandBuffer) {
        pending.append(command)
        latest = Submission(ticket: frame.ticket, slot: slot, command: command)
        latestIsUsable = true
    }
    package var hasPendingCommands: Bool {
        pending.contains { $0.status != .completed && $0.status != .error }
    }

    /// Release the reservation of a command the host elected not to submit.
    package func abandonUnsubmitted(_ command: any MTLCommandBuffer) {
        guard command.status == .notEnqueued, latest?.command === command else { return }
        pending.removeAll { $0 === command }
        latest = nil
        latestIsUsable = false
    }

    let pipeline: any MTLRenderPipelineState
    let staticPipeline: (any MTLRenderPipelineState)?
    let validatesStaticHistory: Bool
    let encoding: SurfaceEncoding
    let staticHistorySampling: StreetStaticHistorySampling
    let coverage: any MTLTexture
    let coveragePipeline: any MTLRenderPipelineState
    let tangentCoveragePipeline: any MTLRenderPipelineState
    let depthState: any MTLDepthStencilState
    package let texture: any MTLTexture

    /// Reuses scene depth. Encode and commit on one owner in order. In the two-frame
    /// mode, capture this shared output inside its command before later commands reuse it.
    package init(device: any MTLDevice, width: Int, height: Int, encoding: SurfaceEncoding = .packed,
                 includeStaticProjections: Bool = false, validateStaticHistory: Bool = false,
                 staticHistorySampling: StreetStaticHistorySampling = .strictNearest, framesInFlight: Int = 1) throws {
        guard (1...2).contains(framesInFlight),
              !validateStaticHistory || includeStaticProjections,
              validateStaticHistory || staticHistorySampling == .strictNearest else {
            throw StreetMotionDiagnosticError.invalidConfiguration
        }
        self.framesInFlight = framesInFlight
        self.encoding = encoding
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
        descriptor.hazardTrackingMode = .tracked
        descriptor.usage = [.renderTarget, .shaderRead]
        let coverageDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float,
                                                                          width: width, height: height, mipmapped: false)
        coverageDescriptor.storageMode = .private
        coverageDescriptor.hazardTrackingMode = .tracked
        coverageDescriptor.usage = [.renderTarget, .shaderRead]
        let sampledFormat: MTLPixelFormat = encoding == .packed ? .r32Uint : .rg32Uint
        let sampledDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: sampledFormat,
                                                                         width: width, height: height, mipmapped: false)
        sampledDescriptor.storageMode = .private
        sampledDescriptor.hazardTrackingMode = .tracked
        sampledDescriptor.usage = [.renderTarget, .shaderRead]
        let compare = MTLDepthStencilDescriptor()
        compare.depthCompareFunction = .equal
        compare.isDepthWriteEnabled = false
        guard let url = try MetalShaderResources.require().url(forResource: "StreetMotion", withExtension: "metal", subdirectory: "Geometry"),
              let geometryURL = try MetalShaderResources.require().url(forResource: "Street", withExtension: "metal", subdirectory: "Geometry"),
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
            pipelineDescriptor.fragmentFunction = validateStaticHistory
                ? try library.makeFunction(name: fragment, constantValues: constants)
                : library.makeFunction(name: fragment)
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
