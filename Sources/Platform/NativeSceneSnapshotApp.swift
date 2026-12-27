import AegisCore
import AegisMetal
import AppKit
import MetalKit
import QuartzCore

public typealias NativeSceneSnapshotProvider = @MainActor (
    _ aspectRatio: Float,
    _ frameIdentifier: UInt64,
    _ elapsedSeconds: Double
) -> RenderSceneSnapshot?

/// Explicit working-set limits for one or more generic snapshot host sessions.
/// The shared ledger tracks planned renderer bytes and target heap estimates.
/// It does not measure driver overhead, external resources, or process footprint.
public final class NativeSceneSnapshotWorkingSet: Sendable {
    public let rendererBudget: SceneSnapshotRendererBudget
    public let maximumTargetAllocationBytes: Int
    public let targetBudget: SceneSnapshotRenderTargetResidencyBudget
    public let sharedBudget: ResourceResidencyBudget

    public init(rendererBudget: SceneSnapshotRendererBudget, maximumTargetAllocationBytes: Int,
                maximumTargetResidencyBytes: Int, sharedBudget: ResourceResidencyBudget) throws {
        guard (1...SceneSnapshotRendererBudget.maximumResourceBytes).contains(maximumTargetAllocationBytes),
              maximumTargetAllocationBytes <= maximumTargetResidencyBytes else {
            throw SceneSnapshotRenderTargetError.invalidAllocationBudget
        }
        self.rendererBudget = rendererBudget
        self.maximumTargetAllocationBytes = maximumTargetAllocationBytes
        self.sharedBudget = sharedBudget
        self.targetBudget = try SceneSnapshotRenderTargetResidencyBudget(
            maximumByteCount: maximumTargetResidencyBytes, sharedBudget: sharedBudget)
    }
}

/// Native host for a game-owned generic scene snapshot. This is an experimental integration seam,
/// not a stable engine SDK. Scene rules and asset ownership remain with the caller. Startup errors
/// return after cleanup; the owning app chooses how to present or recover from them.
@MainActor
public enum NativeSceneSnapshotApp {
    /// Compatibility entry point for existing callers that do not consume startup failures.
    /// New consumers should use `runReportingStartupFailure` to choose their own recovery path.
    /// The validated configuration applies to this session and defaults to `.nativeLab`.
    public static func run(meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier,
                           title: String, configuration: EngineConfiguration = .nativeLab,
                           executionLimits: NativeSnapshotExecutionLimits? = nil,
                           snapshotProvider: @escaping NativeSceneSnapshotProvider) {
        _ = runReportingStartupFailure(meshes: meshes, viewIdentifier: viewIdentifier,
                                       title: title, configuration: configuration, executionLimits: executionLimits,
                                       snapshotProvider: snapshotProvider)
    }

    /// Starts the host with the supplied session policy before renderer and window setup.
    /// Invalid configuration values must be rejected when constructing `EngineConfiguration`.
    @discardableResult
    public static func runReportingStartupFailure(
        meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier,
        title: String, configuration: EngineConfiguration = .nativeLab,
        executionLimits: NativeSnapshotExecutionLimits? = nil,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
        snapshotProvider: @escaping NativeSceneSnapshotProvider
    ) -> NativeHostStartupFailure? {
        runReportingStartupFailure(meshes: meshes, viewIdentifier: viewIdentifier, title: title,
                                   configuration: configuration, executionLimits: executionLimits, cadence: .fixed(.sixty),
                                   device: device, snapshotProvider: snapshotProvider)
    }

    @discardableResult
    public static func runReportingStartupFailure(
        meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier,
        title: String, configuration: EngineConfiguration = .nativeLab,
        executionLimits: NativeSnapshotExecutionLimits? = nil,
        cadence: NativeFrameCadence,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
        snapshotProvider: @escaping NativeSceneSnapshotProvider
    ) -> NativeHostStartupFailure? {
        runReportingStartupFailure(meshes: meshes, viewIdentifier: viewIdentifier, title: title,
                                   configuration: configuration, executionLimits: executionLimits, cadence: cadence, workingSet: nil,
                                   device: device, snapshotProvider: snapshotProvider)
    }

    /// Share renderer and resize reservations with other game-owned resources.
    @discardableResult
    public static func runReportingStartupFailure(
        meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier,
        title: String, configuration: EngineConfiguration = .nativeLab,
        executionLimits: NativeSnapshotExecutionLimits? = nil,
        cadence: NativeFrameCadence, workingSet: NativeSceneSnapshotWorkingSet?,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
        snapshotProvider: @escaping NativeSceneSnapshotProvider
    ) -> NativeHostStartupFailure? {
        runReportingStartupFailure(meshes: meshes, viewIdentifier: viewIdentifier, title: title,
                                   configuration: configuration, executionLimits: executionLimits, cadence: cadence, workingSet: workingSet,
                                   device: device, input: nil, overlay: nil, snapshotProvider: snapshotProvider)
    }

