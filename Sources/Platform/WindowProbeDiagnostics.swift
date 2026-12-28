import Foundation

/// Probe-only counters, updated on the main actor. Counts are a snapshot, not a frame-rate measurement.
struct WindowProbeDiagnostics {
    static let requiredPresentations = 3

    /// Last observed command completion failure. These counts are a probe
    /// snapshot and cannot identify the failing frame or prove recovery.
    /// There are no driver error descriptions, labels, paths, or game data.
    struct GPUFailureReceipt: Encodable, Equatable, Sendable {
        enum Kind: String, Encodable, Sendable { case gpuCommandCompletionFailed }
        let schemaVersion: Int
        let kind: Kind
        let observedFailedCommands: Int
        let observedSceneSubmissions: Int
        let observedWorkOnlySubmissions: Int
        let pendingCompletions: Int
    }

    struct Surface: Equatable, Encodable {
        let displayID: UInt32
        let modeWidth, modeHeight, width, height: Int
        let hz, scale: Double

        var valid: Bool {
            displayID > 0 && width > 0 && height > 0 && width <= modeWidth && height <= modeHeight
                && hz.isFinite && hz > 0 && scale.isFinite && scale >= 1
        }
    }

    private(set) var surface: Surface?
    private(set) var bindingLost = false

    mutating func observeSurface(_ current: Surface?) -> Bool {
        guard !bindingLost, let current, current.valid, surface == nil || current == surface else {
            if surface != nil { bindingLost = true }
            return false
        }
        surface = current
        return true
    }

    struct JoinedPose: Encodable {
        let step: UInt64
        let gpuStart, gpuEnd, presented: Double
    }

    /// One object per tagged submission. Its two callbacks close over the
    /// same object regardless of invocation order. Nothing is joined by time.
    @MainActor final class PoseSubmission {
        let step: UInt64
        let registered: Double
        private var gpu: (Double, Double)?
        private var presented: Double?
        private var completedOnce = false
        private var presentedOnce = false

        init(step: UInt64, registered: Double) {
            self.step = step
            self.registered = registered
        }

        func complete(start: Double, end: Double) {
            guard !completedOnce else { return }
            completedOnce = true
            guard start.isFinite, end.isFinite, start >= registered, end > start else { return }
            gpu = (start, end)
        }

        func present(at timestamp: Double) {
            guard !presentedOnce else { return }
            presentedOnce = true
            guard timestamp.isFinite, timestamp >= registered else { return }
            presented = timestamp
        }

        var joined: JoinedPose? {
            guard step > 0, registered.isFinite, registered > 0, let gpu, let presented, gpu.1 <= presented else { return nil }
            return JoinedPose(step: step, gpuStart: gpu.0, gpuEnd: gpu.1, presented: presented)
        }
    }

    private(set) var joinedPoses = [JoinedPose]()
    private let requiresReplayIdentity: Bool
    private var presentedReplaySteps: Set<UInt64> = []
    private var replayTimestamps: Set<Double> = []

    init(requiresReplayIdentity: Bool = false) {
        self.requiresReplayIdentity = requiresReplayIdentity
    }

    enum Event: Sendable {
        case draw, invalidSize, noSlot, noRenderPass, noDrawable, invalidAttachments, invalidSceneUpdate, noCommand, encodingFailed
        case submitted, workOnlySubmitted, gpuCompleted, gpuFailed, gpuOther
    }

    private(set) var draws = 0
    private(set) var invalidSize = 0
    private(set) var noSlot = 0
    private(set) var noRenderPass = 0
    private(set) var noDrawable = 0
    private(set) var invalidAttachments = 0
    private(set) var invalidSceneUpdate = 0
    private(set) var noCommand = 0
    private(set) var encodingFailed = 0
    private(set) var submitted = 0
    private(set) var workOnlySubmitted = 0
    private(set) var gpuCompleted = 0
    private(set) var gpuFailed = 0
    private(set) var gpuOther = 0
    private(set) var lastGPUFailure: GPUFailureReceipt?
    private(set) var callbacks = 0
    private(set) var presented = 0
    private(set) var zeroTimestamp = 0
    private(set) var invalidTimestamp = 0
    private(set) var unexpectedCallbacks = 0

    private func increment(_ value: inout Int) {
        if value < Int.max { value += 1 }
    }

