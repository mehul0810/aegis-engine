import AegisCore
import Foundation
import MetalKit
import QuartzCore

/// A scheduling request only. This never changes simulation steps, image quality or backend.
public enum NativeFrameCadence: Sendable {
    case fixed(NativeStreetFrameRate)
    case adaptive(maximum: NativeStreetFrameRate)
}

/// A bounded, point-in-time scheduling decision. No GPU or display name is a selector.
public struct NativeCadenceLimits: Encodable, Equatable, Sendable {
    public enum Reason: String, Encodable, Sendable {
        case display, missingTelemetry, thermal, lowPower, memory
    }

    public let maximumRequestedFPS: Int
    public let reason: Reason

    init(device: QualityProfileAdvisor.Device?, lowPower: Bool, processBytes: UInt64?, metalBytes: UInt64?) {
        guard let device, let processBytes, let metalBytes, device.supportsFrameRate(30) else {
            maximumRequestedFPS = 30
            reason = .missingTelemetry
            return
        }
        if device.thermal == .serious || device.thermal == .critical {
            maximumRequestedFPS = 30
            reason = .thermal
        } else if lowPower {
            maximumRequestedFPS = 30
            reason = .lowPower
        } else if processBytes >= device.physicalBudgetBytes || metalBytes >= device.gpuBudgetBytes {
            maximumRequestedFPS = 30
            reason = .memory
        } else {
            // Unknown variable refresh permits the baseline request, never a 120 Hz promotion.
            let high = device.activeRefreshHz != nil && device.supportsFrameRate(120)
            maximumRequestedFPS = high && device.thermal == .nominal ? 120 : device.supportsFrameRate(60) ? 60 : 30
            reason = high && device.thermal == .fair ? .thermal : .display
        }
    }
}

/// GPU completions can arrive off the main thread and outlive a resize or screen change.
/// A new window replaces the entire counter object, so late callbacks cannot affect it.
final class NativeCadenceWindow: @unchecked Sendable {
    enum Load { case insufficient, high, steady, spare }
    private let lock = NSLock()
    private let budget: Double
    private var count = 0
    private var over = 0
    private var spare = 0
    private var invalid = false
    private var lastPresentation: Double?
    private var presentations = 0
    private var late = 0

    init(fps: Int) { budget = 1 / Double(fps) }

    func record(cpu: Double, gpuStart: Double, gpuEnd: Double) {
        lock.withLock {
            guard count < 512 else { return }
            guard cpu.isFinite, cpu >= 0, gpuStart.isFinite, gpuStart > 0,
                  gpuEnd.isFinite, gpuEnd > gpuStart else {
                invalid = true
                return
            }
            // CPU encoding and GPU work may overlap. Do not sum them.
            let duration = max(cpu, gpuEnd - gpuStart)
            count += 1
            if duration > budget { over += 1 }
            if duration <= budget * 0.4 { spare += 1 }
        }
    }

    func presented(at time: Double) {
        lock.withLock {
            guard presentations < 512 else { return }
            guard time.isFinite, time > 0, time > (lastPresentation ?? 0) else {
                invalid = true
                return
            }
            if let previous = lastPresentation, time - previous > budget * 1.25 { late += 1 }
            lastPresentation = time
            presentations += 1
        }
    }

    func load(elapsed: Double) -> Load {
        lock.withLock {
            guard count >= 8, presentations >= 8, count * 5 >= presentations * 4, !invalid else { return .insufficient }
            // Missing draws and dropped presentations must also prevent promotion.
            if presentations * 5 < count * 4 ||
                Double(presentations) * budget < elapsed * 0.8 || late * 10 >= presentations - 1 { return .high }
            if over * 10 >= count { return .high }
            return spare * 20 >= count * 19 ? .spare : .steady
        }
    }
}

/// One controller per interactive view. Fixed captures skip both sampling and adaptation.
@MainActor
final class NativeCadenceController {
    private let maximum: Int
    private var began: Double?
    private var busy = 0
    private var spare = 0
    private(set) var requestedFPS: Int
    private(set) var window: NativeCadenceWindow?

    init(maximum: NativeStreetFrameRate) {
        self.maximum = maximum.rawValue
        requestedFPS = min(maximum.rawValue, 60)
    }

    func invalidate() {
        // Old 120 Hz headroom is not evidence for a new display/lifecycle.
        requestedFPS = min(requestedFPS, 60)
        began = nil
        window = nil
        busy = 0
        spare = 0
    }

    // Discard in-flight samples without polling all hardware facts on every resize tick.
    func drawableResized() {
        // Immediately drop a promoted request, but retain the one-second
        // poll boundary so drag-resizes do not query hardware each draw.
        requestedFPS = min(requestedFPS, 60)
        window = nil
        busy = 0
        spare = 0
    }

    @discardableResult
    func update(at now: Double, limits: () -> NativeCadenceLimits) -> Int {
        guard now.isFinite else { return requestedFPS }
        if let began, now >= began, now - began < 1 { return requestedFPS }
        let ceiling = min(maximum, limits().maximumRequestedFPS)
        let current = requestedFPS
        if let began, now >= began, now - began <= 2, let window {
            let load = window.load(elapsed: now - began)
            busy = load == .high || load == .insufficient ? busy + 1 : 0
            spare = load == .spare && current < ceiling ? spare + 1 : 0
            if busy == 2 {
                requestedFPS = max(30, current / 2)
                busy = 0
            } else if spare == 4 {
                requestedFPS = min(ceiling, current * 2)
                spare = 0
            }
        } else {
            // A different screen, drawable or long pause needs fresh headroom measurements.
            requestedFPS = min(current, 60)
            busy = 0
            spare = 0
        }
        requestedFPS = min(requestedFPS, ceiling)
        if current != requestedFPS {
            busy = 0
            spare = 0
        }
        began = now
        window = NativeCadenceWindow(fps: requestedFPS)
        return requestedFPS
    }

    func apply(to view: MTKView) {
        let fps = update(at: CACurrentMediaTime()) {
            let report = NativeHardwareReport(device: view.device, screen: view.window?.screen)
            return report.cadenceLimits(device: view.device)
        }
        if view.preferredFramesPerSecond != fps { view.preferredFramesPerSecond = fps }
    }
}

extension NativeFrameCadence {
    var initialRequest: NativeStreetFrameRate {
        switch self {
        case .fixed(let rate): return rate
        case .adaptive(let maximum): return maximum == .thirty ? .thirty : .sixty
        }
    }

    @MainActor func controller() -> NativeCadenceController? {
        guard case .adaptive(let maximum) = self else { return nil }
        return NativeCadenceController(maximum: maximum)
    }
}
