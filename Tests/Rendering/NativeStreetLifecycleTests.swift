import AegisCore
import AegisMetal
@testable import AegisPlatform
import AppKit
import Foundation
import Metal
import XCTest

private final class NativeStreetStartupDelegateSentinel: NSObject, NSApplicationDelegate {}
private enum StartupResourceReservationError: Error { case runtimeMissing }

private final class StartupResourceReservation: @unchecked Sendable {
    final class Resource {}

    private let lock = NSLock()
    private var runtime: EngineRuntime?
    private var handles: [EngineResourceHandle<Resource>] = []
    private var stopCallCountStorage = 0

    var stopCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCallCountStorage
    }

    var releasedResourceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return handles.filter { $0.resource == nil }.count
    }

    func install(runtime: EngineRuntime) {
        lock.lock()
        self.runtime = runtime
        lock.unlock()
    }

    func fillRegistry() throws {
        lock.lock()
        let runtime = self.runtime
        lock.unlock()
        guard let runtime else { throw StartupResourceReservationError.runtimeMissing }

        var reservations: [EngineResourceHandle<Resource>] = []
        for _ in 0..<runtime.configuration.maximumOwnedResources {
            reservations.append(try runtime.retainResource(Resource()))
        }

        lock.lock()
        handles.append(contentsOf: reservations)
        lock.unlock()
    }

    func recordStop() {
        lock.lock()
        stopCallCountStorage += 1
        lock.unlock()
    }
}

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

    @MainActor
    func testHostRollsBackResourceRegistrationFailureOnceAndCanRetry() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let reservation = StartupResourceReservation()
        let subsystem = EngineSubsystem(identifier: "reservation",
                                        start: { try reservation.fillRegistry() },
                                        stop: { reservation.recordStop() })
        let failingRuntime = try EngineRuntime(configuration: .nativeLab, subsystems: [subsystem])
        reservation.install(runtime: failingRuntime)
        let host = Application(layout: .testStreet, title: "Registration rollback fixture",
                               presentation: nil, decoration: nil, pointLight: nil)

        XCTAssertThrowsError(try host.startSession(device: device, runtimeFactory: { failingRuntime })) { error in
            let failure = error as? NativeHostStartupFailure
            XCTAssertEqual(failure?.stage, .resourceRegistration)
            XCTAssertEqual(failure?.underlyingError as? EngineRuntimeError,
                           .ownedResourceLimitReached(limit: EngineConfiguration.nativeLab.maximumOwnedResources))
        }
        XCTAssertEqual(reservation.stopCallCount, 1)
        XCTAssertEqual(reservation.releasedResourceCount, EngineConfiguration.nativeLab.maximumOwnedResources)
        XCTAssertEqual(failingRuntime.state, .stopped)
        XCTAssertEqual(failingRuntime.ownedResourceCount, 0)

        host.stopSession()
        XCTAssertEqual(reservation.stopCallCount, 1)
        _ = try host.startSession(device: device)
        host.stopSession()
        XCTAssertEqual(reservation.stopCallCount, 1)
    }
}
