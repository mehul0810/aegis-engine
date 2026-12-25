import Dispatch
import Foundation
import Metal

/// Fixed-mode direct SDR only. The submission thread never waits for a slot or a digest.
/// Admission keeps the existing frame limit, with at most one digest per accepted frame.
final class NativeReplayPixelStream: @unchecked Sendable {
    typealias Frame = NativeFrameDiagnosticCollector.FrameIdentity
    struct Ticket: Equatable, Sendable {
        fileprivate let slot: Int
        fileprivate let frame: Frame
    }

    private enum Phase: Equatable {
        case free, encoded(Ticket), hashing(Ticket)
    }

    private struct Slot {
        var buffer: NativeReplayReadback?
        var phase = Phase.free
    }

    private let width: Int
    private let height: Int
    private let maximumRequests: Int
    private let selection: NativeFrameDiagnosticCaptureSession.ReplaySample?
    private var selected: (frame: Frame, rgba: Data)?
    private let lock = NSLock()
    private let pending = DispatchGroup()
    private let worker = DispatchQueue(label: "aegis.replay.pixels", qos: .utility, autoreleaseFrequency: .workItem)
    private var slots = Array(repeating: Slot(), count: NativeFrameSubmissions.capacity)
    private var samples: [NativeFrameDiagnosticCollector.FixedPixelSample] = []
    private var lastFrame: Frame?
    private var requested = 0
    private var capacityMisses = 0
    private var peakPending = 0
    private var invalid = false
    private var closed = false

    init(width: Int, height: Int, maximumRequests: Int, sample: NativeFrameDiagnosticCaptureSession.ReplaySample?) {
        selection = sample
        self.width = width
        self.height = height
        self.maximumRequests = maximumRequests
        samples.reserveCapacity(maximumRequests)
    }

    deinit {
        // An interrupted owner may discard a command without ever committing it.
        for slot in slots where slot.phase != .free { pending.leave() }
    }

    func stage(frame: Frame, output: any MTLTexture, command: any MTLCommandBuffer) -> Ticket? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return nil }
        requested += 1
        guard requested <= maximumRequests, frame.frameID == UInt64(requested),
              frame.routeFrameID > (lastFrame?.routeFrameID ?? 0),
              output.width == width, output.height == height else {
            invalid = true
            return nil
        }
        lastFrame = frame
        guard let index = slots.firstIndex(where: { $0.phase == .free }) else {
            capacityMisses += 1
            return nil
        }
        if slots[index].buffer == nil {
            slots[index].buffer = NativeReplayReadback(device: command.device, width: width, height: height)
        }
        guard slots[index].buffer?.encode(output: output, command: command) == true else { return nil }
        let ticket = Ticket(slot: index, frame: frame)
        slots[index].phase = .encoded(ticket)
        peakPending = max(peakPending, slots.lazy.filter { $0.phase != .free }.count)
        pending.enter()
        return ticket
    }

    /// Only the GPU bridge for this exact command can authorize reading its staging bytes.
    /// The slot remains occupied during hashing, including any time queued behind another hash.
    func complete(_ ticket: Ticket, for frame: Frame, outcome: NativeFrameDiagnosticMetalBridge.GPUOutcome) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        guard slots[ticket.slot].phase == .encoded(ticket) else {
            invalid = true
            return
        }
        guard ticket.frame == frame, outcome == .recorded, let buffer = slots[ticket.slot].buffer else {
            slots[ticket.slot].phase = .free
            pending.leave()
            return
        }
        slots[ticket.slot].phase = .hashing(ticket)
        worker.async { [self] in
            let sample = buffer.pixels(for: ticket.frame)
            let matches = selection?.frameID == ticket.frame.frameID && selection?.routeFrameID == ticket.frame.routeFrameID
            let rgba = matches ? buffer.copyConvertedRGBA() : nil
            lock.withLock {
                guard !closed, slots[ticket.slot].phase == .hashing(ticket) else { return }
                if let rgba { selected = (ticket.frame, rgba) }
                samples.append(sample)
                slots[ticket.slot].phase = .free
                pending.leave()
            }
        }
    }

    func waitForPending(until deadline: DispatchTime) -> Bool {
        pending.wait(timeout: deadline) == .success
    }

    /// Stream-owned bytes only. A command or a running hash can outlive a timed-out stream.
    var retainedStagingBytes: Int {
        lock.withLock { slots.reduce(0) { $0 + ($1.buffer?.byteCount ?? 0) } }
    }

    /// The session has closed admission. Join off the render path so even a GPU callback
    /// delivered before commit returned must match a settled CPU interval and GPU record.
    func finish(collector: NativeFrameDiagnosticCollector, by deadline: DispatchTime)
        -> NativeFrameDiagnosticCaptureSession.PixelWindow {
        let drained = waitForPending(until: deadline)
        lock.lock()
        closed = true
        let unfinished = slots.lazy.filter { $0.phase != .free }.count
        let allocated = slots.compactMap { $0.buffer?.byteCount }
        for _ in 0..<unfinished { pending.leave() }
        slots.removeAll()
        let image = selected
        selected = nil
        let completed = samples
        samples.removeAll()
        lock.unlock()

        var attached = 0
        var pair: NativeFrameDiagnosticCaptureSession.VisualSample?
        for sample in completed {
            guard collector.recordFixedPixelPair(internalSample: sample, outputSample: sample) else { continue }
            attached += 1
            // Direct SDR has one surface. Encode it once, after the collector
            // accepts the CPU and GPU record for this exact submission.
            if drained, let image, image.frame == sample.frame,
               let encoded = NativeFrameDiagnosticCaptureSession.SnapshotSamples.encodeRGBA(
                    image.rgba, width: width, height: height, { DispatchTime.now() < deadline }),
               encoded.hash == sample.sha256, DispatchTime.now() < deadline {
                pair = .init(id: "fixed-\(sample.frame.frameID)", internalPNG: encoded.png, outputPNG: encoded.png)
            }
        }
        let complete = drained && !invalid && requested > 0 && attached == requested
            && (selection == nil || pair != nil)
        return .init(sample: pair, requested: requested, attached: attached, capacityMisses: capacityMisses,
                     peakPending: peakPending, unfinished: unfinished, bufferCount: allocated.count,
                     stagingBytes: allocated.reduce(0, +), valid: complete)
    }
}
