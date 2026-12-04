import AegisCore
import AegisMetal
@testable import AegisPlatform
import AppKit
import Foundation
import Metal
import XCTest

private final class NativeStreetStartupDelegateSentinel: NSObject, NSApplicationDelegate {}
private typealias LegacyNativeStreetRun = @MainActor (
    StreetLayout, String, NativeStreetPresentation?, SceneMesh?, ScenePointLight?, URL?,
    NativeStreetFrameRate, CameraOccluders, StreetCameraContinuityOptions?, StreetInstancedMaterials?,
    StreetFrontageMaterial?, StreetDirectionalShadow?, StreetEnvironment?, StreetDiffuseEnvironmentProbe?,
    Bool, NativeStreetColorPath, NativeStreetScene?,
    (@MainActor (CameraContinuity.Diagnostic) -> Void)?, (@MainActor (StreetCameraStatus) -> Void)?
) -> Void

final class NativeStreetLifecycleTests: XCTestCase {
    @MainActor
    func testLegacyFunctionValueSignatureRemainsSourceCompatible() {
        let legacyEntryPoint: LegacyNativeStreetRun = NativeStreetApp.run
        _ = legacyEntryPoint
    }

    @MainActor
    func testPublicEntryPointReturnsTypedRendererFailureAndRestoresEmbeddingApp() throws {
        let app = NSApplication.shared
        let previousDelegate = app.delegate
        let previousActivationPolicy = app.activationPolicy()
        guard app.setActivationPolicy(.accessory) else {
            throw XCTSkip("Could not set the accessory activation policy for the restoration check")
        }
        let sentinel = NativeStreetStartupDelegateSentinel()
        app.delegate = sentinel
        defer {
            app.delegate = previousDelegate
            app.setActivationPolicy(previousActivationPolicy)
        }

        let failure = NativeStreetApp.runReportingStartupFailure(
            layout: .testStreet, title: "Startup failure fixture", device: nil
        )
        XCTAssertEqual(failure?.stage, .rendererCreation)
        XCTAssertTrue(app.delegate === sentinel)
        XCTAssertEqual(app.activationPolicy(), .accessory)
        guard let rendererError = failure?.underlyingError as? RenderError,
              case .unavailable = rendererError else {
            XCTFail("expected an unavailable renderer failure")
            return
        }
    }

    func testNativeHostCanRecoverFromStartupFailureAndReleaseRepeatedSessions() async throws {
        try await MainActor.run {
            let host = Application(layout: .testStreet, title: "Lifecycle fixture", presentation: nil,
                                   decoration: nil, pointLight: nil)
            XCTAssertThrowsError(try host.startSession(device: nil)) { error in
                let failure = error as? NativeHostStartupFailure
                XCTAssertEqual(failure?.stage, .rendererCreation)
                guard let rendererError = failure?.underlyingError as? RenderError,
                      case .unavailable = rendererError else {
                    XCTFail("expected an unavailable renderer failure")
                    return
                }
            }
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

    func testResourceRegistrationFailureIsTypedAndReleasesOwnedResourcesOnce() throws {
        final class MarkerResource {}

        let configuration = try XCTUnwrap(EngineConfiguration(maximumOwnedResources: 1))
        let runtime = EngineRuntime(configuration: configuration)
        try runtime.start()
        let existingHandle = try runtime.retainResource(MarkerResource())

        let failure: NativeHostStartupFailure
        do {
            _ = try retainNativeHostResource(MarkerResource(), in: runtime)
            XCTFail("full host resource registry accepted another owner")
            return
        } catch {
            guard let typedFailure = error as? NativeHostStartupFailure else {
                XCTFail("expected a typed resource registration failure")
                return
            }
            failure = typedFailure
        }

        XCTAssertEqual(failure.stage, .resourceRegistration)
        XCTAssertEqual(failure.underlyingError as? EngineRuntimeError,
                       .ownedResourceLimitReached(limit: 1))
        XCTAssertEqual(runtime.shutdown().releasedResourceCount, 1)
        XCTAssertEqual(runtime.shutdown().releasedResourceCount, 0)
        XCTAssertNil(existingHandle.resource)
    }
}
