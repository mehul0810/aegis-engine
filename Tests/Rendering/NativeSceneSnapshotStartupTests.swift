import AegisCore
import AegisMetal
import AegisPlatform
import AppKit
import XCTest

private final class NativeSnapshotStartupDelegateSentinel: NSObject, NSApplicationDelegate {}

@MainActor
final class NativeSceneSnapshotStartupTests: XCTestCase {
    func testPublicEntryPointReturnsTypedRendererFailureAndRestoresEmbeddingApp() throws {
        let app = NSApplication.shared
        let previousDelegate = app.delegate
        let previousActivationPolicy = app.activationPolicy()
        guard app.setActivationPolicy(.accessory) else {
            throw XCTSkip("Could not set the accessory activation policy for the restoration check")
        }
        let sentinel = NativeSnapshotStartupDelegateSentinel()
        app.delegate = sentinel
        defer {
            app.delegate = previousDelegate
            app.setActivationPolicy(previousActivationPolicy)
        }

        let fixedStepClock = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.125,
            maximumElapsedPerAdvance: 0.75,
            maximumStepsPerAdvance: 2
        ))
        let configuration = try XCTUnwrap(EngineConfiguration(fixedStepClock: fixedStepClock,
                                                               maximumOwnedResources: 1))
        let viewIdentifier = SceneRenderIdentifier(rawValue: 1)!
        let failure = NativeSceneSnapshotApp.runReportingStartupFailure(
            meshes: [], viewIdentifier: viewIdentifier, title: "Startup failure fixture",
            configuration: configuration, device: nil,
            snapshotProvider: { _, _, _ in nil }
        )

        XCTAssertEqual(failure?.stage, .subsystemStartup)
        XCTAssertTrue(app.delegate === sentinel)
        XCTAssertEqual(app.activationPolicy(), .accessory)
        let subsystemFailure = failure?.underlyingError as? EngineSubsystemStartFailure
        XCTAssertEqual(subsystemFailure?.subsystemIdentifier, "snapshot-renderer")
        XCTAssertEqual(subsystemFailure?.underlyingError as? SceneSnapshotRendererError, .unavailable)
    }
}