    /// Opt-in input and overlay. A caller drains input on its own fixed-step timeline.
    @discardableResult
    public static func runReportingStartupFailure(
        meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier,
        title: String, configuration: EngineConfiguration = .nativeLab,
        executionLimits: NativeSnapshotExecutionLimits? = nil,
        cadence: NativeFrameCadence = .fixed(.sixty), workingSet: NativeSceneSnapshotWorkingSet? = nil,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
        input: NativeSceneInput?, overlay: NativeSceneOverlay? = nil,
        snapshotProvider: @escaping NativeSceneSnapshotProvider
    ) -> NativeHostStartupFailure? {
        let delegate = SnapshotApplication(meshes: meshes, viewIdentifier: viewIdentifier,
                                           title: title, configuration: configuration, executionLimits: executionLimits,
                                           cadence: cadence, workingSet: workingSet,
                                           device: device, input: input, overlay: overlay,
                                           snapshotProvider: snapshotProvider)
        return run(delegate)
    }

    /// Opt into HDR scene rendering with a fixed native sRGB drawable and independent UI.
    /// Renderer and adaptive targets share the caller's ledger instead of graph heaps.
    @discardableResult
    public static func runReportingStartupFailure(
        meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier,
        title: String, configuration: EngineConfiguration = .nativeLab,
        executionLimits: NativeSnapshotExecutionLimits? = nil,
        cadence: NativeFrameCadence = .fixed(.sixty), adaptive: NativeAdaptiveScene,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
        input: NativeSceneInput? = nil, overlay: NativeSceneOverlay? = nil,
        snapshotProvider: @escaping NativeSceneSnapshotProvider
    ) -> NativeHostStartupFailure? {
        run(SnapshotApplication(meshes: meshes, viewIdentifier: viewIdentifier, title: title,
            configuration: configuration, executionLimits: executionLimits, cadence: cadence, adaptive: adaptive, device: device,
            input: input, overlay: overlay, snapshotProvider: snapshotProvider))
    }

    private static func run(_ delegate: SnapshotApplication) -> NativeHostStartupFailure? {
        let app = NSApplication.shared
        let appState = NativeApplicationStateScope(application: app, delegate: delegate,
                                                    activationPolicy: .regular)
        defer { appState.restore() }
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        if let failure = delegate.startupFailure {
            return failure
        }
        withExtendedLifetime(delegate) { app.run() }
        delegate.shutdown()
        return nil
    }
}

/// Builds the generic native host's session runtime before AppKit creates its window. Kept
/// independent of renderer construction so session policy can be verified without a window.
func makeNativeSnapshotRuntime(configuration: EngineConfiguration,
                               rendererSubsystem: EngineSubsystem,
                               executionLimits: NativeSnapshotExecutionLimits? = nil) throws -> EngineRuntime {
    guard let jobConfiguration = executionLimits?.jobs
            ?? EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 8),
          jobConfiguration.maximumConcurrentJobs <= ProcessInfo.processInfo.activeProcessorCount else {
        throw NativeHostStartupFailure(stage: .configuration,
                                       underlyingError: SnapshotHostError.invalidJobConfiguration)
    }
    do {
        return try EngineRuntime(configuration: configuration,
                                 subsystems: [rendererSubsystem],
                                 jobSystemConfiguration: jobConfiguration)
    } catch {
        throw NativeHostStartupFailure(stage: .configuration, underlyingError: error)
    }
}

struct SnapshotTargetResizeRetryGate {
    static let retryIntervalSeconds = 1.0

    private struct Extent: Equatable {
        let width: Int
        let height: Int
    }

    private var failedExtent: Extent?
    private var nextRetryAt: Double?

    func shouldAttempt(width: Int, height: Int, now: Double) -> Bool {
        guard failedExtent == Extent(width: width, height: height), let nextRetryAt else { return true }
        return now >= nextRetryAt
    }

    mutating func recordFailure(width: Int, height: Int, now: Double) {
        failedExtent = Extent(width: width, height: height)
        nextRetryAt = now + Self.retryIntervalSeconds
    }

    mutating func recordSuccess() {
        failedExtent = nil
        nextRetryAt = nil
    }
}

