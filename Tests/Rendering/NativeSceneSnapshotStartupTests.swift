import AegisCore
import AegisMetal
import AegisPlatform
import AppKit
import MetalKit
import XCTest

private final class NativeSnapshotStartupDelegateSentinel: NSObject, NSApplicationDelegate {}

@MainActor
final class NativeSceneSnapshotStartupTests: XCTestCase {
    func testReconstructedDisplayAdmissionRequiresExactBackingAndActiveCadence() {
        func accepts(_ size: CGSize = CGSize(width: 1920, height: 1080), scale: CGFloat = 2,
                     width: Int? = 3840, height: Int? = 2160, hz: Double? = 60, fps: Int? = 60,
                     usableForDesktopGUI: Bool = true) -> Bool {
            NativeReconstructedDisplay.accepts(frame: CGRect(origin: CGPoint(x: -1920, y: 120), size: size),
                scale: scale, width: width, height: height, refresh: hz, maximumFPS: fps,
                usableForDesktopGUI: usableForDesktopGUI)
        }
        XCTAssertTrue(accepts())
        XCTAssertTrue(accepts(CGSize(width: 3840, height: 2160), scale: 1, hz: 120, fps: 120))
        XCTAssertFalse(accepts(CGSize(width: 1280, height: 800)))
        XCTAssertFalse(accepts(CGSize(width: 1919.99, height: 1080)))
        XCTAssertFalse(accepts(scale: .nan))
        XCTAssertFalse(accepts(width: nil))
        XCTAssertFalse(accepts(height: 1080))
        XCTAssertFalse(accepts(hz: nil))
        XCTAssertFalse(accepts(hz: 59.94))
        XCTAssertFalse(accepts(hz: .infinity))
        XCTAssertFalse(accepts(fps: 30))
        XCTAssertFalse(accepts(fps: nil))
        XCTAssertFalse(accepts(usableForDesktopGUI: false))
    }

