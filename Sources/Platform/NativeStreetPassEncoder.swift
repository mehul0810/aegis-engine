import AegisCore
import AegisMetal
import Metal

/// The native lab supports direct SDR or a linear HDR scene resolved to the same SDR drawable.
public enum NativeStreetColorPath: Equatable, Sendable {
    case directSDR
    case linearHDRToSDR
    case pbrNeutral(exposure: ToneMapPass.Exposure)

    var sceneFormat: MTLPixelFormat {
        resolveStyle == nil ? ToneMapPass.outputFormat : ToneMapPass.sceneFormat
    }

    var resolveStyle: ToneMapPass.Style? {
        switch self {
        case .directSDR: nil
        case .linearHDRToSDR: .reference
        case let .pbrNeutral(exposure): .pbrNeutral(exposure: exposure)
        }
    }
}

/// Owned by one driver and accessed on its executor. Only prepare a slot while its
/// submission ticket is reserved. The ticket is released after Metal completes.
final class NativeStreetPassEncoder {
    enum Outcome: Equatable {
        case rejected, scene, workOnly
    }
    static let maximumBytesPerSlot = 64 * 1024 * 1024
    private let schedule: [StreetFramePass]
    private let resolve: ToneMapPass?
    private let device: any MTLDevice
    private var radiance: [(any MTLTexture)?]

    init(path: NativeStreetColorPath, device: any MTLDevice) throws {
        self.device = device
        let hdr = path.resolveStyle != nil
        schedule = try StreetFramePass.plan(hdr: hdr, readback: false).orderedPasses
        resolve = try path.resolveStyle.map { try ToneMapPass(device: device, style: $0) }
        radiance = hdr ? Array(repeating: nil, count: NativeFrameSubmissions.capacity) : []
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

    func encode(renderer: StreetRenderer, input: NativeStreetFrameInput, frame: NativeStreetFrameAttachments,
                slot: Int, command: any MTLCommandBuffer, elapsed: Float?) -> Outcome {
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
                case let .gameplay(scene):
                    guard renderer.encode(scene: scene, aspect: frame.aspect, pass: scenePass, command: command,
                                          elapsed: elapsed) else { return .rejected }
                case let .explicit(snapshot):
                    guard renderer.encode(snapshot: snapshot, aspect: frame.aspect, pass: scenePass, command: command)
                    else { return .rejected }
                case let .skinned(snapshot, pose):
                    guard let result = try? renderer.encodeSkinned(snapshot: snapshot, pose: pose, slot: slot,
                                                                   aspect: frame.aspect, pass: scenePass, command: command)
                    else { return .rejected }
                    if result == .deformationOnly { return .workOnly }
                    acquiredSkin = true
                }
            case .toneMap:
                guard let resolve, let source, resolve.encode(source: source, output: frame.output, command: command)
                else {
                    return acquiredSkin ? .workOnly : .rejected
                }
            case .readback:
                return acquiredSkin ? .workOnly : .rejected
            }
        }
        return .scene
    }
}
