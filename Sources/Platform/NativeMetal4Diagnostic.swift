import Foundation
import Metal

/// A one-shot, opt-in Metal 4 smoke diagnostic. Passing this check is not platform qualification.
public enum NativeMetal4Diagnostic {
    public enum Status: String, Encodable, Sendable {
        case unavailable
        case unsupported
        case failed
        case passed
    }

    public enum CheckStatus: String, Encodable, Sendable {
        case notChecked = "not_checked"
        case available
        case unavailable
        case supported
        case unsupported
        case passed
        case failed
        case timedOut = "timed_out"
    }

    public struct Report: Encodable, Sendable {
        public let schemaVersion = 1
        public let backend = "metal4"
        public let status: Status
        public let scope = "one_shot_4kib_fill"
        public let qualification = "not_qualified"
        public let completionTimeoutMilliseconds = NativeMetal4Diagnostic.completionTimeoutMilliseconds
        public let osAPI: CheckStatus
        public let device: CheckStatus
        public let metal4Family: CheckStatus
        public let commandQueue: CheckStatus
        public let explicitResidency: CheckStatus
        public let sharedEventCompletion: CheckStatus
        public let gpuReadback: CheckStatus
        public let matchedByteCount: Int?
        public let failureCode: String?

        fileprivate init(status: Status,
                         osAPI: CheckStatus,
                         device: CheckStatus = .notChecked,
                         metal4Family: CheckStatus = .notChecked,
                         commandQueue: CheckStatus = .notChecked,
                         explicitResidency: CheckStatus = .notChecked,
                         sharedEventCompletion: CheckStatus = .notChecked,
                         gpuReadback: CheckStatus = .notChecked,
                         matchedByteCount: Int? = nil,
                         failureCode: String? = nil) {
            self.status = status
            self.osAPI = osAPI
            self.device = device
            self.metal4Family = metal4Family
            self.commandQueue = commandQueue
            self.explicitResidency = explicitResidency
            self.sharedEventCompletion = sharedEventCompletion
            self.gpuReadback = gpuReadback
            self.matchedByteCount = matchedByteCount
            self.failureCode = failureCode
        }
    }

    /// Maximum CPU wait after signaling GPU work, excluding device/resource setup time.
    public static let completionTimeoutMilliseconds: UInt64 = 3_000
    public static let bufferByteCount = 4_096

    /// Runs only when explicitly requested by a caller. The default device is queried at call time.
    public static func run(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) -> Report {
        let deviceStatus: CheckStatus = device == nil ? .unavailable : .available
        guard #available(macOS 26.0, *) else {
            return Report(status: .unavailable, osAPI: .unavailable, device: deviceStatus)
        }
        return runOnMetal4OS(device: device)
    }

    @available(macOS 26.0, *)
    private static func runOnMetal4OS(device: (any MTLDevice)?) -> Report {
        guard let device else {
            return Report(status: .unavailable, osAPI: .available, device: .unavailable)
        }
        guard device.supportsFamily(.metal4) else {
            return Report(status: .unsupported, osAPI: .available, device: .available,
                          metal4Family: .unsupported)
        }
        guard let queue = device.makeMTL4CommandQueue() else {
            return Report(status: .unavailable, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .unavailable,
                          failureCode: "metal4_queue_unavailable")
        }

        guard let allocator = device.makeCommandAllocator() else {
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          failureCode: "command_allocator_unavailable")
        }
        guard let commandBuffer = device.makeCommandBuffer() else {
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          failureCode: "command_buffer_unavailable")
        }
        guard let event = device.makeSharedEvent() else {
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          sharedEventCompletion: .failed,
                          failureCode: "shared_event_unavailable")
        }
        guard let buffer = device.makeBuffer(length: bufferByteCount, options: .storageModeShared) else {
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          failureCode: "buffer_unavailable")
        }

        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.initialCapacity = 1
        let residency: any MTLResidencySet
        do {
            residency = try device.makeResidencySet(descriptor: residencyDescriptor)
        } catch {
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          explicitResidency: .failed,
                          failureCode: "residency_set_creation_failed")
        }

        buffer.contents().initializeMemory(as: UInt8.self, repeating: 0, count: bufferByteCount)
        residency.addAllocation(buffer)
        residency.commit()

        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            commandBuffer.endCommandBuffer()
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          explicitResidency: .available,
                          failureCode: "compute_encoder_unavailable")
        }
        encoder.fill(buffer: buffer, range: 0..<bufferByteCount, value: 0xA5)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()

        // Keep every MTL4 resource alive through completion; MTL4 command buffers don’t retain them.
        queue.commit([commandBuffer])
        queue.signalEvent(event, value: 1)
        guard event.wait(untilSignaledValue: 1, timeoutMS: completionTimeoutMilliseconds) else {
            retainResourcesUntilCompletion(queue: queue, commandBuffer: commandBuffer,
                                           allocator: allocator, residency: residency, event: event,
                                           buffer: buffer, encoder: encoder)
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          explicitResidency: .available, sharedEventCompletion: .timedOut,
                          failureCode: "completion_timeout")
        }

        let bytes = buffer.contents().assumingMemoryBound(to: UInt8.self)
        let matchedByteCount = (0..<bufferByteCount).reduce(into: 0) { count, index in
            if bytes[index] == 0xA5 { count += 1 }
        }
        guard matchedByteCount == bufferByteCount else {
            return Report(status: .failed, osAPI: .available, device: .available,
                          metal4Family: .supported, commandQueue: .available,
                          explicitResidency: .available, sharedEventCompletion: .passed,
                          gpuReadback: .failed, matchedByteCount: matchedByteCount,
                          failureCode: "gpu_readback_mismatch")
        }

        return Report(status: .passed, osAPI: .available, device: .available,
                      metal4Family: .supported, commandQueue: .available,
                      explicitResidency: .passed, sharedEventCompletion: .passed,
                      gpuReadback: .passed, matchedByteCount: matchedByteCount)
    }

    @available(macOS 26.0, *)
    private static func retainResourcesUntilCompletion(queue: any MTL4CommandQueue,
                                                       commandBuffer: any MTL4CommandBuffer,
                                                       allocator: any MTL4CommandAllocator,
                                                       residency: any MTLResidencySet,
                                                       event: any MTLSharedEvent,
                                                       buffer: any MTLBuffer,
                                                       encoder: any MTL4ComputeCommandEncoder) {
        let listener = MTLSharedEventListener()
        event.notify(listener, atValue: 1) {
            [queue, commandBuffer, allocator, residency, event, buffer, encoder, listener] _, _ in
            withExtendedLifetime((queue, commandBuffer, allocator, residency, event, buffer, encoder, listener)) {}
        }
    }
}