    func testDisplayModePreflightSelectsOnlyUniqueEligibleCandidates() {
        let modes = [
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 1920, pixelHeight: 1080, refreshHz: 120),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: 59.94),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: 120),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: 60),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: 60),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 1600, refreshHz: 120),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: 120,
                                                   usableForDesktopGUI: false),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: nil),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: .infinity)
        ]

        XCTAssertEqual(NativeReconstructedDisplay.eligibleModes(modes), [
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: 60),
            NativeReconstructedDisplay.ModeSummary(pixelWidth: 3840, pixelHeight: 2160, refreshHz: 120)
        ])
    }

    func testDisplayModePreflightWithoutScreenIsExplicitAndSafeToEncode() throws {
        let preflight = NativeReconstructedDisplay.modePreflight(screen: nil)

        XCTAssertEqual(preflight.schemaVersion, 1)
        XCTAssertNil(preflight.displayID)
        XCTAssertNil(preflight.currentMode)
        XCTAssertTrue(preflight.available4K60Modes.isEmpty)
        XCTAssertFalse(preflight.modeEnumerationSucceeded)
        XCTAssertFalse(preflight.modeListTruncated)
        XCTAssertFalse(preflight.currentModeMatchesTarget)
        XCTAssertFalse(preflight.currentModeAccepted)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(preflight).count, 2_000)
    }

    func testHiddenReconstructedWindowRejectsStaleDrawableAndRecovers() throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice(),
              let display = try? NativeReconstructedDisplay(device: device)
        else { throw XCTSkip("Requires active exact 4K60 mode and MetalFX spatial") }
        let view = MTKView(frame: CGRect(origin: .zero, size: display.frame.size), device: device)
        view.isPaused = true
        let window = try display.makeWindow(view: view)
        defer { window.close() }
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 1920, height: 1080)
        XCTAssertThrowsError(try display.validate(view))
        view.drawableSize = CGSize(width: 3840, height: 2160)
        XCTAssertNoThrow(try display.validate(view))
        XCTAssertFalse(window.isVisible)
    }

    func testStartupFailureReceiptIsBoundedRedactedAndStageMatched() throws {
        struct PrivateStartupError: Error, CustomStringConvertible {
            var description: String { "private-fixture/path/should-not-be-serialized" }
        }

        let names = (0..<EngineSubsystemRuntime.maximumSubsystems).map { index in
            let suffix = String(index)
            return String(repeating: "x", count: EngineSubsystemRuntime.maximumIdentifierLength - suffix.utf8.count)
                + suffix
        }
        let runtime = try EngineSubsystemRuntime(names.enumerated().map { index, name in
            EngineSubsystem(identifier: name, dependencies: index == 0 ? [] : [names[index - 1]],
                            start: {
                                if index == names.count - 1 { throw PrivateStartupError() }
                            }, stop: {})
        })

        var startupError: Error?
        XCTAssertThrowsError(try runtime.start()) { startupError = $0 }
        let subsystemFailure = try XCTUnwrap(startupError as? EngineSubsystemStartFailure)
        let nativeFailure = NativeHostStartupFailure(stage: .subsystemStartup,
                                                     underlyingError: subsystemFailure)
        let receipt = nativeFailure.receipt
        XCTAssertEqual(receipt.schemaVersion, 1)
        XCTAssertEqual(receipt.stage, .subsystemStartup)
        XCTAssertEqual(receipt.subsystemStartup, subsystemFailure.receipt)

        let json = try JSONEncoder().encode(receipt)
        XCTAssertLessThanOrEqual(json.count, 5_000)
        let serialized = String(decoding: json, as: UTF8.self)
        XCTAssertTrue(serialized.contains("\"stage\":\"subsystemStartup\""))
        XCTAssertTrue(serialized.contains("\"failedSubsystem\":\"\(names.last!)\""))
        XCTAssertFalse(serialized.contains("private-fixture/path/should-not-be-serialized"))

        let wrongStage = NativeHostStartupFailure(stage: .rendererCreation,
                                                  underlyingError: subsystemFailure)
        XCTAssertNil(wrongStage.receipt.subsystemStartup)
        let untypedSubsystemError = NativeHostStartupFailure(stage: .subsystemStartup,
                                                             underlyingError: PrivateStartupError())
        XCTAssertNil(untypedSubsystemError.receipt.subsystemStartup)
    }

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
        let receipt = try XCTUnwrap(failure?.receipt)
        XCTAssertEqual(receipt.stage, .subsystemStartup)
        XCTAssertEqual(receipt.subsystemStartup?.failedSubsystem, "snapshot-renderer")
        XCTAssertEqual(receipt.subsystemStartup?.rollbackOrder, ["snapshot-renderer"])
        let subsystemFailure = failure?.underlyingError as? EngineSubsystemStartFailure
        XCTAssertEqual(subsystemFailure?.subsystemIdentifier, "snapshot-renderer")
        XCTAssertEqual(subsystemFailure?.underlyingError as? SceneSnapshotRendererError, .unavailable)

        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 0, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 0, maximumTotalLogicalBytes: 0, maximumLiveLeaseCount: 0)))
        let controls = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: .standard, sharedBudget: ledger,
                                                         budgetMilliseconds: 16))
        let adaptiveFailure = NativeSceneSnapshotApp.runReportingStartupFailure(
            meshes: [], viewIdentifier: viewIdentifier, title: "Adaptive startup failure",
            configuration: configuration, adaptive: controls, device: nil,
            snapshotProvider: { _, _, _ in XCTFail("Provider called during startup failure"); return nil })
        XCTAssertEqual(adaptiveFailure?.stage, .subsystemStartup)
        XCTAssertEqual(adaptiveFailure?.receipt.subsystemStartup?.rollbackOrder, ["snapshot-renderer"])
        XCTAssertTrue(app.delegate === sentinel)
        XCTAssertEqual(app.activationPolicy(), .accessory)
        XCTAssertNil(controls.lastSubmission)
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
    }
}
