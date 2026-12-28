import AegisCore
import AegisMetal
import AppKit
import Dispatch
import MetalKit
import QuartzCore

@MainActor
private final class StreetView: MTKView {
    private var down: Set<UInt16> = []
    private var interaction = false
    private var wantsReset = false
    private var manualMeshPreviewRequestTimes: [CFTimeInterval] = []
    private var droppedManualMeshPreviewRequests = false
    private var manualMeshPreviewEnabled = false
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 0, 1, 2, 13, 123...126: down.insert(event.keyCode)
        case 14: if !event.isARepeat { interaction = true }
        case 15: if !event.isARepeat { wantsReset = true }
        case 96 where manualMeshPreviewEnabled:
            if !event.isARepeat {
                if manualMeshPreviewRequestTimes.count < ManualMeshPreviewReceiptTracker.maximumPendingRequests {
                    manualMeshPreviewRequestTimes.append(CACurrentMediaTime())
                } else {
                    droppedManualMeshPreviewRequests = true
                }
            }
        case 96: super.keyDown(with: event)
        case 53: window?.close()
        default: super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if down.remove(event.keyCode) == nil { super.keyUp(with: event) }
    }

    override func resignFirstResponder() -> Bool {
        clearInput()
        return super.resignFirstResponder()
    }

    func clearInput() {
        down.removeAll(keepingCapacity: true)
        interaction = false
        wantsReset = false
        manualMeshPreviewRequestTimes.removeAll(keepingCapacity: true)
        droppedManualMeshPreviewRequests = false
    }

    func enableManualMeshPreview() { manualMeshPreviewEnabled = true }

    func takeInput() -> (Controls, Bool, [CFTimeInterval], Bool) {
        let throttle = (down.contains(13) || down.contains(126) ? 1 : 0)
            - (down.contains(1) || down.contains(125) ? 1 : 0)
        let steer = (down.contains(2) || down.contains(124) ? 1 : 0)
            - (down.contains(0) || down.contains(123) ? 1 : 0)
        let input = Controls(throttle: Float(throttle), steer: Float(steer), interact: interaction)
        let reset = wantsReset
        let manualMeshPreviewRequestTimes = self.manualMeshPreviewRequestTimes
        let droppedManualMeshPreviewRequests = self.droppedManualMeshPreviewRequests
        interaction = false
        wantsReset = false
        self.manualMeshPreviewRequestTimes.removeAll(keepingCapacity: true)
        self.droppedManualMeshPreviewRequests = false
        return (input, reset, manualMeshPreviewRequestTimes, droppedManualMeshPreviewRequests)
    }
}

// Time between committed submissions, including draw callbacks skipped for resource pressure.
struct CameraSubmissionClock {
    private var submitted: CFTimeInterval?
    func elapsed(at now: CFTimeInterval) -> Float { Float(max(0, now - (submitted ?? now))) }
    mutating func commit(at now: CFTimeInterval) { submitted = now }
    mutating func reset() { submitted = nil }
}