    mutating func record(_ event: Event) {
        switch event {
        case .draw: increment(&draws)
        case .invalidSize: increment(&invalidSize)
        case .noSlot: increment(&noSlot)
        case .noRenderPass: increment(&noRenderPass)
        case .noDrawable: increment(&noDrawable)
        case .invalidAttachments: increment(&invalidAttachments)
        case .invalidSceneUpdate: increment(&invalidSceneUpdate)
        case .noCommand: increment(&noCommand)
        case .encodingFailed: increment(&encodingFailed)
        case .submitted: increment(&submitted)
        case .workOnlySubmitted: increment(&workOnlySubmitted)
        case .gpuCompleted: increment(&gpuCompleted)
        case .gpuFailed:
            increment(&gpuFailed)
            lastGPUFailure = GPUFailureReceipt(schemaVersion: 1, kind: .gpuCommandCompletionFailed,
                observedFailedCommands: gpuFailed, observedSceneSubmissions: submitted,
                observedWorkOnlySubmissions: workOnlySubmitted, pendingCompletions: pendingGPUCompletions)
        case .gpuOther: increment(&gpuOther)
        }
    }

    /// Metal documents zero as not yet presented or dropped. It is not a presentation.
    @discardableResult
    mutating func recordPresentation(_ timestamp: Double, routeFrameID: UInt64? = nil) -> Bool {
        guard callbacks < submitted else {
            increment(&unexpectedCallbacks)
            return false
        }
        increment(&callbacks)
        if timestamp == 0 {
            increment(&zeroTimestamp)
            return false
        }
        guard timestamp.isFinite && timestamp > 0 else {
            increment(&invalidTimestamp)
            return false
        }
        increment(&presented)
        if let routeFrameID { accept(step: routeFrameID, at: timestamp) }
        return true
    }

    private mutating func accept(step: UInt64, at timestamp: Double) {
        guard requiresReplayIdentity, presentedReplaySteps.count < Self.requiredPresentations,
              !presentedReplaySteps.contains(step), !replayTimestamps.contains(timestamp) else { return }
        presentedReplaySteps.insert(step)
        replayTimestamps.insert(timestamp)
    }

    @MainActor mutating func recordJoin(_ submission: PoseSubmission) {
        guard !bindingLost, let sample = submission.joined,
              joinedPoses.allSatisfy({ ($0.step < sample.step) == ($0.presented < sample.presented) })
        else { return }
        let previous = presentedReplaySteps.count
        accept(step: sample.step, at: sample.presented)
        if presentedReplaySteps.count != previous { joinedPoses.append(sample) }
    }

    var acceptedPresentations: Int { requiresReplayIdentity ? presentedReplaySteps.count : presented }
    var enoughPresentations: Bool { !bindingLost && acceptedPresentations >= Self.requiredPresentations }
    var pendingPresentationCallbacks: Int { max(0, submitted - callbacks) }
    var pendingGPUCompletions: Int {
        // Saturating subtraction avoids overflow even for malformed event sequences.
        let total = submitted.addingReportingOverflow(workOnlySubmitted)
        let commands = total.overflow ? Int.max : total.partialValue
        return max(0, max(0, max(0, commands - gpuCompleted) - gpuFailed) - gpuOther)
    }

    static func displayReport(activeDisplays: UInt32?, hasScreen: Bool?, visible: Bool?) -> String {
        let active = activeDisplays.map(String.init) ?? "unavailable"
        let screen = hasScreen.map { $0 ? "associated" : "unavailable" } ?? "unavailable"
        let visibility = visible.map { $0 ? "visible" : "not visible" } ?? "unavailable"
        return "Active drawable displays: \(active); window screen: \(screen); window occlusion state: \(visibility)."
    }

    var report: String {
        let replay = requiresReplayIdentity ? " Distinct presented replay steps: \(acceptedPresentations)." : ""
        // Only fixed-schema numeric data is serialized. Keep a single latest
        // receipt so repeated failed callbacks cannot grow retained evidence.
        let failure: String
        if let receipt = lastGPUFailure, let data = try? JSONEncoder().encode(receipt),
           let encoded = String(data: data, encoding: .utf8) {
            failure = "\nLast GPU failure receipt: \(encoded)"
        } else {
            failure = ""
        }
        return """
        Native presentation probe diagnostics at finish (counts are a snapshot):
        Draw callbacks: \(draws); invalid drawable size: \(invalidSize); no submission slot: \(noSlot).
        Missing render pass: \(noRenderPass); missing drawable: \(noDrawable); invalid frame attachments: \(invalidAttachments); rejected scene updates: \(invalidSceneUpdate); missing command buffer: \(noCommand); encoding failed: \(encodingFailed).
        Committed presentation requests: \(submitted); work-only commands: \(workOnlySubmitted); GPU completed: \(gpuCompleted); GPU failed: \(gpuFailed); other completion: \(gpuOther); GPU completions not yet observed by probe: \(pendingGPUCompletions).
        Presentation callbacks: \(callbacks); valid timestamps: \(presented); zero (not presented or dropped): \(zeroTimestamp); invalid nonzero timestamps: \(invalidTimestamp); presentation callbacks not yet observed by probe: \(pendingPresentationCallbacks); unexpected callbacks: \(unexpectedCallbacks).\(replay)\(failure)
        """
    }
}