/// A drained, explicitly budgeted host can release its own old generation after
/// an overlap denial. The ledger stays authoritative for all other owners.
enum SnapshotTargetRecovery {
    static func resize(current: inout SceneSnapshotRenderTargetSet?, width: Int, height: Int,
                       device: any MTLDevice, workingSet: NativeSceneSnapshotWorkingSet?,
                       submissionsDrained: Bool) throws -> SceneSnapshotRenderTargetSet {
        func allocate(_ width: Int, _ height: Int) throws -> SceneSnapshotRenderTargetSet {
            try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                width: width, height: height,
                allocationBudgetBytes: workingSet?.maximumTargetAllocationBytes
                    ?? SceneSnapshotRenderTargetSet.defaultAllocationBudgetBytes,
                residencyBudget: workingSet?.targetBudget)
        }
        var observedBytes = 0
        do {
            return try current?.resized(width: width, height: height, observingHeapBytes: {
                observedBytes = max(observedBytes, $0)
            }) ?? allocate(width, height)
        } catch let failure as SceneSnapshotRenderTargetError {
            switch failure {
            case .residencyBudgetExceeded, .sharedResidencyBudgetExceeded: break
            default: throw failure
            }
            guard let workingSet, submissionsDrained, current != nil,
                  current?.residencyBudget === workingSet.targetBudget,
                  isKnownUniquelyReferenced(&current) else { throw failure }
            let oldWidth = current!.width
            let oldHeight = current!.height
            let oldBytes = current!.allocatedByteCount
            guard observedBytes > 0 else { throw failure }
            let planned = observedBytes
            let targets = workingSet.targetBudget.reservedByteCount
            let snapshot = workingSet.sharedBudget.snapshot
            let limits = workingSet.sharedBudget.limits
            // Check all counters before subtraction. Shared changes can race this
            // observation, so the eventual reservation still decides admission.
            guard targets >= oldBytes, snapshot.resident.estimatedByteCount >= oldBytes,
                  snapshot.currentEstimatedByteCount >= oldBytes, snapshot.liveLeaseCount > 0,
                  targets - oldBytes <= workingSet.targetBudget.maximumByteCount,
                  planned <= workingSet.targetBudget.maximumByteCount - (targets - oldBytes),
                  snapshot.resident.estimatedByteCount - oldBytes <= limits.maximumResidentEstimatedBytes,
                  planned <= limits.maximumResidentEstimatedBytes - (snapshot.resident.estimatedByteCount - oldBytes),
                  snapshot.currentEstimatedByteCount - oldBytes <= limits.maximumTotalEstimatedBytes,
                  planned <= limits.maximumTotalEstimatedBytes - (snapshot.currentEstimatedByteCount - oldBytes),
                  snapshot.liveLeaseCount - 1 < limits.maximumLiveLeaseCount else { throw failure }

            let oldTarget = { [weak current] in current }
            current = nil
            if let retained = oldTarget() {
                current = retained
                throw failure
            }
            do {
                return try allocate(width, height)
            } catch {
                // Recreate the previous extent if capacity and allocation permit.
                // External textures and heaps retain their original charge and can
                // prevent either allocation. Never bypass those reservations.
                current = try? allocate(oldWidth, oldHeight)
                throw error
            }
        }
    }
}

struct SnapshotTargetResizeTiming {
    private struct Extent: Equatable {
        let width: Int
        let height: Int
    }

    private var pendingExtent: Extent?
    private var startedAt: Double?

    mutating func begin(width: Int, height: Int, at now: Double) {
        let extent = Extent(width: width, height: height)
        guard pendingExtent != extent else { return }
        pendingExtent = extent
        startedAt = now
    }

    func elapsedMilliseconds(width: Int, height: Int, at now: Double, fallback: Double) -> Double {
        guard pendingExtent == Extent(width: width, height: height), let startedAt else {
            return (now - fallback) * 1_000
        }
        return (now - startedAt) * 1_000
    }

    mutating func clear() {
        pendingExtent = nil
        startedAt = nil
    }
}

