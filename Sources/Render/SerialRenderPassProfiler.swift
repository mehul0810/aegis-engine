import Foundation
import Metal

/// Measures existing render stages on devices that support Metal stage boundary timestamps.
/// Use on one thread for a serial offscreen run. Read each completed command before reusing
/// the profiler. Attach only to fresh descriptors immediately before creating their encoders.
public final class SerialRenderPassProfiler {
    public enum Failure: Error {
        case unsupported, invalidCapacity, invalidCommand, invalidReadback
    }

    public struct Timing: Equatable, Sendable {
        public let vertexMilliseconds: Double?
        public let fragmentMilliseconds: Double?
    }

    public static let maximumPasses = 16
    private let descriptor: MTLCounterSampleBufferDescriptor
    private var buffer: any MTLCounterSampleBuffer
    private let capacity: Int
    private var command: (any MTLCommandBuffer)?
    private var start: (cpu: UInt64, gpu: UInt64)?
    private var passCount = 0

    public init(device: any MTLDevice, maximumPasses: Int) throws {
        guard (1...Self.maximumPasses).contains(maximumPasses) else { throw Failure.invalidCapacity }
        guard device.supportsCounterSampling(.atStageBoundary),
              let timestamps = device.counterSets?.first(where: {
                  $0.name == MTLCommonCounterSet.timestamp.rawValue
                      && $0.counters.contains { $0.name == MTLCommonCounter.timestamp.rawValue }
              }) else { throw Failure.unsupported }
        let descriptor = MTLCounterSampleBufferDescriptor()
        descriptor.counterSet = timestamps
        descriptor.label = "AEGIS serial render pass timestamps"
        descriptor.storageMode = .shared
        descriptor.sampleCount = maximumPasses * 4
        self.descriptor = descriptor
        buffer = try device.makeCounterSampleBuffer(descriptor: descriptor)
        capacity = maximumPasses
    }

    /// The scheduled scene overload owns one whole capture. Its error path
    /// must never discard a sample that was attached by an earlier call.
    func attachFirstPass(to pass: MTLRenderPassDescriptor, command: any MTLCommandBuffer) -> Bool {
        self.command == nil && attach(to: pass, command: command)
    }

    /// Append a pass in encode order. Returns false without changing the descriptor if
    /// the previous command has not been read, the pass limit was reached, or slot zero is occupied.
    public func attach(to pass: MTLRenderPassDescriptor, command: any MTLCommandBuffer) -> Bool {
        guard command.device === buffer.device, command.status == .notEnqueued,
              command.retainedReferences, passCount < capacity,
              self.command == nil || self.command === command else { return false }
        guard let slot = pass.sampleBufferAttachments[0], slot.sampleBuffer == nil else { return false }
        if self.command == nil {
            self.command = command
            start = buffer.device.sampleTimestamps()
        }

        let index = passCount * 4
        slot.sampleBuffer = buffer
        slot.startOfVertexSampleIndex = index
        slot.endOfVertexSampleIndex = index + 1
        slot.startOfFragmentSampleIndex = index + 2
        slot.endOfFragmentSampleIndex = index + 3
        passCount += 1
        return true
    }

    /// Recover if encoding failed before submission. Use a new sample buffer because
    /// the abandoned command or its descriptors may still reference the old buffer.
    public func discardUnsubmittedCommand() throws {
        guard let command, command.status == .notEnqueued else { throw Failure.invalidCommand }
        buffer = try buffer.device.makeCounterSampleBuffer(descriptor: descriptor)
        clearCommand()
    }

    /// Read the stage durations in encode order after completion. Missing or invalid
    /// individual stages are nil. Stages can overlap and must not be summed as frame time.
    public func readCompletedCommand() throws -> [Timing] {
        guard let command, let start else { throw Failure.invalidCommand }
        let status = command.status
        guard status == .completed || status == .error else { throw Failure.invalidCommand }
        defer { clearCommand() }
        guard status == .completed else { throw Failure.invalidCommand }
        let end = buffer.device.sampleTimestamps()
        let sampleCount = passCount * 4
        let stride = MemoryLayout<MTLCounterResultTimestamp>.stride
        guard end.cpu > start.cpu, end.gpu > start.gpu,
              let data = try buffer.resolveCounterRange(0..<sampleCount),
              data.count == sampleCount * stride else { throw Failure.invalidReadback }
        // The paired CPU clock is in nanoseconds, as documented for sampleTimestamps.
        let millisecondsPerTick = Double(end.cpu - start.cpu) / Double(end.gpu - start.gpu) / 1_000_000
        return data.withUnsafeBytes { raw in
            func duration(_ index: Int) -> Double? {
                let first = raw.loadUnaligned(fromByteOffset: index * stride, as: MTLCounterResultTimestamp.self)
                let last = raw.loadUnaligned(fromByteOffset: (index + 1) * stride, as: MTLCounterResultTimestamp.self)
                guard first.timestamp != 0, first.timestamp >= start.gpu,
                      last.timestamp <= end.gpu, last.timestamp != UInt64.max,
                      last.timestamp >= first.timestamp else { return nil }
                return Double(last.timestamp - first.timestamp) * millisecondsPerTick
            }
            return (0..<passCount).map { pass in
                Timing(vertexMilliseconds: duration(pass * 4), fragmentMilliseconds: duration(pass * 4 + 2))
            }
        }
    }

    private func clearCommand() {
        command = nil
        start = nil
        passCount = 0
    }
}
