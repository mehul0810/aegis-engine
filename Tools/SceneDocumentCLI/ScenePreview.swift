import AegisAssets
import AegisCore
import AegisMetal
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Synchronous readback is confined to the single-frame offline authoring tool.
enum ScenePreview {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ reason: String) { description = "Preview failed: " + reason }
    }

    static func png(_ document: SceneDocument, catalog: SceneMeshAssetCatalog,
                    viewID: UInt64, width: Int, height: Int) throws -> Data {
        guard let view = document.views.first(where: { $0.identifier.rawValue == viewID }) else {
            throw Failure("Unknown view ID. Use inspect to list views.")
        }
        let aspect = Float(width) / Float(height)
        guard abs(Double(view.projection.aspectRatio) * Double(height) - Double(width)) <= 0.5,
              abs(aspect - view.projection.aspectRatio) <= max(0.001, aspect * 0.001) else {
            throw Failure("Width and height must match the selected camera aspect ratio.")
        }
        guard let snapshot = document.makeSnapshot(frameIdentifier: 1) else {
            throw Failure("Cannot construct a static snapshot.")
        }
        // Bound work per instance, including repeats of the same mesh, before GPU setup.
        let counts = Dictionary(uniqueKeysWithValues: catalog.assets.map { ($0.identifier, $0.mesh.indices.count / 3) })
        var remaining = 2_000_000
        for instance in document.instances where instance.isVisible(in: view) {
            guard let count = counts[instance.meshIdentifier], count <= remaining else {
                throw Failure("View exceeds the two-million-triangle preview budget.")
            }
            remaining -= count
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw Failure("Metal device unavailable.") }
        let meshes = catalog.assets.map { SceneRenderMesh(identifier: $0.identifier, mesh: $0.mesh) }
        guard let budget = SceneSnapshotRendererBudget(maximumMeshes: max(1, meshes.count),
            maximumInstances: snapshot.instances.count, maximumResourceBytes: 128 * 1024 * 1024) else {
            throw Failure("Invalid renderer budget.")
        }
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                 meshes: meshes, budget: budget)
        let targetLimit = 128 * 1024 * 1024
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, allocationBudgetBytes: targetLimit,
            residencyBudget: SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: targetLimit))
        let stride = (width * 4 + 255) & ~255
        let bytes = stride * height
        guard let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw Failure("Cannot allocate the readback buffer.")
        }
        let frame = try renderer.beginFrame()
        let stats = try renderer.encode(snapshot: snapshot, viewIdentifier: view.identifier,
                                         renderTargets: targets, frame: frame)
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: stride, destinationBytesPerImage: bytes)
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw Failure("Metal did not complete the frame.") }
        let data = Data(bytes: buffer.contents(), count: bytes)
        let png = NSMutableData()
        let format = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        guard let source = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: stride, space: space, bitmapInfo: format, provider: source,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure("Cannot create the sRGB PNG.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure("PNG encoding failed.") }
        let summary = "Offscreen view=\(viewID) size=\(width)x\(height) submitted=\(stats.submittedInstances) draws=\(stats.drawCalls)\n"
        FileHandle.standardError.write(Data(summary.utf8))
        return png as Data
    }
}