@MainActor
final class SnapshotApplication: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let meshes: [SceneRenderMesh]
    private let viewIdentifier: SceneRenderIdentifier
    private let title: String
    private let configuration: EngineConfiguration
    private let executionLimits: NativeSnapshotExecutionLimits?
    private let cadence: NativeFrameCadence
    private let workingSet: NativeSceneSnapshotWorkingSet?
    private let adaptive: NativeAdaptiveScene?
    private let device: (any MTLDevice)?
    private let input: NativeSceneInput?
    private let overlay: NativeSceneOverlay?
    private let snapshotProvider: NativeSceneSnapshotProvider
    private var lifecycle: NativeHostLifecycle?
    private var view: MTKView?
    private var window: NSWindow?
    private var driver: SnapshotDriver?
    private var isShuttingDown = false
    private var shutdownComplete = false
    private var didAttemptStartup = false
    private(set) var startupFailure: NativeHostStartupFailure?
    private var shouldReplyToTerminate = false
    private var shouldTerminateAfterWindowClose = false

    init(meshes: [SceneRenderMesh], viewIdentifier: SceneRenderIdentifier, title: String,
         configuration: EngineConfiguration = .nativeLab,
         executionLimits: NativeSnapshotExecutionLimits? = nil,
         cadence: NativeFrameCadence = .fixed(.sixty),
         workingSet: NativeSceneSnapshotWorkingSet? = nil,
         adaptive: NativeAdaptiveScene? = nil,
         device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
         input: NativeSceneInput? = nil, overlay: NativeSceneOverlay? = nil,
         snapshotProvider: @escaping NativeSceneSnapshotProvider) {
        self.meshes = meshes
        self.viewIdentifier = viewIdentifier
        self.title = title
        self.configuration = configuration
        self.executionLimits = executionLimits
        self.cadence = cadence
        self.workingSet = workingSet
        self.adaptive = adaptive
        self.device = device
        self.input = input
        self.overlay = overlay
        self.snapshotProvider = snapshotProvider
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !didAttemptStartup else { return }
        didAttemptStartup = true
        do {
            let rendererOwner = SnapshotRendererOwner(meshes: meshes, device: device, workingSet: workingSet,
                                                      adaptive: adaptive)
            let rendererSubsystem = EngineSubsystem(identifier: "snapshot-renderer", start: {
                try rendererOwner.start()
            }, stop: {
                rendererOwner.stop()
            })
            let runtime = try makeNativeSnapshotRuntime(configuration: configuration,
                                                        rendererSubsystem: rendererSubsystem,
                                                        executionLimits: executionLimits)
            let lifecycle = NativeHostLifecycle(runtime: runtime,
                maximumFramesInFlight: executionLimits?.maximumFramesInFlight ?? NativeFrameSubmissions.capacity)
            self.lifecycle = lifecycle
            do {
                try lifecycle.start()
            } catch {
                throw NativeHostStartupFailure(stage: .subsystemStartup, underlyingError: error)
            }
            guard let renderer = rendererOwner.renderer else {
                throw NativeHostStartupFailure(stage: .rendererCreation,
                                               underlyingError: SnapshotHostError.rendererNotStarted)
            }
            let rendererHandle = try retainNativeHostResource(renderer, in: lifecycle.runtime)
            let bounds = NSRect(origin: .zero, size: adaptive?.display?.frame.size
                ?? NSSize(width: 1280, height: 800))
            let sceneView: MTKView
            if let input {
                let inputView = NativeSceneInputView(frame: bounds, device: renderer.device)
                inputView.input = input
                sceneView = inputView
            } else {
                sceneView = MTKView(frame: bounds, device: renderer.device)
            }
            sceneView.colorPixelFormat = .bgra8Unorm_srgb
            sceneView.depthStencilPixelFormat = .invalid
            sceneView.framebufferOnly = false
            sceneView.preferredFramesPerSecond = cadence.initialRequest.rawValue
            let coordinator = SnapshotDriver(renderer: rendererHandle, submissions: lifecycle.submissions,
                                             viewIdentifier: viewIdentifier, workingSet: workingSet,
                                             snapshotProvider: snapshotProvider)
            if let adaptive { try coordinator.enableAdaptive(adaptive) }
            coordinator.cadenceController = cadence.controller()
            let window: NSWindow
            if let display = adaptive?.display {
                window = try display.makeWindow(view: sceneView)
            } else {
                window = NSWindow(contentRect: sceneView.frame,
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.minSize = NSSize(width: 640, height: 400)
                window.center()
                window.contentView = sceneView
            }
            window.title = title
            sceneView.delegate = coordinator
            overlay?.install(on: sceneView)
            window.delegate = self
            view = sceneView
            self.window = window
            driver = coordinator
            coordinator.cadenceController?.apply(to: sceneView)
            input?.start()
            window.makeKeyAndOrderFront(nil)
            if input != nil { window.makeFirstResponder(sceneView) }
            if adaptive?.display == nil { NSApp.activate(ignoringOtherApps: true) }
            print("Generic scene host requested \(sceneView.preferredFramesPerSecond) FPS at startup.")
        } catch {
            failStartup(error)
        }
    }

    /// Startup has not submitted frames or jobs, so cleanup is synchronous before returning the
    /// typed error to the application that owns the entry point.
    private func failStartup(_ error: any Error) {
        startupFailure = error as? NativeHostStartupFailure
            ?? NativeHostStartupFailure(stage: .hostSetup, underlyingError: error)
        guard !isShuttingDown else { return }
        isShuttingDown = true
        adaptive?.stopPressureSampling()
        let retiringLifecycle = lifecycle
        retiringLifecycle?.stopAdmission()
        input?.stop()
        overlay?.detach()
        view?.delegate = nil
        view?.isPaused = true
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        driver = nil
        view = nil
        window = nil
        lifecycle = nil
        _ = retiringLifecycle?.runtime.shutdown()
        shutdownComplete = true
    }

    private func checkDisplay() {
        guard !isShuttingDown, let display = adaptive?.display, let view else { return }
        do { try display.validate(view) } catch {
            adaptive?.capture?.recordSegmentBreak()
            FileHandle.standardError.write(Data(
                "4K route interrupted. Display or drawable changed. Run preflight again before restarting.\n".utf8))
            window?.close()
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        checkDisplay()
        resetCadence()
    }
    func windowDidChangeBackingProperties(_ notification: Notification) {
        checkDisplay()
        resetCadence()
    }
    func windowDidMove(_ notification: Notification) { checkDisplay() }
    func windowDidResize(_ notification: Notification) { checkDisplay() }

    private func resetCadence(apply: Bool = true) {
        driver?.cadenceController?.invalidate()
        if apply, let view { driver?.cadenceController?.apply(to: view) }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        checkDisplay()
        resetCadence()
    }
    func windowDidEnterFullScreen(_ notification: Notification) { checkDisplay(); resetCadence() }
    func windowDidExitFullScreen(_ notification: Notification) { checkDisplay(); resetCadence() }
    func windowDidMiniaturize(_ notification: Notification) { resetCadence(apply: false) }
    func windowDidDeminiaturize(_ notification: Notification) { checkDisplay(); resetCadence() }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window?.occlusionState.contains(.visible) != true { resetCadence(apply: false) }
    }

    func windowDidResignKey(_ notification: Notification) {
        resetCadence(apply: false)
        if adaptive?.display != nil {
            adaptive?.capture?.recordMeasuredInterruption(atHostTime: CACurrentMediaTime())
        }
        input?.enqueue(.focus(false))
    }
    func windowDidBecomeKey(_ notification: Notification) {
        resetCadence()
        if window?.firstResponder === view { input?.enqueue(.focus(true)) }
    }

    func windowWillClose(_ notification: Notification) {
        shouldTerminateAfterWindowClose = true
        shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !shutdownComplete else { return .terminateNow }
        shouldReplyToTerminate = true
        shutdown()
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        adaptive?.stopPressureSampling()
        let retiringDriver = driver
        let retiringLifecycle = lifecycle
        retiringLifecycle?.stopAdmission()
        input?.stop()
        overlay?.detach()
        view?.delegate = nil
        view?.isPaused = true
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        driver = nil
        view = nil
        window = nil
        lifecycle = nil

        Task { @MainActor in
            var interval: TimeInterval = 1
            var finished = retiringLifecycle == nil
            while let retiringLifecycle, !finished {
                switch await retiringLifecycle.shutdown(timeout: interval) {
                case let .waitingForFrames(frames):
                    let jobs = retiringLifecycle.runtime.jobMetrics
                    let driverFrames = retiringDriver?.submissionMetrics ?? frames
                    print("Generic scene shutdown waiting for GPU retirement: \(frames.pendingCount) frames pending; "
                          + "frames submitted/retired/failed-commit/rejected \(driverFrames.submittedCount)/"
                          + "\(driverFrames.retiredCount)/\(driverFrames.failedCommitCount)/\(driverFrames.rejectedCount); "
                          + "jobs running/queued \(jobs?.runningJobCount ?? 0)/\(jobs?.queuedJobCount ?? 0).")
                case let .waitingForJobs(runningJobCount, metrics):
                    print("Generic scene shutdown waiting for \(runningJobCount) job(s); "
                          + "queued \(metrics?.queuedJobCount ?? 0), cancelled \(metrics?.cancelledCount ?? 0). "
                          + "Resources remain retained.")
                case let .stopped(releasedResourceCount, frames, jobs):
                    print("Generic scene shutdown retired frames \(frames.submittedCount)/\(frames.retiredCount) "
                          + "(peak \(frames.peakPendingCount), failed commit \(frames.failedCommitCount), "
                          + "rejected \(frames.rejectedCount)); "
                          + "jobs submitted/succeeded/failed/cancelled/rejected "
                          + "\(jobs?.submittedCount ?? 0)/\(jobs?.succeededCount ?? 0)/\(jobs?.failedCount ?? 0)/"
                          + "\(jobs?.cancelledCount ?? 0)/\(jobs?.rejectedCount ?? 0); "
                          + "resources released \(releasedResourceCount).")
                    finished = true
                }
                retiringLifecycle.reportShutdownObservation()
                if !finished {
                    try? await Task.sleep(for: .seconds(interval))
                    interval = min(interval * 2, 30)
                }
            }
            shutdownComplete = true
            if shouldReplyToTerminate {
                shouldReplyToTerminate = false
                NSApp.reply(toApplicationShouldTerminate: true)
            } else if shouldTerminateAfterWindowClose {
                shouldTerminateAfterWindowClose = false
                NSApp.terminate(nil)
            }
            // Keep the old driver and its target set alive until every submitted command retires.
            _ = retiringDriver
        }
    }
}

