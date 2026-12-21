import AegisCore
import AegisMetal
import Metal

/// The native lab supports direct SDR or a linear HDR scene resolved to the same SDR drawable.
public enum NativeStreetColorPath: Equatable, Sendable {
    case directSDR
    case linearHDRToSDR
    case pbrNeutral(exposure: ToneMapPass.Exposure)
    case meteredPBRNeutral(ExposureAdaptation)

    var sceneFormat: MTLPixelFormat {
        resolveStyle == nil ? ToneMapPass.outputFormat : ToneMapPass.sceneFormat
    }

    var resolveStyle: ToneMapPass.Style? {
        switch self {
        case .directSDR: nil
        case .linearHDRToSDR: .reference
        case let .pbrNeutral(exposure): .pbrNeutral(exposure: exposure)
        case let .meteredPBRNeutral(settings):
            ToneMapPass.Exposure(stops: settings.stops).map { .pbrNeutral(exposure: $0) }
        }
    }
}

/// Owned by one driver and accessed on its executor. Only prepare a slot while its
/// submission ticket is reserved. The ticket is released after Metal completes.
package final class NativeStreetPassEncoder {
    package enum Outcome: Equatable {
        case rejected, scene, workOnly
    }
    static let maximumBytesPerSlot = 64 * 1024 * 1024
    private let schedule: [StreetFramePass]
    private let resolve: ToneMapPass?
    private let adaptiveExposure: NativeAdaptiveExposure?
    private let enablesTemporalReference: Bool
    private var temporalReference: NativeTemporalReference?
    private(set) var usesTemporalReference = false
    package private(set) var usedTemporalPreviousFrame = false
    package var temporalLogicalBytes: Int? { temporalReference?.logicalBytes }
    package var temporalContribution: (any MTLTexture)? { temporalReference?.contribution }
    private let device: any MTLDevice
    private var radiance: [(any MTLTexture)?]
    package private(set) var lastAppliedExposureStops: Float?

    package init(path: NativeStreetColorPath, device: any MTLDevice, queue: (any MTLCommandQueue)? = nil,
                 enableTemporalReference: Bool = false) throws {
        guard !enableTemporalReference || path == .linearHDRToSDR else { throw RenderError.resources }
        enablesTemporalReference = enableTemporalReference
        self.device = device
        let hdr = path.resolveStyle != nil
        schedule = try StreetFramePass.plan(hdr: hdr, readback: false).orderedPasses
        resolve = try path.resolveStyle.map { try ToneMapPass(device: device, style: $0) }
        radiance = hdr ? Array(repeating: nil, count: NativeFrameSubmissions.capacity) : []
        if case let .meteredPBRNeutral(settings) = path {
            guard let queue, queue.device === device, resolve != nil else { throw RenderError.resources }
            adaptiveExposure = try NativeAdaptiveExposure(queue: queue, adaptation: settings)
        } else {
            adaptiveExposure = nil
        }
    }

    package func resetExposure() { adaptiveExposure?.reset() }

    package func resetTemporalHistory() {
        temporalReference?.reset()
        usedTemporalPreviousFrame = false
    }

    package func abandonUnsubmitted(_ command: any MTLCommandBuffer) {
        adaptiveExposure?.abandon(command)
        temporalReference?.abandon(command)
        usedTemporalPreviousFrame = false
    }


    static func supportsRadiance(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        let pixels = width.multipliedReportingOverflow(by: height)
        return !pixels.overflow && pixels.partialValue <= maximumBytesPerSlot / 8
    }

    func sceneTexture(slot: Int, width: Int, height: Int) -> (any MTLTexture)? {
        guard radiance.indices.contains(slot), Self.supportsRadiance(width: width, height: height) else { return nil }
        if let texture = radiance[slot], texture.width == width, texture.height == height { return texture }

        // The driver can reuse this slot only after the previous command completes.
        // Release the old size before allocating its replacement.
        radiance[slot] = nil
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let texture = device.makeTexture(descriptor: descriptor)
        radiance[slot] = texture
        return texture
    }

    package func encode(renderer: StreetRenderer, input: NativeStreetFrameInput, frame: NativeStreetFrameAttachments,
                slot: Int, command: any MTLCommandBuffer, elapsed: Float?) -> Outcome {
        usesTemporalReference = false
        usedTemporalPreviousFrame = false
        // A bypassed or rejected frame breaks continuity, including a failed
        // final resolve after the motion receipt has already advanced.
        defer {
            if !usesTemporalReference { resetTemporalHistory() }
        }
        if enablesTemporalReference, case let .explicit(snapshot, _) = input, let resolve {
            let width = frame.output.width, height = frame.output.height
            let encoding: RegisteredMeshMotionDiagnostic.SurfaceEncoding = renderer.supportsPackedStaticHistory ? .packed : .unpackedReference
            if NativeTemporalReference.supports(width: width, height: height,
                                                 recommendedBytes: device.recommendedMaxWorkingSetSize,
                                                 encoding: encoding),
               frame.pass.depthAttachment.texture?.storageMode != .memoryless {
                if temporalReference?.width != width || temporalReference?.height != height || temporalReference?.encoding != encoding {
                    // Retire the prior dimensions before allocating another set.
                    guard temporalReference?.hasPendingCommands != true else { return .rejected }
                    temporalReference = nil
                    temporalReference = try? NativeTemporalReference(device: device, width: width, height: height, encoding: encoding)
                }
                // Allocation failed before any encoding, so the ordinary scene
                // path is still safe. Never retry a partially encoded command.
                if let temporalReference {
                    guard let source = try? temporalReference.encode(renderer: renderer, snapshot: snapshot,
                                                                     pass: frame.pass, command: command),
                          resolve.encode(source: source, output: frame.output, command: command) else { return .rejected }
                    usesTemporalReference = true
                    usedTemporalPreviousFrame = temporalReference.usedPreviousFrame
                    return .scene
                }
            }
            if temporalReference?.hasPendingCommands != true { temporalReference = nil }
        }
        let scenePass: MTLRenderPassDescriptor
        let source: (any MTLTexture)?
        if resolve != nil {
            guard let texture = sceneTexture(slot: slot, width: frame.output.width, height: frame.output.height),
                  let copied = frame.pass.copy() as? MTLRenderPassDescriptor else { return .rejected }
            copied.colorAttachments[0].texture = texture
            scenePass = copied
            source = texture
        } else {
            scenePass = frame.pass
            source = nil
        }
        var acquiredSkin = false
        for pass in schedule {
            switch pass {
            case .scene:
                switch input {
                case let .gameplay(scene, .some(pose)):
                    guard let result = try? renderer.encodeSkinned(scene: scene, pose: pose, slot: slot,
                                                                   aspect: frame.aspect, pass: scenePass,
                                                                   command: command, elapsed: elapsed)
                    else { return .rejected }
                    if result == .deformationOnly { return .workOnly }
                    acquiredSkin = true
                case let .gameplay(scene, nil):
                    guard renderer.encode(scene: scene, aspect: frame.aspect, pass: scenePass, command: command,
                                          elapsed: elapsed) else { return .rejected }
                case let .explicit(snapshot, _):
                    guard renderer.encode(snapshot: snapshot, aspect: frame.aspect, pass: scenePass, command: command)
                    else { return .rejected }
                case let .skinned(snapshot, pose, _):
                    guard let result = try? renderer.encodeSkinned(snapshot: snapshot, pose: pose, slot: slot,
                                                                   aspect: frame.aspect, pass: scenePass, command: command)
                    else { return .rejected }
                    if result == .deformationOnly { return .workOnly }
                    acquiredSkin = true
                }
            case .toneMap:
                guard let resolve, let source else { return acquiredSkin ? .workOnly : .rejected }
                let exposure = adaptiveExposure?.exposure(width: source.width, height: source.height, elapsed: elapsed)
                guard resolve.encode(source: source, output: frame.output, command: command, exposureOverride: exposure)
                else { return acquiredSkin ? .workOnly : .rejected }
                lastAppliedExposureStops = exposure?.stops
                adaptiveExposure?.sample(source: source, command: command)
            case .readback:
                return acquiredSkin ? .workOnly : .rejected
            }
        }
        return .scene
    }
}