@MainActor
private final class Driver: NSObject, MTKViewDelegate {
    private var completedStreetTick: UInt64? = 0
    private var isPreparingFrame = false
    private var checkpointAdmissionOpen = true
    private var checkpointPublication: EngineJobHandle<Void>?
    private let rendererHandle: EngineResourceHandle<StreetRenderer>
    private let runtime: EngineRuntime
    private let title: String
    private let presentation: NativeStreetPresentation?
    private var displayedStage: String?
    var inspectDrawable: ((CAMetalDrawable, any MTLCommandBuffer, PresentationIntervals.RenderPath, UInt64?) -> Void)?
    weak var probe: WindowProbe?
    private var simulation: StreetSimulation?
    private var restoredFramePending = false
    private let explicitSession: NativeStreetSceneSession?
    private let meshStream: NativeStreetMeshStream?
    private let diagnosticCapture: NativeFrameDiagnosticCaptureSession?
    private var lastFrame = CACurrentMediaTime()
    var cadenceController: NativeCadenceController?
    private let passEncoder: NativeStreetPassEncoder
    private let lifecycle: NativeHostLifecycle
    private var submissions: NativeFrameSubmissions { lifecycle.submissions }
    private var submissionClock = CameraSubmissionClock()
    private var lastDriving: Bool?
    private var lastStatus: StreetCameraStatus?
    private var nextShutdownReport: CFTimeInterval = 0
    private var shutdownReportInterval: CFTimeInterval = 1
    private var manualPreviewReceipts = ManualMeshPreviewReceiptTracker()
    var cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)?
    var cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)?

    init(renderer: StreetRenderer, rendererHandle: EngineResourceHandle<StreetRenderer>, runtime: EngineRuntime,
         layout: StreetLayout, title: String, presentation: NativeStreetPresentation?,
         colorPath: NativeStreetColorPath, explicitScene: NativeStreetScene?) throws {
        self.rendererHandle = rendererHandle
        self.runtime = runtime
        lifecycle = NativeHostLifecycle(runtime: runtime)
        passEncoder = try NativeStreetPassEncoder(path: colorPath, device: renderer.device, queue: renderer.queue,
                                                  enableTemporalReference: explicitScene?.temporalReferenceEnabled == true)
        self.title = title
        self.presentation = presentation
        explicitSession = explicitScene.map { NativeStreetSceneSession(scene: $0) }
        diagnosticCapture = explicitScene?.diagnosticCapture
        if let explicitScene,
           explicitScene.meshStreaming != nil || explicitScene.manualMeshPreview != nil {
            meshStream = try NativeStreetMeshStream(renderer: renderer, layout: layout, table: explicitScene.meshTable,
                                                    streaming: explicitScene.meshStreaming,
                                                    manualPreview: explicitScene.manualMeshPreview)
        } else {
            meshStream = nil
        }
        if explicitScene == nil {
            guard var simulation = StreetSimulation(layout: layout, runtime: runtime) else {
                throw EngineRuntimeError.invalidState(operation: .advanceClock, currentState: runtime.state)
            }
            if let checkpoint = presentation?.initialCheckpoint {
                try simulation.restoreCheckpoint(checkpoint.data, contentID: checkpoint.contentID, tick: checkpoint.tick)
                restoredFramePending = true
                completedStreetTick = checkpoint.tick
            }
            self.simulation = simulation
        } else {
            simulation = nil
        }
    }

    var renderer: StreetRenderer? { rendererHandle.resource }
    var replayDrawDiagnostics: NativeReplayDrawDiagnostics? { explicitSession?.replayDrawDiagnostics }

    var lifecycleSubmissions: NativeFrameSubmissions { submissions }

    func closeFrameAdmission() { submissions.close() }

    func closeRuntimeAdmission() {
        checkpointAdmissionOpen = false
        lifecycle.stopAdmission()
    }

    private func shutdownReady() -> Bool {
        guard !isPreparingFrame, submissions.metrics.pendingCount == 0,
              checkpointPublication == nil || checkpointPublication?.outcome != nil else { return false }
        guard runtime.shutdown().completed else { return false }
        lifecycle.observeShutdown(.stopped, wait: .drained)
        lifecycle.reportShutdownObservation()
        return true
    }

    func stopSubmissions(onStopped: @escaping @MainActor () -> Void = {}) {
        closeRuntimeAdmission()
        // Preserve the synchronous fast path for an idle session. Pending GPU
        // frames and non-cooperative jobs retain this driver and its owners.
        if shutdownReady() { onStopped(); return }
        // AppKit can be running a nested event loop while the main dispatch
        // queue is occupied. Poll on its common modes so retirement can finish.
        nextShutdownReport = CACurrentMediaTime() + shutdownReportInterval
        let timer = Timer(timeInterval: 0.1, repeats: true) { [self] timer in
            let stopped = MainActor.assumeIsolated {
                let pending = submissions.metrics.pendingCount
                if shutdownReady() { return true }
                let now = CACurrentMediaTime()
                if now >= nextShutdownReport {
                    if pending > 0 {
                        lifecycle.observeShutdown(.frames)
                        print("Street shutdown waiting for \(pending) GPU frame(s).")
                    } else if isPreparingFrame {
                        lifecycle.observeShutdown(.frameCallback)
                        print("Street shutdown waiting for a frame callback to return.")
                    } else if checkpointPublication != nil && checkpointPublication?.outcome == nil {
                        lifecycle.observeShutdown(.checkpoint)
                        print("Street shutdown waiting for a checkpoint publication.")
                    } else {
                        lifecycle.observeShutdown(.jobs)
                        print("Street shutdown waiting for \(runtime.jobMetrics?.runningJobCount ?? 0) job(s) or lifecycle retirement.")
                    }
                    lifecycle.reportShutdownObservation()
                    shutdownReportInterval = min(shutdownReportInterval * 2, 30)
                    nextShutdownReport = now + shutdownReportInterval
                }
                return false
            }
            if stopped {
                timer.invalidate()
                MainActor.assumeIsolated { onStopped() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        cadenceController?.drawableResized()
        diagnosticCapture?.recordReplayDrawableSize(size, atHostTime: CACurrentMediaTime())
        passEncoder.resetTemporalHistory()
    }
    private func frameInput(for view: StreetView) -> NativeStreetFrameInput? {
        guard !isPreparingFrame else { return nil }
        let now = CACurrentMediaTime()
        let dt = now - lastFrame
        lastFrame = now
        return frameInput(elapsed: dt, takeInput: { view.takeInput() }, setTitle: { view.window?.title = $0 })
    }

    func frameInput(elapsed dt: CFTimeInterval,
                    takeInput: () -> (Controls, Bool, [CFTimeInterval], Bool),
                    setTitle: (String) -> Void) -> NativeStreetFrameInput? {
        guard !isPreparingFrame, !submissions.isClosed else { return nil }
        isPreparingFrame = true
        defer { isPreparingFrame = false }
        guard let renderer = rendererHandle.resource else { return nil }
        if restoredFramePending, let simulation {
            restoredFramePending = false
            let frame = gameplayFrame(simulation.snapshot, renderer: renderer, setTitle: setTitle)
            captureCheckpoint(simulation)
            return frame
        }
        let (input, restart, manualPreviewRequestTimes, droppedManualPreviewRequests) = takeInput()
        guard !submissions.isClosed else { return nil }
        for requestedAt in manualPreviewRequestTimes {
            if let request = manualPreviewReceipts.enqueueRequest(at: requestedAt) {
                print("Manual asset preview request #\(request.id.rawValue) received from F5.")
            } else {
                print("Manual asset preview request was not queued because the bounded receipt queue is full.")
            }
        }
        if droppedManualPreviewRequests {
            print("One or more F5 preview requests were dropped because the bounded input queue was full.")
        }
        if restart {
            passEncoder.resetExposure()
            passEncoder.resetTemporalHistory()
        }
        if let explicitSession {
            let sample = NativeStreetSceneInput(elapsedSeconds: dt, horizontal: input.steer,
                                                vertical: input.throttle, action: input.interact, reset: restart)
            let (frame, result) = explicitSession.advanceFrame(liveInput: sample, meshStream: meshStream)
            if result == .rejectedResource { probe?.record(.invalidSceneUpdate) }
            return frame
        }
        guard var simulation else { return nil }
        if restart {
            guard let restarted = StreetSimulation(layout: simulation.layout, runtime: runtime) else { return nil }
            simulation = restarted
            completedStreetTick = 0
            presentation?.reset()
            renderer.resetCamera()
            submissionClock.reset()
            lastDriving = nil
        }
        simulation.advance(elapsed: dt, controls: input) { scene in
            if let tick = completedStreetTick {
                completedStreetTick = tick == .max ? nil : tick + 1
            }
            presentation?.onStep?(scene)
        }
        // Clear one-shot buttons even if two independent presses arrive on adjacent render frames.
        simulation.advance(elapsed: 0, controls: Controls())
        self.simulation = simulation
        let frame = gameplayFrame(simulation.snapshot, renderer: renderer, setTitle: setTitle)
        captureCheckpoint(simulation)
        return frame
    }

    private func captureCheckpoint(_ simulation: StreetSimulation) {
        guard checkpointAdmissionOpen, !submissions.isClosed else { return }
        if let pending = checkpointPublication {
            guard pending.outcome != nil else { return }
            checkpointPublication = nil
        }
        guard let capture = presentation?.checkpointCapture, capture.requested(simulation.snapshot),
              checkpointAdmissionOpen, !submissions.isClosed else { return }
        guard let tick = completedStreetTick else {
            checkpointPublication = capture.publish(.failure(.tickOverflow)); return
        }
        do {
            let data = try simulation.checkpoint(contentID: capture.contentID, tick: tick)
            checkpointPublication = capture.publish(.success(.init(data: data, tick: tick, snapshot: simulation.snapshot)))
        } catch {
            checkpointPublication = capture.publish(.failure(.invalidSimulation))
        }
    }

    private func gameplayFrame(_ scene: SceneSnapshot, renderer: StreetRenderer,
                               setTitle: (String) -> Void) -> NativeStreetFrameInput {
        if let lastDriving, lastDriving != scene.driving {
            renderer.resetCamera()
            submissionClock.reset()
            passEncoder.resetExposure()
        }
        lastDriving = scene.driving
        let stage = presentation?.update(scene) ?? (scene.goalReached ? "Route complete • R to replay" :
            (scene.driving ? "Drive to the green road markers" : "Walk to the car and press E"))
        if stage != displayedStage {
            setTitle("\(title)   |   \(stage)   |   WASD / arrows · E enter/exit")
            displayedStage = stage
        }
        return presentation?.frame(scene) ?? .gameplay(scene)
    }

    func draw(in view: MTKView) {
        guard !isPreparingFrame, let view = view as? StreetView, let renderer = rendererHandle.resource else { return }
        cadenceController?.apply(to: view)
        let load = cadenceController?.window
        let drawStart = load == nil ? 0 : CACurrentMediaTime()
        let captureCPUStart = diagnosticCapture.map { _ in CACurrentMediaTime() }
        probe?.record(.draw)
        var rendered = false
        defer { if !rendered { passEncoder.resetTemporalHistory() } }
        guard let input = frameInput(for: view) else { return }
        // Capture the owner alongside the frame, before callbacks can advance another view.
        let submittedSector = explicitSession?.activeSector
        defer {
            if let captureCPUStart {
                explicitSession?.recordReplayDraw(atHostTime: captureCPUStart,
                                                  submittedTaggedFrame: rendered && input.routeFrameID != nil)
            }
        }
        let drawableSize = view.drawableSize
        guard drawableSize.width.isFinite, drawableSize.height.isFinite,
              drawableSize.width > 0, drawableSize.height > 0 else { probe?.record(.invalidSize); return }
        guard meshStream?.canSubmit() ?? true, let ticket = submissions.reserve() else {
            probe?.record(.noSlot)
            return
        }
        if let request = manualPreviewReceipts.nextRequest {
            let result = meshStream?.previewStagedMeshes() ?? .disabled
            switch result {
            case .waitingForRetirement:
                break
            case .disabled:
                _ = manualPreviewReceipts.finishRequest(request.id)
                print("Manual asset preview request #\(request.id.rawValue) is not enabled for this scene.")
            case .unchanged:
                _ = manualPreviewReceipts.finishRequest(request.id)
                print("Manual asset preview request #\(request.id.rawValue) found no changed mesh; the current scene remains active.")
            case let .adopted(handle, logicalBytes, maximumLogicalBytes, stageAndUploadMilliseconds):
                let tracked = manualPreviewReceipts.adopt(request.id, handle: handle.rawValue,
                    stagedAt: CACurrentMediaTime(), stageAndUploadMilliseconds: stageAndUploadMilliseconds)
                print("Manual asset preview request #\(request.id.rawValue) adopted handle \(handle.rawValue) "
                      + "at a frame boundary; stage/upload \(stageAndUploadMilliseconds) ms; logical mesh bytes "
                      + "\(logicalBytes)/\(maximumLogicalBytes).")
                if tracked {
                    print("Manual asset preview request #\(request.id.rawValue) is awaiting a positive first-presentation timestamp.")
                } else {
                    print("Manual asset preview request #\(request.id.rawValue) was adopted, but its presentation receipt "
                          + "could not be retained within the timing limits.")
                }
            case let .rejected(reason):
                _ = manualPreviewReceipts.finishRequest(request.id)
                print("Manual asset preview request #\(request.id.rawValue) rejected: \(reason). The last good scene remains active.")
            }
        }
        var submitted = false
        defer { if !submitted { submissions.abandon(ticket) } }
        guard let pass = view.currentRenderPassDescriptor else {
            probe?.record(.noRenderPass); return
        }
        guard let drawable = view.currentDrawable else {
            probe?.record(.noDrawable); return
        }
        guard let frame = NativeStreetFrameAttachments(pass: pass, drawableTexture: drawable.texture,
                                                       device: renderer.device) else {
            probe?.record(.invalidAttachments); return
        }
        guard let command = renderer.queue.makeCommandBuffer() else {
            probe?.record(.noCommand); return
        }
        var committed = false
        defer {
            if !committed {
                passEncoder.abandonUnsubmitted(command)
                renderer.abandonUnsubmittedSkin(command)
            }
        }
        let outcome = passEncoder.encode(renderer: renderer, input: input, frame: frame, slot: ticket.slot,
                                         command: command, elapsed: submissionClock.elapsed(at: CACurrentMediaTime()))
        if let diagnostic = renderer.cameraDiagnostic, !diagnostic.rejections.isEmpty || diagnostic.hold != nil {
            cameraDiagnosticCaptured?(diagnostic)
        }
        if renderer.cameraStatus != lastStatus {
            lastStatus = renderer.cameraStatus
            cameraStatusChanged?(renderer.cameraStatus)
        }
        if outcome != .scene { probe?.record(.encodingFailed) }
        guard outcome != .rejected else { return }
        // An application callback above can synchronously stop this driver. Promote the
        // reservation only after callbacks finish, immediately before submission.
        guard submissions.submit(ticket) else {
            // A reentrant close invalidates this reservation. Drop the command
            // and release any unsubmitted skin slot before returning.
            return
        }
        do {
            try meshStream?.trackSubmission(command, retaining: submittedSector, encodedScene: outcome == .scene)
        } catch {
            submissions.complete(ticket)
            probe?.record(.encodingFailed)
            return
        }
        submitted = true
        let cpu = load == nil ? 0 : CACurrentMediaTime() - drawStart
        if let load, outcome == .scene {
            drawable.addPresentedHandler { load.presented(at: $0.presentedTime) }
        }
        command.addCompletedHandler { [submissions] buffer in
            if buffer.status == .error {
                if submissions.failGPUCompletion(ticket) {
                    print("Street Metal command failed; frame admission stopped. Restart the session to recover.")
                }
            } else {
                submissions.complete(ticket)
            }
            if let load, buffer.status == .completed, outcome == .scene {
                load.record(cpu: cpu, gpuStart: buffer.gpuStartTime, gpuEnd: buffer.gpuEndTime)
            }
        }
        if let trackedProbe = probe {
            command.addCompletedHandler { [weak trackedProbe] buffer in
                let event: WindowProbeDiagnostics.Event
                switch buffer.status {
                case .completed: event = .gpuCompleted
                case .error: event = .gpuFailed
                default: event = .gpuOther
                }
                Task { @MainActor [weak trackedProbe] in trackedProbe?.record(event) }
            }
        }
        var previewPresentationAttempts: [ManualMeshPreviewReceiptTracker.PresentationAttempt] = []
        if outcome == .scene {
            let path: PresentationIntervals.RenderPath = passEncoder.usesTemporalReference
                ? .temporal(paired: passEncoder.usedTemporalPreviousFrame) : .currentOnly
            inspectDrawable?(drawable, command, path, input.routeFrameID)
            let prepared = manualPreviewReceipts.preparePresentationAttempts()
            previewPresentationAttempts = prepared.attempts
            for result in prepared.results { recordManualPreviewResult(result) }
            observeManualPreviewAttempts(previewPresentationAttempts, drawable: drawable)
        }
        func commitFrame() -> CFTimeInterval {
            if outcome == .scene { command.present(drawable) }
            let startedAt = CACurrentMediaTime()
            command.commit()
            return startedAt
        }
        let commitStartedAt: CFTimeInterval
        if outcome == .scene, let diagnosticCapture, let captureCPUStart {
            let size = NativeFrameDiagnosticCaptureSession.Dimensions(width: frame.output.width, height: frame.output.height)
            commitStartedAt = diagnosticCapture.submitReplayFrame(routeFrameID: input.routeFrameID,
                cpuStartSeconds: captureCPUStart, drawableSize: size, schedule: replayDrawDiagnostics,
                now: CACurrentMediaTime,
                register: { diagnosticCapture.observe(drawable, commandBuffer: command, frame: $0) }, commit: commitFrame)
        } else {
            commitStartedAt = commitFrame()
        }
        committed = true
        if outcome == .scene {
            rendered = true
            probe?.record(.submitted)
            let committedAt = CACurrentMediaTime()
            submissionClock.commit(at: committedAt)
            manualPreviewReceipts.commandCommitted(previewPresentationAttempts, at: committedAt,
                                                  earliestPresentationBound: commitStartedAt)
        } else {
            probe?.record(.workOnlySubmitted)
        }
    }

    private func observeManualPreviewAttempts(
        _ attempts: [ManualMeshPreviewReceiptTracker.PresentationAttempt],
        drawable: CAMetalDrawable
    ) {
        guard !attempts.isEmpty else { return }
        for attempt in attempts {
            drawable.addPresentedHandler { [weak self] presentedDrawable in
                let timestamp = presentedDrawable.presentedTime
                Task { @MainActor [weak self] in
                    self?.recordManualPreviewPresentation(attempt, timestamp: timestamp)
                }
            }
        }
    }

    private func recordManualPreviewPresentation(
        _ attempt: ManualMeshPreviewReceiptTracker.PresentationAttempt, timestamp: Double
    ) {
        if timestamp == 0 {
            print("Manual asset preview request #\(attempt.requestID.rawValue) drawable was not presented or was dropped; "
                  + "the request remains eligible for a later drawable.")
        }
        recordManualPreviewResult(manualPreviewReceipts.recordPresentation(for: attempt, at: timestamp))
    }

    private func recordManualPreviewResult(_ result: ManualMeshPreviewReceiptTracker.PresentationResult) {
        switch result {
        case let .presented(receipt):
            print("Manual asset preview receipt #\(receipt.requestID.rawValue) handle \(receipt.handle): "
                  + "request-to-stage \(receipt.requestToStageMilliseconds) ms; "
                  + "stage/upload \(receipt.stageAndUploadMilliseconds) ms; "
                      + "request-to-scene-command-commit \(receipt.requestToSceneCommandCommitMilliseconds) ms; "
                  + "request-to-first-presentation \(receipt.requestToFirstPresentationMilliseconds) ms "
                      + "(\(receipt.sceneCommandCommitToPresentationMilliseconds) ms after that command commit).")
        case let .presentationTimingUnavailable(requestID, handle):
            print("Manual asset preview request #\(requestID.rawValue) handle \(handle) could not "
                  + "establish a reliable first-presentation timestamp from the tracked drawable callbacks.")
        case let .observationGap(requestID, handle):
            print("Manual asset preview request #\(requestID.rawValue) handle \(handle) was adopted, "
                  + "but the bounded drawable-observation limit was reached before its first presentation "
                  + "could be confirmed. No first-presentation timing is reported.")
        case .ignored:
            break
        }
    }
}

package enum NativeReplayCaptureCloseout: Sendable {
    case complete(NativeFrameDiagnosticCaptureSession.Report)
    case incomplete(NativeFrameDiagnosticCaptureSession.Report)
    case interrupted(Interruption)

    package enum Interruption: String, Sendable {
        case displayBindingChanged, windowOccluded, windowClosed, quitRequested
        case closeoutUnavailable, drainTimedOut, finalizationConflict, loopEnded
    }
}

/// Owns the result of one opt-in window run. Interruption cannot be replaced by a late report.
@MainActor
final class NativeReplayCaptureRun {
    private let stopLoop: @MainActor () -> Void
    private var closing = false
    private(set) var result: NativeReplayCaptureCloseout?

    init(stopLoop: @escaping @MainActor () -> Void) {
        self.stopLoop = stopLoop
    }

    func closeWith(_ closeout: @MainActor () async -> NativeReplayCaptureCloseout?) async {
        guard result == nil, !closing, !Task.isCancelled else { return }
        closing = true
        let outcome = await closeout()
        guard !Task.isCancelled else { return }
        finish(outcome ?? .interrupted(.closeoutUnavailable))
    }

    func interrupt(_ reason: NativeReplayCaptureCloseout.Interruption) { finish(.interrupted(reason)) }

    private func finish(_ outcome: NativeReplayCaptureCloseout) {
        guard result == nil else { return }
        result = outcome
        stopLoop()
    }
}

@MainActor
final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let layout: StreetLayout
    private let decoration: SceneMesh?
    private let pointLight: ScenePointLight?
    private let title: String
    private let presentation: NativeStreetPresentation?
    private var view: StreetView?
    private var window: NSWindow?
    private let session = RuntimeSession<Driver>()
    private let probe: WindowProbe?
    private var presentationCapture: NativePresentationCapture?
    private let intervalsURL: URL?
    private let frameRate: NativeStreetFrameRate
    var adaptiveCadence: NativeCadenceController?
    private let colorPath: NativeStreetColorPath
    private let explicitScene: NativeStreetScene?
    private let cameraOccluders: CameraOccluders
    private let cameraContinuity: StreetCameraContinuityOptions?
    private let instancedMaterials: StreetInstancedMaterials?
    private let frontageMaterial: StreetFrontageMaterial?
    private let directionalShadow: StreetDirectionalShadow?
    private let environment: StreetEnvironment?
    private let diffuseProbe: StreetDiffuseEnvironmentProbe?
    private let staticFrustumCulling: Bool
    private let filterStreetGrain: Bool
    private let cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)?
    private let cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)?
    private let startupDevice: (any MTLDevice)?
    private var didAttemptStartup = false
    private var drainingReplayCapture = false
    private var retiringSessions = 0
    private var terminationPending = false
    private var terminationReplyScheduled = false
    private var terminationComplete = false
    var terminationReply: @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    var replayCaptureRun: NativeReplayCaptureRun?
    var replayWindow: NativeReplayWindow?
    private(set) var startupFailure: NativeHostStartupFailure?

    // Internal observability for native lifecycle diagnostics.
    var lifecycleSubmissions: NativeFrameSubmissions? { session.resource?.lifecycleSubmissions }
    var lifecycleRenderer: StreetRenderer? { session.resource?.renderer }
    func lifecycleFrameInput(elapsed: CFTimeInterval,
                             takeInput: () -> (Controls, Bool, [CFTimeInterval], Bool)) -> NativeStreetFrameInput? {
        session.resource?.frameInput(elapsed: elapsed, takeInput: takeInput, setTitle: { _ in })
    }

    init(layout: StreetLayout, title: String, presentation: NativeStreetPresentation?, decoration: SceneMesh?,
         pointLight: ScenePointLight?, probe: WindowProbe? = nil, intervalsURL: URL? = nil,
         frameRate: NativeStreetFrameRate = .thirty, cameraOccluders: CameraOccluders = .empty,
         cameraContinuity: StreetCameraContinuityOptions? = nil,
         instancedMaterials: StreetInstancedMaterials? = nil,
         frontageMaterial: StreetFrontageMaterial? = nil,
         directionalShadow: StreetDirectionalShadow? = nil,
         environment: StreetEnvironment? = nil,
         diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
         staticFrustumCulling: Bool = false, filterStreetGrain: Bool = false,
         colorPath: NativeStreetColorPath = .directSDR,
         explicitScene: NativeStreetScene? = nil,
         cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)? = nil,
         cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)? = nil,
         startupDevice: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) {
        self.probe = probe
        self.frameRate = frameRate
        self.colorPath = colorPath
        self.explicitScene = explicitScene
        self.cameraOccluders = cameraOccluders
        self.cameraContinuity = cameraContinuity
        self.instancedMaterials = instancedMaterials
        self.frontageMaterial = frontageMaterial
        self.directionalShadow = directionalShadow
        self.environment = environment
        self.diffuseProbe = diffuseProbe
        self.staticFrustumCulling = staticFrustumCulling
        self.filterStreetGrain = filterStreetGrain
        self.cameraDiagnosticCaptured = cameraDiagnosticCaptured
        self.cameraStatusChanged = cameraStatusChanged
        self.startupDevice = startupDevice
        self.intervalsURL = intervalsURL
        self.layout = layout
        self.decoration = decoration
        self.pointLight = pointLight
        self.title = title
        self.presentation = presentation
    }

    // Shared by the real native launch and offscreen host integration checks.
    func makeRenderer(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws -> StreetRenderer {
        guard explicitScene == nil || (presentation?.initialCheckpoint == nil && presentation?.checkpointCapture == nil) else {
            throw RenderError.badCommand("A street checkpoint requires the simulation scene")
        }
        if let initial = presentation?.initialCheckpoint, let capture = presentation?.checkpointCapture,
           initial.contentID != capture.contentID {
            throw RenderError.badCommand("Street checkpoint content identities must match")
        }
        if let actors = presentation?.actorMeshes, explicitScene != nil || actors.streetActors == nil {
            throw RenderError.badCommand("Bind both street actors and use the simulation scene")
        }
        if let skin = presentation?.pedestrianSkin, skin.framesInFlight != NativeFrameSubmissions.capacity {
            throw RenderError.badCommand("Pedestrian skin must cover the native frame slots")
        }
        let meshTable = explicitScene.map { scene in
            scene.meshStreaming == nil && scene.manualMeshPreview == nil
                ? scene.meshTable : scene.meshTable.enablingOffscreenReplacement()
        } ?? presentation?.actorMeshes
        return try StreetRenderer(device: device, color: colorPath.sceneFormat, layout: layout, decoration: decoration,
                           pointLight: pointLight, cameraOccluders: cameraOccluders,
                           cameraContinuity: cameraContinuity, instancedMaterials: instancedMaterials,
                           frontageMaterial: frontageMaterial, directionalShadow: directionalShadow,
                           environment: environment, diffuseProbe: diffuseProbe,
                           staticFrustumCulling: staticFrustumCulling, filterStreetGrain: filterStreetGrain, meshTable: meshTable,
                           skin: explicitScene?.skin ?? presentation?.pedestrianSkin)
    }

    /// The native window and headless tests use the same startup and resource ownership.
    @discardableResult
    func startSession(
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
        runtimeFactory: () throws -> EngineRuntime = { EngineRuntime(configuration: .nativeLab) }
    ) throws -> StreetRenderer {
        guard !terminationPending && !terminationComplete else {
            throw NativeHostStartupFailure(stage: .hostSetup,
                underlyingError: RenderError.badCommand("Application termination is in progress"))
        }
        let coordinator: Driver
        do {
            coordinator = try session.start {
                let runtime = try runtimeFactory()
                do {
                    try runtime.start()
                } catch {
                    _ = runtime.shutdown()
                    throw NativeHostStartupFailure(stage: .subsystemStartup, underlyingError: error)
                }
                do {
                    let renderer: StreetRenderer
                    do {
                        renderer = try makeRenderer(device: device)
                    } catch {
                        throw NativeHostStartupFailure(stage: .rendererCreation, underlyingError: error)
                    }
                    let handle = try retainNativeHostResource(renderer, in: runtime)
                    let coordinator: Driver
                    do {
                        coordinator = try Driver(renderer: renderer, rendererHandle: handle, runtime: runtime,
                                                 layout: layout, title: title, presentation: presentation,
                                                 colorPath: colorPath, explicitScene: explicitScene)
                    } catch {
                        throw NativeHostStartupFailure(stage: .hostSetup, underlyingError: error)
                    }
                    coordinator.cameraDiagnosticCaptured = cameraDiagnosticCaptured
                    coordinator.cameraStatusChanged = cameraStatusChanged
                    coordinator.probe = probe
                    coordinator.cadenceController = adaptiveCadence
                    return coordinator
                } catch {
                    _ = runtime.shutdown()
                    throw error
                }
            }
        } catch {
            finishTerminationIfReady()
            throw error
        }
        if terminationPending {
            stopSession()
            throw NativeHostStartupFailure(stage: .hostSetup,
                underlyingError: RenderError.badCommand("Application termination is in progress"))
        }
        guard let renderer = coordinator.renderer else {
            stopSession()
            throw NativeHostStartupFailure(
                stage: .resourceRegistration,
                underlyingError: EngineRuntimeError.invalidState(operation: .retainResource, currentState: .stopped)
            )
        }
        return renderer
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !didAttemptStartup else { return }
        didAttemptStartup = true
        do {
            let renderer = try startSession(device: startupDevice)
            guard let coordinator = session.resource else { return }
            let size = replayWindow?.points ?? CGSize(width: 1200, height: 760)
            let scene = StreetView(frame: NSRect(origin: .zero, size: size), device: renderer.device)
            if replayWindow != nil { scene.isPaused = true }
            if explicitScene?.manualMeshPreview != nil { scene.enableManualMeshPreview() }
            scene.colorPixelFormat = .bgra8Unorm_srgb
            if explicitScene?.diagnosticCapture?.requiresReadableDrawable == true {
                guard colorPath == .directSDR else { throw RenderError.badCommand("Direct SDR observation requires direct output") }
                scene.framebufferOnly = false
            }
            scene.depthStencilPixelFormat = StreetRenderer.depthFormat
            scene.clearColor = StreetRenderer.sky
            scene.preferredFramesPerSecond = frameRate.rawValue
            scene.delegate = coordinator
            let w: NSWindow
            if let replayWindow {
                w = try replayWindow.attach(scene)
            } else {
                w = NSWindow(contentRect: scene.frame, styleMask: [.titled,.closable,.resizable,.miniaturizable],
                             backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                w.minSize = NSSize(width: 640, height: 400)
                w.center()
                w.contentView = scene
            }
            w.title = title
            w.delegate = self
            view = scene
            window = w
            adaptiveCadence?.apply(to: scene)
            if intervalsURL != nil {
                presentationCapture = NativePresentationCapture(device: renderer.device)
            }
            if presentationCapture != nil || probe != nil {
                coordinator.inspectDrawable = { [weak probe, presentationCapture] drawable, command, path, routeFrameID in
                    presentationCapture?.observe(drawable, renderPath: path)
                    probe?.observe(drawable, command: command, routeFrameID: routeFrameID)
                }
            }
            if let probe {
                probe.surface = { [weak scene] in
                    guard let scene, let window = scene.window, window.isVisible,
                          window.occlusionState.contains(.visible), let screen = window.screen,
                          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                          CGDisplayIsActive(number.uint32Value) != 0,
                          let mode = CGDisplayCopyDisplayMode(number.uint32Value), mode.isUsableForDesktopGUI(),
                          scene.drawableSize == scene.convertToBacking(scene.bounds).size,
                          screen.frame.contains(window.convertToScreen(scene.convert(scene.bounds, to: nil))),
                          let width = Int(exactly: scene.drawableSize.width),
                          let height = Int(exactly: scene.drawableSize.height) else { return nil }
                    return .init(displayID: number.uint32Value, modeWidth: mode.pixelWidth, modeHeight: mode.pixelHeight,
                                 width: width, height: height, hz: mode.refreshRate, scale: window.backingScaleFactor)
                }
                w.orderBack(nil)
            } else {
                w.makeKeyAndOrderFront(nil)
                w.makeFirstResponder(scene)
                NSApp.activate(ignoringOtherApps: true)
                if let replayWindow {
                    try replayWindow.validate(scene)
                    scene.isPaused = false
                }
            }
            reportPresentationCapabilities()
        } catch {
            stopSession()
            if let probe {
                probe.finish(.failure((error as? NativeHostStartupFailure)?.underlyingError ?? error))
                return
            }
            startupFailure = error as? NativeHostStartupFailure
                ?? NativeHostStartupFailure(stage: .hostSetup, underlyingError: error)
        }
    }

    func windowDidResignKey(_ notification: Notification) { view?.clearInput(); resetCadence(apply: false) }
    func windowDidBecomeKey(_ notification: Notification) { resetCadence() }
    private func checkReplayBinding() {
        guard let replayWindow, let view, !drainingReplayCapture else { return }
        do { try replayWindow.validate(view) } catch { replayCaptureRun?.interrupt(.displayBindingChanged) }
    }

    func windowDidChangeBackingProperties(_ notification: Notification) { checkReplayBinding(); resetCadence() }
    func applicationDidChangeScreenParameters(_ notification: Notification) { checkReplayBinding(); resetCadence() }
    private func resetCadence(apply: Bool = true) {
        adaptiveCadence?.invalidate()
        if apply, let view { adaptiveCadence?.apply(to: view) }
    }
    func windowDidEnterFullScreen(_ notification: Notification) { checkReplayBinding(); resetCadence() }
    func windowDidExitFullScreen(_ notification: Notification) { checkReplayBinding(); resetCadence() }
    func windowDidDeminiaturize(_ notification: Notification) { checkReplayBinding(); resetCadence() }
    func windowDidMove(_ notification: Notification) { checkReplayBinding() }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window?.occlusionState.contains(.visible) != true { resetCadence(apply: false) }
        guard let window, replayWindow != nil, !drainingReplayCapture,
              !window.occlusionState.contains(.visible) else { return }
        replayCaptureRun?.interrupt(.windowOccluded)
    }
    func windowDidChangeScreen(_ notification: Notification) {
        checkReplayBinding()
        resetCadence()
        reportPresentationCapabilities()
    }
    func windowDidMiniaturize(_ notification: Notification) {
        resetCadence(apply: false)
        // A late presentation can settle a pending frame but cannot restore a continuous visible run.
        guard let capture = explicitScene?.diagnosticCapture, session.resource != nil, !drainingReplayCapture else { return }
        capture.recordSegmentBreak()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !drainingReplayCapture }
    func windowWillClose(_ notification: Notification) {
        session.resource?.closeRuntimeAdmission()
        reportSaveIntervals()
        replayCaptureRun?.interrupt(.windowClosed)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let replayCaptureRun {
            if !drainingReplayCapture { replayCaptureRun.interrupt(.quitRequested) }
            return .terminateCancel
        }
        if terminationComplete { return .terminateNow }
        if terminationPending { return .terminateLater }
        guard session.phase != .idle || retiringSessions > 0 else { return .terminateNow }
        terminationPending = true
        session.resource?.closeRuntimeAdmission()
        reportSaveIntervals()
        stopSession()
        finishTerminationIfReady()
        return .terminateLater
    }

    private func finishTerminationIfReady() {
        guard terminationPending, !terminationReplyScheduled, session.phase == .idle, retiringSessions == 0 else { return }
        terminationReplyScheduled = true
        // Defer the reply until after AppKit has received .terminateLater.
        let timer = Timer(timeInterval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.terminationReplyScheduled = false
                guard self.terminationPending, self.session.phase == .idle, self.retiringSessions == 0 else {
                    self.finishTerminationIfReady()
                    return
                }
                self.terminationPending = false
                self.terminationComplete = true
                self.terminationReply(true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func reportPresentationCapabilities() {
        guard let window, let view else { return }
        print(PresentationRateReport.describe(requested: view.preferredFramesPerSecond,
                                              screenMaximum: window.screen?.maximumFramesPerSecond))
    }
    func applicationWillTerminate(_ notification: Notification) {
        reportSaveIntervals()
        stopSession()
    }

    func saveIntervals() throws {
        guard let intervalsURL, let report = presentationCapture?.finish() else { return }
        print("Presentation capture context at finish:")
        print(PresentationRateReport.describe(requested: view?.preferredFramesPerSecond ?? frameRate.rawValue,
                                              screenMaximum: window?.screen?.maximumFramesPerSecond))
        print(report.summary)
        try report.writeIntervals(to: intervalsURL)
    }

    func reportSaveIntervals() {
        do { try saveIntervals() }
        catch { FileHandle.standardError.write(Data("Presentation capture failed: \(error)\n".utf8)) }
    }
    func probeContext() -> String {
        var count: UInt32 = 0
        let active: UInt32? = CGGetActiveDisplayList(0, nil, &count) == .success ? count : nil
        return WindowProbeDiagnostics.displayReport(activeDisplays: active, hasScreen: window.map { $0.screen != nil },
                                                    visible: window.map { $0.occlusionState.contains(.visible) })
    }

    /// The opt-in route owner calls this while its replay runs. The capture clock decides when
    /// to close admission. Cancellation or an early wake leaves closeout to the caller.
    func finishReplayCaptureAtRouteEnd(
        drainTimeout: DispatchTimeInterval,
        now: @MainActor () -> CFTimeInterval = CACurrentMediaTime,
        wait: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        drain: @MainActor (NativeFrameDiagnosticCaptureSession, DispatchTime) async
            -> NativeFrameDiagnosticCaptureSession.FinalizationResult? = { await $0.finishAfterCallbacks(by: $1) }
    ) async -> NativeReplayCaptureCloseout? {
        guard !drainingReplayCapture, let driver = session.resource, let capture = explicitScene?.diagnosticCapture,
              let remaining = capture.remainingReplaySeconds(atHostTime: now()) else {
            return nil
        }
        do {
            if remaining > 0 { try await wait(remaining) }
        } catch {
            return nil
        }
        guard !Task.isCancelled, !drainingReplayCapture, session.resource === driver,
              capture.remainingReplaySeconds(atHostTime: now()) == 0 else {
            return nil
        }
        drainingReplayCapture = true
        driver.closeFrameAdmission()
        let schedule = driver.replayDrawDiagnostics
        // Preserve the interruption in the ledger before closing record admission.
        if schedule?.submittedSchedule == false { capture.recordSegmentBreak() }
        capture.closeReplayAdmission()
        view?.isPaused = true
        defer {
            drainingReplayCapture = false
            stopSession()
        }

        let drained = await drain(capture, .now() + drainTimeout)
        if let timing = schedule {
            let missingCallbacks: String
            if case .finalized(let report)? = drained {
                missingCallbacks = String(report.missingPresentationCallbacks)
            } else {
                missingCallbacks = "unavailable"
            }
            print("Native replay draw timing: plannedSteps=\(timing.plannedSteps) consumedSteps=\(timing.consumedSteps) "
                  + "measuredDraws=\(timing.measuredDraws) leadSteps=\(timing.maximumLeadSteps) "
                  + "lagSteps=\(timing.maximumLagSteps) drawsWithoutTaggedSubmission=\(timing.drawsWithoutTaggedSubmission) "
                  + "missingPresentationCallbacks=\(missingCallbacks)")
        }
        let report: NativeFrameDiagnosticCaptureSession.Report
        switch drained {
        case .finalized(let value)?: report = value
        case nil, .timedOut?: return .interrupted(.drainTimedOut)
        case .alreadyFinalizing?, .alreadyFinalized?: return .interrupted(.finalizationConflict)
        }
        if let schedule, !schedule.submittedSchedule || report.renderedFrames != schedule.expectedMeasuredSteps {
            return .incomplete(report)
        }
        return report.captureEvidenceComplete ? .complete(report) : .incomplete(report)
    }

    func stopSession() {
        guard !drainingReplayCapture else { return }
        session.stop { driver in
            retiringSessions += 1
            driver.stopSubmissions { [weak self] in
                guard let self else { return }
                self.retiringSessions -= 1
                self.finishTerminationIfReady()
            }
            view?.isPaused = true
            view?.delegate = nil
            driver.inspectDrawable = nil
            driver.cameraDiagnosticCaptured = nil
            driver.cameraStatusChanged = nil
            window?.delegate = nil
            window?.orderOut(nil)
            window?.contentView = nil
            view = nil
            window = nil
        }
        finishTerminationIfReady()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        probe == nil && replayCaptureRun == nil
    }
}

/// A bounded street-simulation checkpoint. The game owns the matching content ID and completed tick.
public struct NativeStreetInitialCheckpoint: Sendable {
    fileprivate let data: Data
    fileprivate let contentID: UInt64
    fileprivate let tick: UInt64

    public init?(data: Data, contentID: UInt64, tick: UInt64) {
        guard data.count == 88, contentID != 0 else { return nil }
        self.data = data.withUnsafeBytes { Data($0) }
        self.contentID = contentID
        self.tick = tick
    }
}

/// A game-requested value checkpoint at the end of a native street frame.
/// Callbacks run synchronously on the main actor; enqueue durable writes elsewhere.
@MainActor
public struct NativeStreetCheckpointCapture {
    public struct Value: Sendable {
        public let data: Data
        public let tick: UInt64
        public let snapshot: SceneSnapshot
    }
    public enum Failure: Error { case tickOverflow, invalidSimulation }

    fileprivate let contentID: UInt64
    fileprivate let requested: @MainActor (SceneSnapshot) -> Bool
    fileprivate let publish: @MainActor (Result<Value, Failure>) -> EngineJobHandle<Void>?

    public init?(contentID: UInt64, requested: @escaping @MainActor (SceneSnapshot) -> Bool,
                 receive: @escaping @MainActor (Result<Value, Failure>) -> Void) {
        guard contentID != 0 else { return nil }
        self.contentID = contentID
        self.requested = requested
        self.publish = { result in receive(result); return nil }
    }

    private init(contentID: UInt64, requested: @escaping @MainActor (SceneSnapshot) -> Bool,
                 publish: @escaping @MainActor (Result<Value, Failure>) -> EngineJobHandle<Void>?) {
        self.contentID = contentID
        self.requested = requested
        self.publish = publish
    }

    /// Return the handle for the accepted game-owned publication. The host retains at most one
    /// pending handle and waits for its terminal outcome on close or Quit without cancelling it.
    /// Keep the writer and its separately owned scheduler alive and able to finish off the main
    /// actor after host admission closes. A handle alone does not own its scheduler.
    /// A failed outcome permits shutdown but is not a successful save. Nil means no write was admitted.
    public static func publishing(contentID: UInt64, requested: @escaping @MainActor (SceneSnapshot) -> Bool,
                                  publish: @escaping @MainActor (Result<Value, Failure>) -> EngineJobHandle<Void>?) -> Self? {
        guard contentID != 0 else { return nil }
        return Self(contentID: contentID, requested: requested, publish: publish)
    }
}

/// Optional game-owned feedback. The host publishes snapshots and reset events, not quest rules.
@MainActor
public struct NativeStreetPresentation {
    let actorMeshes: SceneMeshResourceTable?
    public static var skinFrameCount: Int { NativeFrameSubmissions.capacity }
    let pedestrianSkin: StreetMeshSkin?
    let onStep: (@MainActor (SceneSnapshot) -> Void)?
    private let pose: (@MainActor (SceneSnapshot) -> Skeleton.Pose)?
    let update: @MainActor (SceneSnapshot) -> String
    let reset: @MainActor () -> Void
    private(set) var initialCheckpoint: NativeStreetInitialCheckpoint?
    private(set) var checkpointCapture: NativeStreetCheckpointCapture?

    /// Restore once at startup. The game must restore its own objectives and animation state.
    /// The first frame input is the saved snapshot before queued input or elapsed time is consumed.
    /// Restart creates the normal fresh simulation; it does not restore this checkpoint again.
    public func withInitialCheckpoint(_ checkpoint: NativeStreetInitialCheckpoint) -> Self {
        var copy = self
        copy.initialCheckpoint = checkpoint
        return copy
    }

    /// Capture at most once after all accepted steps, the neutral input update, and `update`.
    /// The first restored frame is eligible before new input; reset starts again at tick zero.
    /// Equal ticks can carry different pending-input or clock state. Games must snapshot their
    /// own state consistently and must not perform blocking I/O in these callbacks.
    public func withCheckpointCapture(_ capture: NativeStreetCheckpointCapture) -> Self {
        var copy = self
        copy.checkpointCapture = capture
        return copy
    }

    public init(update: @escaping @MainActor (SceneSnapshot) -> String,
                reset: @escaping @MainActor () -> Void) {
        self.init(actorMeshes: nil, update: update, reset: reset)
    }

    /// Supply a table returned by bindingStreetActors(vehicle:pedestrian:).
    public init(actorMeshes: SceneMeshResourceTable?, update: @escaping @MainActor (SceneSnapshot) -> String,
                reset: @escaping @MainActor () -> Void) {
        self.actorMeshes = actorMeshes
        pedestrianSkin = nil
        onStep = nil
        pose = nil
        self.update = update
        self.reset = reset
    }

    /// Sample after update on foot only. Use skinFrameCount for the skin's
    /// framesInFlight and reset any game-owned animation state in reset.
    public init(actorMeshes: SceneMeshResourceTable, pedestrianSkin: StreetMeshSkin,
                onStep: (@MainActor (SceneSnapshot) -> Void)? = nil,
                pose: @escaping @MainActor (SceneSnapshot) -> Skeleton.Pose,
                update: @escaping @MainActor (SceneSnapshot) -> String,
                reset: @escaping @MainActor () -> Void) {
        self.actorMeshes = actorMeshes
        self.pedestrianSkin = pedestrianSkin
        self.onStep = onStep
        self.pose = pose
        self.update = update
        self.reset = reset
    }

    @MainActor func frame(_ scene: SceneSnapshot) -> NativeStreetFrameInput {
        .gameplay(scene, pose: scene.driving ? nil : pose?(scene))
    }
}

/// Bounded requests to the display scheduler. Actual presentation cadence depends on the display and workload.
public enum NativeStreetFrameRate: Int, Sendable {
    case thirty = 30
    case sixty = 60
    case oneTwenty = 120
}

enum PresentationRateReport {
    static func describe(requested: Int, screenMaximum: Int?) -> String {
        let maximum = screenMaximum.flatMap { $0 > 0 ? String($0) : nil } ?? "unavailable"
        return "Requested cadence (FPS): \(requested)\nWindow screen advertised maximum (FPS): \(maximum)"
    }
}

/// Native AppKit host for the current street lab. Call on the main thread; this owns the app loop.
/// Startup errors return after session cleanup. The owning app chooses how to present or recover.
/// This is the first consumer seam, not a stable or general-purpose engine SDK.
@MainActor
public enum NativeStreetApp {
    /// Compatibility entry point for existing callers that do not consume typed startup failures.
    /// New consumers should use `runReportingStartupFailure` to choose their own recovery path.
    public static func run(layout: StreetLayout, title: String, presentation: NativeStreetPresentation? = nil,
                           decoration: SceneMesh? = nil, pointLight: ScenePointLight? = nil,
                           intervalsURL: URL? = nil, frameRate: NativeStreetFrameRate = .thirty,
                           cameraOccluders: CameraOccluders = .empty,
                           cameraContinuity: StreetCameraContinuityOptions? = nil,
                           instancedMaterials: StreetInstancedMaterials? = nil,
                           frontageMaterial: StreetFrontageMaterial? = nil,
                           directionalShadow: StreetDirectionalShadow? = nil,
                           environment: StreetEnvironment? = nil,
                           diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
                           staticFrustumCulling: Bool = false,
                           colorPath: NativeStreetColorPath = .directSDR,
                           explicitScene: NativeStreetScene? = nil,
                           cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)? = nil,
                           cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)? = nil) {
        _ = runReportingStartupFailure(
            layout: layout, title: title, presentation: presentation, decoration: decoration,
            pointLight: pointLight, intervalsURL: intervalsURL, frameRate: frameRate,
            cameraOccluders: cameraOccluders, cameraContinuity: cameraContinuity,
            instancedMaterials: instancedMaterials, frontageMaterial: frontageMaterial,
            directionalShadow: directionalShadow, environment: environment, diffuseProbe: diffuseProbe,
            staticFrustumCulling: staticFrustumCulling, colorPath: colorPath,
            explicitScene: explicitScene, cameraDiagnosticCaptured: cameraDiagnosticCaptured,
            cameraStatusChanged: cameraStatusChanged
        )
    }

    @discardableResult
    public static func runReportingStartupFailure(
        layout: StreetLayout, title: String, presentation: NativeStreetPresentation? = nil,
        decoration: SceneMesh? = nil, pointLight: ScenePointLight? = nil,
        intervalsURL: URL? = nil, frameRate: NativeStreetFrameRate = .thirty,
        cameraOccluders: CameraOccluders = .empty,
        cameraContinuity: StreetCameraContinuityOptions? = nil,
        instancedMaterials: StreetInstancedMaterials? = nil,
        frontageMaterial: StreetFrontageMaterial? = nil,
        directionalShadow: StreetDirectionalShadow? = nil,
        environment: StreetEnvironment? = nil,
        diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
        staticFrustumCulling: Bool = false,
        colorPath: NativeStreetColorPath = .directSDR,
        explicitScene: NativeStreetScene? = nil,
        cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)? = nil,
        cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)? = nil,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    ) -> NativeHostStartupFailure? {
        runReportingStartupFailure(
            layout: layout, title: title, presentation: presentation, decoration: decoration,
            pointLight: pointLight, intervalsURL: intervalsURL, cadence: .fixed(frameRate),
            cameraOccluders: cameraOccluders, cameraContinuity: cameraContinuity,
            instancedMaterials: instancedMaterials, frontageMaterial: frontageMaterial,
            directionalShadow: directionalShadow, environment: environment, diffuseProbe: diffuseProbe,
            staticFrustumCulling: staticFrustumCulling, colorPath: colorPath, explicitScene: explicitScene,
            cameraDiagnosticCaptured: cameraDiagnosticCaptured, cameraStatusChanged: cameraStatusChanged,
            device: device)
    }

    /// Adaptive requests apply to interactive sessions. Recording and diagnostic
    /// sessions keep the fixed initial request for the entire run.
    @discardableResult
    public static func runReportingStartupFailure(
        layout: StreetLayout, title: String, presentation: NativeStreetPresentation? = nil,
        decoration: SceneMesh? = nil, pointLight: ScenePointLight? = nil,
        intervalsURL: URL? = nil, cadence: NativeFrameCadence,
        cameraOccluders: CameraOccluders = .empty,
        cameraContinuity: StreetCameraContinuityOptions? = nil,
        instancedMaterials: StreetInstancedMaterials? = nil,
        frontageMaterial: StreetFrontageMaterial? = nil,
        directionalShadow: StreetDirectionalShadow? = nil,
        environment: StreetEnvironment? = nil,
        diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
        staticFrustumCulling: Bool = false,
        colorPath: NativeStreetColorPath = .directSDR,
        explicitScene: NativeStreetScene? = nil,
        cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)? = nil,
        cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)? = nil,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    ) -> NativeHostStartupFailure? {
        runReportingStartupFailure(
            layout: layout, title: title, presentation: presentation, decoration: decoration,
            pointLight: pointLight, intervalsURL: intervalsURL, cadence: cadence,
            cameraOccluders: cameraOccluders, cameraContinuity: cameraContinuity,
            instancedMaterials: instancedMaterials, frontageMaterial: frontageMaterial,
            directionalShadow: directionalShadow, environment: environment, diffuseProbe: diffuseProbe,
            staticFrustumCulling: staticFrustumCulling, filterStreetGrain: false, colorPath: colorPath,
            explicitScene: explicitScene, cameraDiagnosticCaptured: cameraDiagnosticCaptured,
            cameraStatusChanged: cameraStatusChanged, device: device)
    }

    /// Set filterStreetGrain to fade undersampled procedural grain toward its mean.
    @discardableResult
    public static func runReportingStartupFailure(
        layout: StreetLayout, title: String, presentation: NativeStreetPresentation? = nil,
        decoration: SceneMesh? = nil, pointLight: ScenePointLight? = nil,
        intervalsURL: URL? = nil, cadence: NativeFrameCadence,
        cameraOccluders: CameraOccluders = .empty,
        cameraContinuity: StreetCameraContinuityOptions? = nil,
        instancedMaterials: StreetInstancedMaterials? = nil,
        frontageMaterial: StreetFrontageMaterial? = nil,
        directionalShadow: StreetDirectionalShadow? = nil,
        environment: StreetEnvironment? = nil,
        diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
        staticFrustumCulling: Bool = false, filterStreetGrain: Bool,
        colorPath: NativeStreetColorPath = .directSDR,
        explicitScene: NativeStreetScene? = nil,
        cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)? = nil,
        cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)? = nil,
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    ) -> NativeHostStartupFailure? {
        let app = NSApplication.shared
        let delegate = Application(layout: layout, title: title, presentation: presentation, decoration: decoration,
                                   pointLight: pointLight, intervalsURL: intervalsURL, frameRate: cadence.initialRequest,
                                   cameraOccluders: cameraOccluders, cameraContinuity: cameraContinuity,
                                   instancedMaterials: instancedMaterials, frontageMaterial: frontageMaterial,
                                   directionalShadow: directionalShadow, environment: environment,
                                   diffuseProbe: diffuseProbe, staticFrustumCulling: staticFrustumCulling, filterStreetGrain: filterStreetGrain,
                                   colorPath: colorPath, explicitScene: explicitScene,
                                   cameraDiagnosticCaptured: cameraDiagnosticCaptured,
                                   cameraStatusChanged: cameraStatusChanged, startupDevice: device)
        if intervalsURL == nil && explicitScene?.diagnosticCapture == nil {
            delegate.adaptiveCadence = cadence.controller()
        }
        let appState = NativeApplicationStateScope(application: app, delegate: delegate,
                                                    activationPolicy: .regular)
        defer { appState.restore() }
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        if let failure = delegate.startupFailure {
            delegate.stopSession()
            return failure
        }
        withExtendedLifetime(delegate) { app.run() }
        delegate.reportSaveIntervals()
        delegate.stopSession()
        return nil
    }
}