private enum SnapshotHostError: Error {
    case invalidJobConfiguration
    case rendererNotStarted
}

final class SnapshotRendererOwner: @unchecked Sendable {
    private let lock = NSLock()
    private let meshes: [SceneRenderMesh]
    private let device: (any MTLDevice)?
    private let color: MTLPixelFormat
    private let budget: SceneSnapshotRendererBudget
    private let ledger: ResourceResidencyBudget?
    private var storedRenderer: SceneSnapshotRenderer?

    @MainActor
    init(meshes: [SceneRenderMesh], device: (any MTLDevice)?, workingSet: NativeSceneSnapshotWorkingSet?,
         adaptive: NativeAdaptiveScene? = nil) {
        self.meshes = meshes
        self.device = device
        color = adaptive == nil ? .bgra8Unorm_srgb : ToneMapPass.sceneFormat
        budget = adaptive?.rendererBudget ?? workingSet?.rendererBudget ?? .standard
        ledger = adaptive?.sharedBudget ?? workingSet?.sharedBudget
    }

    var renderer: SceneSnapshotRenderer? {
        lock.lock()
        defer { lock.unlock() }
        return storedRenderer
    }

    func start() throws {
        let renderer = try SceneSnapshotRenderer(device: device, color: color, meshes: meshes,
                                                 budget: budget, sharedBudget: ledger)
        lock.lock()
        storedRenderer = renderer
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let released = storedRenderer
        storedRenderer = nil
        lock.unlock()
        withExtendedLifetime(released) {}
    }
}

