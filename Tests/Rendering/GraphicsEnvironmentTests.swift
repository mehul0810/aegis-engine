import AegisCore
import AegisPlatform
import Metal
import MetalFX
import XCTest

final class GraphicsEnvironmentTests: XCTestCase {
    func testGPUOnlyQueryUsesActualDeviceWithoutAssumingQueue() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let facts = NativeHardwareReport.graphicsEnvironment(device: device, engineRevision: "engine",
                                                             workloadID: "scene")
        XCTAssertEqual(GraphicsRoute.spatial.supported(in: facts),
                       MTLFXSpatialScalerDescriptor.supportsDevice(device))
        XCTAssertEqual(GraphicsRoute.temporal.supported(in: facts),
                       MTLFXTemporalScalerDescriptor.supportsDevice(device))
        XCTAssertEqual(facts.commandQueueAvailability, .unknown)
        XCTAssertFalse(GraphicsRoute.metal4Native.supported(in: facts))
        XCTAssertNil(facts.hardwareScopeID)
    }
}