public enum NativeStreetWindowProbeError: Error {
    case presentationTimedOut
}

@MainActor
final class WindowProbe {
    private(set) var result: Result<Int, any Error>?
    private(set) var diagnostics: WindowProbeDiagnostics

    private let replayCount: Int?
    private let bindDisplay: Bool
    var surface: (() -> WindowProbeDiagnostics.Surface?)?

    init(replayCount: Int?, bindDisplay: Bool) {
        self.replayCount = replayCount
        self.bindDisplay = bindDisplay
        diagnostics = WindowProbeDiagnostics(requiresReplayIdentity: replayCount != nil)
    }

    func checkDisplay() -> Bool {
        !bindDisplay || diagnostics.observeSurface(surface?())
    }

    func record(_ event: WindowProbeDiagnostics.Event) {
        guard result == nil else { return }
        diagnostics.record(event)
    }

    func observe(_ drawable: CAMetalDrawable, command: any MTLCommandBuffer, routeFrameID: UInt64?) {
        let pose = routeFrameID.flatMap { step -> WindowProbeDiagnostics.PoseSubmission? in
            guard let replayCount, step > 0, step <= UInt64(replayCount), checkDisplay() else { return nil }
            if let binding = diagnostics.surface {
                guard binding.width == drawable.texture.width, binding.height == drawable.texture.height else {
                    _ = diagnostics.observeSurface(nil)
                    return nil
                }
            }
            return .init(step: step, registered: CACurrentMediaTime())
        }
        if let pose {
            command.addCompletedHandler { [weak self] buffer in
                guard buffer.status == .completed else { return }
                let start = buffer.gpuStartTime, end = buffer.gpuEndTime
                Task { @MainActor [weak self] in
                    guard let self, self.result == nil else { return }
                    guard self.checkDisplay(), end <= CACurrentMediaTime() else { return }
                    pose.complete(start: start, end: end)
                    self.check(pose)
                }
            }
        }
        drawable.addPresentedHandler { [weak self] presentedDrawable in
            let timestamp = presentedDrawable.presentedTime
            Task { @MainActor [weak self] in
                guard let self, self.result == nil else { return }
                guard self.recordDrawable(timestamp, tagged: pose != nil) else { return }
                pose?.present(at: timestamp)
                self.check(pose)
            }
        }
    }