@MainActor
final class SnapshotDriver: NSObject, MTKViewDelegate {
    private let rendererHandle: EngineResourceHandle<SceneSnapshotRenderer>
    private let workingSet: NativeSceneSnapshotWorkingSet?
    private let submissions: NativeFrameSubmissions
    private let viewIdentifier: SceneRenderIdentifier
    private let snapshotProvider: NativeSceneSnapshotProvider
    private var targets: SceneSnapshotRenderTargetSet?
    private var resizeRetryGate = SnapshotTargetResizeRetryGate()
    private var resizeTiming = SnapshotTargetResizeTiming()
    private var frameIdentifier: UInt64 = 0
    private let startTime = CACurrentMediaTime()
    private var lastFailureReportAt: Double?
    private(set) var lastFailureReceipt: NativeFrameFailureReceipt?
    private let failureClock: () -> Double
    private let failureSink: (String) -> Void

    init(renderer: EngineResourceHandle<SceneSnapshotRenderer>, submissions: NativeFrameSubmissions,
         viewIdentifier: SceneRenderIdentifier, workingSet: NativeSceneSnapshotWorkingSet?,
         snapshotProvider: @escaping NativeSceneSnapshotProvider,
         failureClock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         failureSink: @escaping (String) -> Void = { print($0) }) {
        rendererHandle = renderer
        self.workingSet = workingSet
        self.submissions = submissions
        self.viewIdentifier = viewIdentifier
        self.snapshotProvider = snapshotProvider
        self.failureClock = failureClock
        self.failureSink = failureSink
    }

    private var drawing = false
    private var adaptive: (controls: NativeAdaptiveScene, resolution: AdaptiveSceneResolution)?

    func enableAdaptive(_ controls: NativeAdaptiveScene) throws {
        guard let renderer = rendererHandle.resource, workingSet == nil, adaptive == nil else {
            throw AdaptiveSceneResolution.Failure.invalidConfiguration
        }
        adaptive = (controls, try controls.makeResolution(renderer: renderer))
        controls.beginSession()
    }

