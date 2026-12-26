import AegisCore
import AegisMetal
import Metal
import MetalFX
import XCTest

final class AdaptiveResolutionGenerationRefusalTests: XCTestCase {
    func testGenericPartialReplacementAllocationRetainsPreviousSpatialGeneration() throws {
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            throw XCTSkip("MetalFX spatial device required")
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [-1,-1,0], normal: [0,0,1]),
            .init(position: [1,-1,0], normal: [0,0,1]),
            .init(position: [0,1,0], normal: [0,0,1])
        ], indices: [0,1,2], linearColor: [0.5,0.5,0.5]))
        let viewID = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        let meshID = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
            meshes: [SceneRenderMesh(identifier: meshID, mesh: mesh)])
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 32 << 20, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 32 << 20, maximumTotalLogicalBytes: 32 << 20, maximumLiveLeaseCount: 8)))
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: 1,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        let view = try XCTUnwrap(SceneRenderView(identifier: viewID, previousCameraPose: camera,
            currentCameraPose: camera, projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 10))
        let pose = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(origin.offset(by: [0,0,-4])),
            orientation: .identity))
        let instanceID = try XCTUnwrap(SceneRenderIdentifier(rawValue: 3))
        let instance = SceneRenderInstance(identifier: instanceID, entityIdentifier: instanceID,
            meshIdentifier: meshID, previousPose: pose, currentPose: pose)
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0,
            views: [view], instances: [instance],
            budget: XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 1 << 20))))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.outputFormat,
            width: 256, height: 256, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        let output = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let resolution = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
            budgetMilliseconds: 0.000001, maximumFramesInFlight: 1)
        func draw() throws -> AdaptiveSceneResolution.Decision {
            let frame = try renderer.beginFrame()
            let decision = try resolution.encode(snapshot: snapshot, viewIdentifier: viewID, output: output, frame: frame)
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            return decision
        }
        for _ in 0..<4 { XCTAssertEqual(try draw().mode, .native) }
        let admitted = try draw()
        XCTAssertEqual(admitted.mode, .spatial)
        XCTAssertEqual(admitted.input, SIMD2(192,192))
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 5)
        let estimate = try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: 1, estimatedByteCount: 1))
        let pressure = try ledger.admit(estimate, to: .resident)
        defer { _ = ledger.release(pressure) }
        for _ in 0..<3 { XCTAssertEqual(try draw().input, SIMD2(192,192)) }
        let declined = try draw()
        XCTAssertEqual(declined.rejectedReplacement, SIMD2(128,128))
        XCTAssertEqual(declined.mode, .spatial)
        XCTAssertEqual(declined.input, SIMD2(192,192))
        XCTAssertEqual(declined.output, SIMD2(256,256))
        // A partially allocated replacement must release all of its leases.
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 6)
    }

    func testDestinationViewsUseTheSameConservativeOwnershipIdentity() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal required") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: ToneMapPass.outputFormat, width: 64, height: 64, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .pixelFormatView]
        let root = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let other = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let first = try XCTUnwrap(root.makeTextureView(pixelFormat: ToneMapPass.outputFormat))
        let second = try XCTUnwrap(root.makeTextureView(pixelFormat: ToneMapPass.outputFormat))
        let expected = try XCTUnwrap(AdaptiveSceneResolution.destinationIdentity(root))
        XCTAssertEqual(AdaptiveSceneResolution.destinationIdentity(first), expected)
        XCTAssertEqual(AdaptiveSceneResolution.destinationIdentity(second), expected)
        XCTAssertNotEqual(AdaptiveSceneResolution.destinationIdentity(other), expected)
    }
}
