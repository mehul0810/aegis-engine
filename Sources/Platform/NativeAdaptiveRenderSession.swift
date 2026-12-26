import AegisCore
import AegisMetal
import Dispatch
import Foundation
import Metal

/// Opt-in serial MetalFX adapter for custom game renderers. The engine owns
/// capability selection, feedback and the spatial scaler; the game owns its
/// render targets, presentation, simulation and application of detail tiers.
/// The snapshot host has its own overlapping-submission adapter.
public final class NativeAdaptiveRenderSession {
    private let device: any MTLDevice
    private var policy: AdaptiveRenderingPolicy
    private var previous: (command: any MTLCommandBuffer, generation: UInt64)?
    private var scaler: HDRSpatialUpscalePass?
    public private(set) var decision: AdaptiveRenderingPolicy.Decision?
    public private(set) var lastGPUTimeMS: Double?
    public var tier: AdaptiveDetail.Tier { decision?.detail ?? .full }

    public struct Selection {
        public let decision: AdaptiveRenderingPolicy.Decision
        public let scaler: HDRSpatialUpscalePass?
    }

    public init?(device: any MTLDevice, engineRevision: String, workloadID: String, targetFPS: Int,
                 allowSpatialTrial: Bool = false,
                 hardwareScopeID: String? = nil,
                 measurements: [GraphicsRoute: TechniqueCatalog.Measurement] = [:], gpuBudgetFraction: Double = 0.85) {
        let environment = NativeHardwareReport.graphicsEnvironment(device: device, engineRevision: engineRevision,
            workloadID: workloadID, hardwareScopeID: hardwareScopeID)
        guard let policy = AdaptiveRenderingPolicy(environment: environment, available: [.native, .spatial],
            targetFPS: targetFPS, measurements: measurements, allowSpatialTrial: allowSpatialTrial,
            gpuBudgetFraction: gpuBudgetFraction) else { return nil }
        self.device = device
        self.policy = policy
    }

    /// Only call after submitting the selected frame, once. Retaining command
    /// buffers and serial completion are mandatory for the scaler's reuse.
    @discardableResult
    public func submitted(_ command: any MTLCommandBuffer) -> Bool {
        guard previous == nil, command.device === device, command.retainedReferences,
              let decision else { return false }
        switch command.status {
        case .committed, .scheduled, .completed, .error: break
        default: return false
        }
        previous = (command, decision.generation)
        return true
    }

    /// No completed predecessor means no new timing. When a frame is still in
    /// flight, the owner must wait/skip rather than reuse its scaler output.
    public var isReady: Bool {
        previous.map { $0.command.status == .completed || $0.command.status == .error } ?? true
    }

    public func select(output: any MTLTexture,
                       bottleneck: OptionalWorkOrchestrator.Coordinator.Bottleneck? = nil) -> Selection? {
        guard isReady, output.device === device, output.textureType == .type2D, output.sampleCount == 1,
              output.pixelFormat == ToneMapPass.outputFormat, output.usage.contains(.renderTarget),
              output.storageMode != .memoryless else { return nil }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        let info = ProcessInfo.processInfo
        let limit = device.recommendedMaxWorkingSetSize
        let used = UInt64(device.currentAllocatedSize)
        let tight = limit > 0 && used >= limit - limit / 10
        let severe = info.thermalState == .serious || info.thermalState == .critical
        let pressure = tight || severe
        let allowRecovery = !info.isLowPowerModeEnabled && info.thermalState == .nominal && limit > 0 && !tight
        var feedback: AdaptiveRenderingPolicy.Feedback?
        lastGPUTimeMS = nil
        if let previous {
            if previous.command.status == .completed {
                let time = (previous.command.gpuEndTime - previous.command.gpuStartTime) * 1000
                if time.isFinite && time > 0 { lastGPUTimeMS = time }
                feedback = .init(generation: previous.generation, gpuMilliseconds: lastGPUTimeMS, bottleneck: bottleneck)
            } else {
                // The outer selection owns the current timestamp and output.
                // Reject the failed route without advancing the policy clock
                // through a nested selection (or reusing the failed scaler).
                scaler = nil
                policy.rejectReconstruction(underPressure: pressure)
            }
        }
        previous = nil
        guard let next = policy.select(width: output.width, height: output.height, feedback: feedback,
            underPressure: pressure, allowRecovery: allowRecovery, currentBottleneck: bottleneck, atUptime: now) else { return nil }
        decision = next
        guard next.route == .spatial else { scaler = nil; return .init(decision: next, scaler: nil) }
        if let scaler, scaler.inputWidth == next.internalSize.x, scaler.inputHeight == next.internalSize.y,
           scaler.outputWidth == next.output.x, scaler.outputHeight == next.output.y {
            return .init(decision: next, scaler: scaler)
        }
        // The recommendation is a headroom hint, not available RAM or a
        // reservation; include old/new overlap and leave actual target
        // admission to the owning renderer. Zero/invalid advice denies scaling.
        let headroom = UInt64(next.output.x * next.output.y) * 32
        guard limit > used, limit - used >= headroom else {
            abandon(underPressure: true, width: output.width, height: output.height, atUptime: now)
            return decision.map { .init(decision: $0, scaler: nil) }
        }
        do {
            let replacement = try HDRSpatialUpscalePass(device: device, inputWidth: next.internalSize.x,
                inputHeight: next.internalSize.y, outputWidth: next.output.x, outputHeight: next.output.y,
                maximumOutputBytes: 64 << 20)
            scaler = replacement
            return .init(decision: next, scaler: replacement)
        } catch {
            abandon(underPressure: pressure, width: output.width, height: output.height, atUptime: now)
            return decision.map { .init(decision: $0, scaler: nil) }
        }
    }

    /// Camera cuts or explicit owner resets discard feedback only after the
    /// serial command has retired. The next selection starts native.
    @discardableResult
    public func reset() -> Bool {
        guard isReady else { return false }
        previous = nil; scaler = nil; decision = nil; lastGPUTimeMS = nil
        policy.reset()
        return true
    }

    /// Failed unsubmitted work is abandoned by the caller. Do not discard an
    /// in-flight command; wait for its completion before invoking this method.
    public func abandon(underPressure: Bool = false) {
        guard isReady else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        if let decision { abandon(underPressure: underPressure, width: decision.output.x,
                                  height: decision.output.y, atUptime: now) }
        else { previous = nil; scaler = nil; policy.rejectReconstruction(underPressure: underPressure) }
    }

    private func abandon(underPressure: Bool, width: Int, height: Int, atUptime now: Double) {
        previous = nil; scaler = nil
        policy.rejectReconstruction(underPressure: underPressure)
        decision = policy.select(width: width, height: height, feedback: nil, underPressure: underPressure,
                                 allowRecovery: false, atUptime: now)
    }
}