    var cadenceController: NativeCadenceController?
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        adaptive?.controls.capture?.recordReplayDrawableSize(size, atHostTime: CACurrentMediaTime())
        cadenceController?.drawableResized()
    }

    var submissionMetrics: NativeFrameSubmissionMetrics { submissions.metrics }

    func draw(in view: MTKView) {
        guard !submissions.isClosed else { return }
        cadenceController?.apply(to: view)
        let load = cadenceController?.window
        // The provider can attach capture during this very draw.
        let drawStart = load == nil && adaptive == nil ? 0 : CACurrentMediaTime()
        guard let drawable = view.currentDrawable else { return }
        draw(output: drawable.texture, drawable: drawable, load: load, drawStart: drawStart, view: view)
    }

    // The offscreen control uses the same admission, encoding and completion path.
    func draw(output: any MTLTexture, drawable: (any CAMetalDrawable)? = nil,
              load: NativeCadenceWindow? = nil, drawStart: Double = 0, view: MTKView? = nil) {
        guard !drawing, !submissions.isClosed, let renderer = rendererHandle.resource else { return }
        drawing = true
        defer {
            adaptive?.resolution.discardPreparedOutput()
            drawing = false
        }
        let width = output.width, height = output.height
        let graph: SceneSnapshotRenderTargetSet?
        if let adaptive {
            guard resizeRetryGate.shouldAttempt(width: width, height: height, now: failureClock()) else { return }
            let metrics = submissions.metrics
            guard !metrics.isClosed,
                  metrics.pendingCount + metrics.reservedCount < adaptive.controls.maximumFramesInFlight else { return }
            do {
                try adaptive.resolution.prepareNativeOutput(output)
            } catch {
                resizeRetryGate.recordFailure(width: width, height: height, now: failureClock())
                reportFrameFailure(.init(kind: .renderTargetAllocationFailed))
                return
            }
            graph = nil
        } else {
            guard let targets = targetSet(width: width, height: height, device: renderer.device) else { return }
            graph = targets
        }
        guard let ticket = submissions.reserve() else { return }
        var submitted = false
        defer { if !submitted { submissions.abandon(ticket) } }

        guard width > 0, height > 0,
              let snapshot = snapshotProvider(Float(width) / Float(height), frameIdentifier,
                                              CACurrentMediaTime() - startTime),
              !submissions.isClosed else {
            return
        }
        frameIdentifier &+= 1

        var sceneFrame: SceneSnapshotFrame?
        do {
            let frame = try renderer.beginFrame()
            sceneFrame = frame
            var decision: AdaptiveSceneResolution.Decision?
            if let adaptive {
                decision = try adaptive.controls.encode(adaptive.resolution, snapshot: snapshot,
                    view: viewIdentifier, output: output, frame: frame)
                resizeRetryGate.recordSuccess()
            } else if let targets = graph {
                let pass = targets.makeRenderPassDescriptor(atmosphere: snapshot.atmospheres[viewIdentifier],
                                                            fallback: MTLClearColorMake(0.035, 0.055, 0.085, 1))
                _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: viewIdentifier,
                                                 renderTargets: targets, pass: pass, frame: frame)
                try renderer.encodeResolve(renderTargets: targets, to: output, frame: frame)
            }
            var observation: NativeFrameDiagnosticCaptureSession.SnapshotObservation?
            var committedAt: Double?
            var handlerInstalled = false
            defer { observation?.finish(committedAt: committedAt, handlerInstalled: handlerInstalled) }
            if let drawable {
                if let decision, let capture = adaptive?.controls.capture {
                    // A provider may attach capture before the window has ever been key.
                    // Admission and focus must agree on the measured interval at its edges.
                    let requestedAt = CACurrentMediaTime()
                    if adaptive?.controls.display != nil,
                       view?.window?.isKeyWindow != true || view?.window?.occlusionState.contains(.visible) != true {
                        capture.recordMeasuredInterruption(atHostTime: requestedAt)
                    }
                    observation = capture.beginSnapshot(routeFrameID: snapshot.frameIdentifier, decision: decision,
                        drawableSize: SIMD2(drawable.texture.width, drawable.texture.height),
                        cpuStart: drawStart, requestedAt: requestedAt)
                    if let observation, let adaptive {
                        capture.snapshotSamples?.stage(observation.receipt, width: decision.input.x,
                                                       resolution: adaptive.resolution, frame: frame)
                    }
                    observation?.sampleResources(device: output.device)
                    observation?.observe(drawable)
                }
                if let load { drawable.addPresentedHandler { load.presented(at: $0.presentedTime) } }
                try frame.present(drawable)
            }
            guard try submissions.submit(ticket, committing: { try frame.submit() }) else { return }
            if observation != nil { committedAt = CACurrentMediaTime() }
            submitted = true
            if let decision { adaptive?.controls.submitted(decision) }
            // Register after submission. This frame rejects completion handlers while it is
            // unsubmitted, and an already-completed command invokes a later registration at once.
            let cpu = load == nil ? 0 : CACurrentMediaTime() - drawStart
            try frame.addCompletedHandler { [weak self, submissions, ticket, observation] status, _ in
                observation?.complete(status, start: frame.gpuStartTime, end: frame.gpuEndTime, at: CACurrentMediaTime())
                let acceptedFailure: Bool
                if status == .error {
                    acceptedFailure = submissions.failGPUCompletion(ticket)
                } else {
                    submissions.complete(ticket)
                    acceptedFailure = false
                }
                if let load, status == .completed {
                    load.record(cpu: cpu, gpuStart: frame.gpuStartTime, gpuEnd: frame.gpuEndTime)
                }
                guard acceptedFailure else { return }
                Task { @MainActor [weak self] in
                    self?.reportCommandFailure()
                }
            }
            handlerInstalled = true
        } catch {
            sceneFrame?.abandon()
            reportFrameFailure(.redactingFrameOperationError(error))
        }
    }

    func targetSet(width: Int, height: Int, device: any MTLDevice)
        -> SceneSnapshotRenderTargetSet? {
        guard !submissions.isClosed else { return nil }
        if targets?.width == width, targets?.height == height {
            resizeTiming.clear()
            return targets
        }
        let now = ProcessInfo.processInfo.systemUptime
        resizeTiming.begin(width: width, height: height, at: now)
        guard resizeRetryGate.shouldAttempt(width: width, height: height, now: failureClock()) else { return nil }

        // Wait without blocking AppKit. A retry proceeds only after every command using the old
        // generation has completed, bounding resize overlap to the old and new target sets.
        guard submissions.canAdmitTargetReplacement else { return nil }

        let allocationStart = ProcessInfo.processInfo.systemUptime
        do {
            let next = try SnapshotTargetRecovery.resize(current: &targets, width: width, height: height,
                                                         device: device, workingSet: workingSet,
                                                         submissionsDrained: submissions.canAdmitTargetReplacement)
            self.targets = next
            resizeRetryGate.recordSuccess()
            let now = ProcessInfo.processInfo.systemUptime
            let allocationMilliseconds = (now - allocationStart) * 1_000
            let resizeMilliseconds = resizeTiming.elapsedMilliseconds(
                width: width, height: height, at: now, fallback: allocationStart
            )
            resizeTiming.clear()
            print(String(format: "Graph targets %dx%d: %.3f ms extent-to-ready, %.3f ms allocation, %d logical / %d heap bytes, %d reserved / %d peak aggregate bytes",
                         width, height, resizeMilliseconds, allocationMilliseconds,
                         next.logicalByteCount, next.allocatedByteCount,
                         next.residencyBudget.reservedByteCount,
                         next.residencyBudget.peakReservedByteCount))
            return next
        } catch {
            resizeRetryGate.recordFailure(width: width, height: height, now: failureClock())
            reportFrameFailure(NativeFrameFailureReceipt(kind: .renderTargetAllocationFailed))
            return nil
        }
    }

    func reportCommandFailure() {
        guard submissions.hasGPUFailure else { return }
        reportFrameFailure(.init(kind: .gpuCommandCompletionFailed))
    }

    private func reportFrameFailure(_ receipt: NativeFrameFailureReceipt) {
        // A terminal command failure must surface exactly once even if the
        // most recent resize refusal was within the throttle interval.
        guard lastFailureReceipt?.kind != .gpuCommandCompletionFailed else { return }
        lastFailureReceipt = receipt
        if receipt.kind != .gpuCommandCompletionFailed {
            let now = failureClock()
            if let lastFailureReportAt, now - lastFailureReportAt < 1 { return }
            lastFailureReportAt = now
        }
        if let data = try? JSONEncoder().encode(receipt), let encoded = String(data: data, encoding: .utf8) {
            failureSink("Generic scene failure receipt: \(encoded)")
        } else {
            failureSink("Generic scene failure receipt: schemaVersion=1 kind=\(receipt.kind.rawValue)")
        }
    }
}
