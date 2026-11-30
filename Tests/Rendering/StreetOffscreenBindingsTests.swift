import AegisMetal
import Metal
import XCTest

final class StreetOffscreenBindingsTests: XCTestCase {
    func testBindingsValidateTextureRolesAndReadbackBeforeEncoding() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let size = 64
        func plan(hdr: Bool) throws -> OffscreenFramePlan {
            try XCTUnwrap(OffscreenFramePlan(width: size, height: size, maximumBufferBytes: device.maxBufferLength,
                                             budgetBytes: 1024 * 1024, hdr: hdr))
        }
        let sdr = try plan(hdr: false)
        let hdr = try plan(hdr: true)
        func make(_ format: MTLPixelFormat, width: Int = 64, usage: MTLTextureUsage = .renderTarget,
                  mipmapped: Bool = false) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                       height: size, mipmapped: mipmapped)
            descriptor.usage = usage
            descriptor.storageMode = .private
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        let output = try make(ToneMapPass.outputFormat, usage: [.renderTarget, .pixelFormatView])
        let depth = try make(StreetRenderer.depthFormat)
        let radiance = try make(ToneMapPass.sceneFormat, usage: [.renderTarget, .shaderRead])
        let readback = try XCTUnwrap(device.makeBuffer(length: sdr.readbackBytes, options: .storageModeShared))
        let short = try XCTUnwrap(device.makeBuffer(length: sdr.readbackBytes - 1, options: .storageModeShared))
        let privateBuffer = try XCTUnwrap(device.makeBuffer(length: sdr.readbackBytes, options: .storageModePrivate))

        typealias Bindings = StreetOffscreenBindings
        func rejects(_ error: Bindings.ValidationError, plan: OffscreenFramePlan? = nil,
                     output override: (any MTLTexture)? = nil, depth depthOverride: (any MTLTexture)? = nil,
                     radiance: (any MTLTexture)? = nil, readback overrideBuffer: (any MTLBuffer)? = nil) {
            XCTAssertThrowsError(try Bindings(plan: plan ?? sdr, device: device, output: override ?? output,
                                              depth: depthOverride ?? depth, radiance: radiance,
                                              readback: overrideBuffer ?? readback)) {
                XCTAssertEqual($0 as? Bindings.ValidationError, error)
            }
        }

        let normal = try Bindings(plan: sdr, device: device, output: output, depth: depth, radiance: nil, readback: readback)
        XCTAssertTrue(normal.makeScenePass().colorAttachments[0].texture === output)
        let resolved = try Bindings(plan: hdr, device: device, output: output, depth: depth, radiance: radiance, readback: readback)
        XCTAssertTrue(resolved.makeScenePass().colorAttachments[0].texture === radiance)
        rejects(.hdrBindingMismatch, plan: hdr)
        rejects(.hdrBindingMismatch, radiance: radiance)
        rejects(.invalidTexture(.output), output: depth)
        rejects(.invalidTexture(.depth), depth: output)
        rejects(.invalidTexture(.output), output: try make(ToneMapPass.outputFormat, width: size + 1))
        rejects(.invalidTexture(.output), output: try make(ToneMapPass.outputFormat, mipmapped: true))
        rejects(.invalidTexture(.output), output: try XCTUnwrap(output.makeTextureView(pixelFormat: ToneMapPass.outputFormat)))
        rejects(.invalidTexture(.hdrScene), plan: hdr, radiance: try make(ToneMapPass.sceneFormat))
        rejects(.invalidReadbackBuffer, readback: short)
        rejects(.invalidReadbackBuffer, readback: privateBuffer)
    }
}