    func recordDrawable(_ timestamp: Double, tagged: Bool) -> Bool {
        let valid = diagnostics.recordPresentation(timestamp)
        guard tagged else { return valid }
        // Even a dropped drawable can witness loss of the bound display.
        return checkDisplay() && valid && timestamp <= CACurrentMediaTime()
    }

    private func check(_ pose: WindowProbeDiagnostics.PoseSubmission?) {
        if let pose { diagnostics.recordJoin(pose) }
        if diagnostics.enoughPresentations {
            finish(.success(diagnostics.acceptedPresentations))
        }
    }

    func finish(_ result: Result<Int, any Error>) {
        guard self.result == nil else { return }
        self.result = result
        stopNativeApplicationLoop(NSApp)
    }
}

extension NativeStreetApp {
    /// Use the capture view and placement without ordering a window or acquiring a drawable.
    package static func preflightReplayWindow(target: NativeFrameDiagnosticCaptureSession.Target,
                                              frameRate: NativeStreetFrameRate) throws -> UInt32 {
        _ = NSApplication.shared
        let binding = try NativeReplayWindow(target: target, rate: frameRate, screen: NSScreen.main)
        guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.resources }
        let view = StreetView(frame: CGRect(origin: .zero, size: binding.points), device: device)
        let window = try binding.attach(view)
        defer { window.close() }
        guard !window.isVisible else { throw RenderError.resources }
        return binding.displayID
    }

    /// Standalone full-window diagnostic. The route supplies its replay inputs and capture metadata.
    package static func captureReplayWindow(
        layout: StreetLayout, title: String, scene: NativeStreetScene,
        replayInputs: [NativeStreetSceneInput], metadata: NativeFrameDiagnosticCaptureSession.Metadata,
        frameRate: NativeStreetFrameRate, drainTimeout: DispatchTimeInterval,
        observingDirectSDRFrame: UInt64? = nil, samplingReplayResources: Bool = false,
        captureAllDirectSDRFrames: Bool = false, sample: NativeFrameDiagnosticCaptureSession.ReplaySample? = nil,
        expectedDisplay: NativeHardwareReport.Display? = nil,
        acceptsReplayInput: (@MainActor @Sendable (NativeStreetSceneInput) -> Bool)? = nil
    ) throws -> NativeReplayCaptureCloseout {
        guard !replayInputs.isEmpty else { throw RenderError.badCommand("A replay capture requires scripted inputs") }
        guard replayInputs.count == Int(NativeFrameDiagnosticCollector.measuredWindowEnd) * frameRate.rawValue,
              metadata.target.targetFPS == frameRate.rawValue else {
            throw RenderError.badCommand("Full replay requires one input per scheduled tick")
        }
        if case .never = drainTimeout { throw RenderError.badCommand("A replay capture requires a finite drain deadline") }
        if let step = observingDirectSDRFrame, step > UInt64(replayInputs.count) {
            throw RenderError.badCommand("Observed frame must be in the replay trace")
        }
        let binding = try NativeReplayWindow(target: metadata.target, rate: frameRate, screen: NSScreen.main)
        if let expectedDisplay, !binding.matches(expectedDisplay) {
            throw RenderError.badCommand("Replay display changed after hardware inspection")
        }
        let capture = try NativeFrameDiagnosticCaptureSession(metadata: metadata, replayStart: .init(),
                                                              observingDirectSDRFrame: observingDirectSDRFrame,
                                                              samplingReplayResources: samplingReplayResources,
                                                              captureAllDirectSDRFrames: captureAllDirectSDRFrames, sample: sample)
        let replay = try scene.replayingForWindowProbe(replayInputs, capture: capture,
                                                         acceptsReplayInput: acceptsReplayInput)
        let app = NSApplication.shared
        guard !app.isRunning else { throw RenderError.badCommand("Replay capture requires a standalone AppKit loop") }
        let delegate = Application(layout: layout, title: title, presentation: nil, decoration: nil,
                                   pointLight: nil, frameRate: frameRate, explicitScene: replay)
        let run = NativeReplayCaptureRun { stopNativeApplicationLoop(app) }
        delegate.replayWindow = binding
        delegate.replayCaptureRun = run
        let scope = NativeApplicationStateScope(application: app, delegate: delegate, activationPolicy: .regular)
        defer {
            capture.closeReplayAdmission()
            delegate.stopSession()
            scope.restore()
        }
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        if let failure = delegate.startupFailure { throw failure }

        let closeout = Task { @MainActor in
            await run.closeWith { await delegate.finishReplayCaptureAtRouteEnd(drainTimeout: drainTimeout) }
        }
        defer { closeout.cancel() }
        if run.result == nil { app.run() }
        return run.result ?? .interrupted(.loopEnded)
    }

    /// Diagnostic entry point for a standalone CLI. Verifies presentation by the window server
    /// without taking keyboard focus. It does not measure gameplay performance or inspect pixels.
    public static func probeWindow(layout: StreetLayout, title: String, decoration: SceneMesh? = nil,
                                   pointLight: ScenePointLight? = nil, intervalsURL: URL? = nil,
                                   frameRate: NativeStreetFrameRate = .thirty,
                                   cameraOccluders: CameraOccluders = .empty,
                                   cameraContinuity: StreetCameraContinuityOptions? = nil,
                                   instancedMaterials: StreetInstancedMaterials? = nil,
                                   frontageMaterial: StreetFrontageMaterial? = nil,
                                   directionalShadow: StreetDirectionalShadow? = nil,
                                   environment: StreetEnvironment? = nil,
                                   diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
                                   staticFrustumCulling: Bool = false,
                                   colorPath: NativeStreetColorPath = .directSDR,
                                   explicitScene: NativeStreetScene? = nil,
                                   cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)? = nil,
                                   cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)? = nil) throws -> Int {
        try probeWindow(
            layout: layout, title: title, decoration: decoration, pointLight: pointLight,
            intervalsURL: intervalsURL, frameRate: frameRate,
            cameraOccluders: cameraOccluders, cameraContinuity: cameraContinuity,
            instancedMaterials: instancedMaterials, frontageMaterial: frontageMaterial,
            directionalShadow: directionalShadow, environment: environment, diffuseProbe: diffuseProbe,
            staticFrustumCulling: staticFrustumCulling, filterStreetGrain: false, colorPath: colorPath,
            explicitScene: explicitScene, cameraDiagnosticCaptured: cameraDiagnosticCaptured,
            cameraStatusChanged: cameraStatusChanged)
    }

    /// Set filterStreetGrain to fade undersampled procedural grain toward its mean.
    public static func probeWindow(layout: StreetLayout, title: String, decoration: SceneMesh? = nil,
                                   pointLight: ScenePointLight? = nil, intervalsURL: URL? = nil,
                                   frameRate: NativeStreetFrameRate = .thirty,
                                   cameraOccluders: CameraOccluders = .empty,
                                   cameraContinuity: StreetCameraContinuityOptions? = nil,
                                   instancedMaterials: StreetInstancedMaterials? = nil,
                                   frontageMaterial: StreetFrontageMaterial? = nil,
                                   directionalShadow: StreetDirectionalShadow? = nil,
                                   environment: StreetEnvironment? = nil,
                                   diffuseProbe: StreetDiffuseEnvironmentProbe? = nil,
                                   staticFrustumCulling: Bool = false, filterStreetGrain: Bool,
                                   colorPath: NativeStreetColorPath = .directSDR,
                                   explicitScene: NativeStreetScene? = nil,
                                   cameraDiagnosticCaptured: (@MainActor (CameraContinuity.Diagnostic) -> Void)? = nil,
                                   cameraStatusChanged: (@MainActor (StreetCameraStatus) -> Void)? = nil) throws -> Int {
        guard explicitScene?.diagnosticCapture == nil else {
            throw RenderError.badCommand("The short window smoke cannot run a full replay capture")
        }
        let app = NSApplication.shared
        let replay = explicitScene?.requiresReplayIdentity == true
        let probe = WindowProbe(replayCount: explicitScene?.replayInputCount, bindDisplay: replay && explicitScene?.skin == nil)
        let delegate = Application(layout: layout, title: title, presentation: nil, decoration: decoration,
                                   pointLight: pointLight, probe: probe, intervalsURL: intervalsURL,
                                   frameRate: frameRate, cameraOccluders: cameraOccluders,
                                   cameraContinuity: cameraContinuity, instancedMaterials: instancedMaterials,
                                   frontageMaterial: frontageMaterial, directionalShadow: directionalShadow,
                                   environment: environment, diffuseProbe: diffuseProbe,
                                   staticFrustumCulling: staticFrustumCulling, filterStreetGrain: filterStreetGrain,
                                   colorPath: colorPath, explicitScene: explicitScene,
                                   cameraDiagnosticCaptured: cameraDiagnosticCaptured,
                                   cameraStatusChanged: cameraStatusChanged)
        let appState = NativeApplicationStateScope(application: app, delegate: delegate,
                                                    activationPolicy: .accessory)
        // The caller may already occupy the main dispatch queue while running
        // AppKit's nested event loop. Deliver the deadline through that loop.
        let deadline = Timer(timeInterval: 5, repeats: false) { _ in
            MainActor.assumeIsolated {
                probe.finish(.failure(NativeStreetWindowProbeError.presentationTimedOut))
            }
        }
        RunLoop.main.add(deadline, forMode: .common)
        defer { deadline.invalidate() }
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        if probe.result == nil { withExtendedLifetime(delegate) { app.run() } }
        let result = probe.result ?? .failure(NativeStreetWindowProbeError.presentationTimedOut)
        if !probe.diagnostics.joinedPoses.isEmpty, let event = try? JSONEncoder().encode(probe.diagnostics.joinedPoses) {
            if let surface = probe.diagnostics.surface, let encoded = try? JSONEncoder().encode(surface) {
                print("Replay surface \(String(decoding: encoded, as: UTF8.self)), binding lost \(probe.diagnostics.bindingLost)")
                print("Joined replay samples \(String(decoding: event, as: UTF8.self))")
            } else {
                print("Joined pose samples \(String(decoding: event, as: UTF8.self))")
            }
        }
        if case .failure = result {
            print(probe.diagnostics.report)
            print(delegate.probeContext())
        }
        defer {
            delegate.stopSession()
            appState.restore()
        }
        try delegate.saveIntervals()
        return try result.get()
    }
}
