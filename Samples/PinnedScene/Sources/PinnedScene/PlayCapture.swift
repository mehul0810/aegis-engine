import AegisCore
import AegisMetal
import Foundation
import Metal

/// A fixed-size readback for the sample's automated route.
final class PlayCapture {
    private static let size = 256
    private let renderer: StreetRenderer
    private let color: any MTLTexture
    private let depth: any MTLTexture
    private let readback: any MTLBuffer

    init(table: SceneMeshResourceTable, layout: StreetLayout) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw SceneError("Metal device unavailable") }
        let color = Self.target(device, format: .bgra8Unorm_srgb, usage: .renderTarget)
        let depth = Self.target(device, format: StreetRenderer.depthFormat, usage: .renderTarget)
        guard let color, let depth,
              let readback = device.makeBuffer(length: Self.size * Self.size * 4, options: .storageModeShared)
        else { throw SceneError("Could not allocate sample capture targets") }
        self.color = color
        self.depth = depth
        self.readback = readback
        renderer = try StreetRenderer(device: device, color: color.pixelFormat, layout: layout, meshTable: table)
    }

    private static func target(_ device: any MTLDevice, format: MTLPixelFormat,
                               usage: MTLTextureUsage) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size,
                                                                  height: size, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = usage
        return device.makeTexture(descriptor: descriptor)
    }

    func firstMeshCoverage(_ snapshot: BoxSceneSnapshot, reference: Data) throws -> Int {
        guard let placements = snapshot.meshPlacements, !placements.isEmpty else { return 0 }
        guard let control = BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target, boxes: snapshot.boxes,
                                             meshPlacements: Array(placements.dropFirst())) else {
            throw SceneError("Could not build the first mesh coverage control")
        }
        let withoutFirstMesh = try render(control)
        return stride(from: 0, to: reference.count, by: 4).reduce(into: 0) { count, index in
            let pixel = index..<(index + 4)
            if !reference[pixel].elementsEqual(withoutFirstMesh[pixel]) {
                count += 1
            }
        }
    }

    func render(_ snapshot: BoxSceneSnapshot) throws -> Data {
        guard let command = renderer.queue.makeCommandBuffer() else { throw SceneError("Could not make capture command") }
        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]
        attachment?.texture = color
        attachment?.loadAction = .clear
        attachment?.storeAction = .store
        attachment?.clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard renderer.encode(snapshot: snapshot, aspect: 1, pass: pass, command: command),
              let blit = command.makeBlitCommandEncoder() else { throw SceneError("Could not encode sample capture") }
        let rowBytes = Self.size * 4
        let bytes = rowBytes * Self.size
        blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: Self.size, height: Self.size, depth: 1),
                  to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                  destinationBytesPerImage: bytes)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw SceneError("Sample capture failed: \(command.status)") }
        return Data(bytes: readback.contents(), count: bytes)
    }
}
