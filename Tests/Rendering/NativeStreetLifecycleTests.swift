import AegisCore
import AegisMetal
@testable import AegisPlatform
import Foundation
import Metal
import XCTest

final class NativeStreetLifecycleTests: XCTestCase {
    func testNativeHostCanRecoverFromStartupFailureAndReleaseRepeatedSessions() async throws {
        try await MainActor.run {
            let host = Application(layout: .testStreet, title: "Lifecycle fixture", presentation: nil,
                                   decoration: nil, pointLight: nil)
            XCTAssertThrowsError(try host.startSession(device: nil))
            host.stopSession()
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let scene = StreetSimulation(layout: .testStreet).snapshot
            var firstPixels: Data?
            for _ in 0..<3 {
                weak var retained: StreetRenderer?
                retained = try host.startSession(device: device)
                XCTAssertNotNil(retained)
                XCTAssertThrowsError(try host.startSession(device: device))
                let pixels = try readStreetPixels(XCTUnwrap(retained), device: device, scene: scene)
                if let firstPixels { XCTAssertEqual(pixels, firstPixels) }
                else { firstPixels = pixels }
                host.stopSession()
                XCTAssertNil(retained)
                host.stopSession()
            }
        }
    }
}
