import Metal

/// Optional display resolve using two cached ToneMapPass pipelines. A caller
/// owns the drawable, actual layer configuration, generation and fresh
/// display observation. Existing SDR default paths remain independent.
public final class AdaptiveDisplayResolve {
    public enum OutputColor: Equatable, Sendable { case sRGB, extendedLinearSRGB }

    public struct Observation: Sendable {
        /// Advance on display/layer replacement or color configuration change.
        public let generation: UInt64
        public let availableHeadroom: Float?
        /// True only if a matching extended-linear output layer is confirmed.
        public let extendedLayerConfirmed: Bool
        public init(generation: UInt64, availableHeadroom: Float?, extendedLayerConfirmed: Bool) {
            self.generation = generation
            self.availableHeadroom = availableHeadroom
            self.extendedLayerConfirmed = extendedLayerConfirmed
        }
    }

    public struct Plan: Equatable, Sendable {
        public let generation: UInt64
        public let width: Int
        public let height: Int
        public let target: ToneMapPass.DisplayTarget
        public let color: OutputColor
        /// Logical attachment bytes; caller owns actual residency.
        public let logicalOutputBytes: Int
    }

    private let queue: any MTLCommandQueue
    private let sdr: ToneMapPass
    private let extended: ToneMapPass?

    public init(queue: any MTLCommandQueue, allowsExtended: Bool) throws {
        self.queue = queue
        let initial = ToneMapPass.Exposure(stops: 0)!
        // Use the existing display resolve curve at SDR headroom. This is
        // the opt-in display route, not a change to the normal PBR resolve.
        sdr = try ToneMapPass(device: queue.device, display: .sRGB, exposure: initial)
        if allowsExtended, let target = ToneMapPass.DisplayTarget(extendedLinearHeadroom: 8) {
            extended = try? ToneMapPass(device: queue.device, display: target, exposure: initial)
        } else {
            extended = nil
        }
    }

    /// No allocation or pipeline compilation on a changing display. Select
    /// SDR on missing/unusable headroom, mismatched layer, unsupported pipeline
    /// or insufficient HDR attachment budget. If even SDR cannot fit, refuse.
    public func plan(observation: Observation, width: Int, height: Int, maximumOutputBytes: Int) -> Plan? {
        guard observation.generation != 0, (1...4096).contains(width), (1...4096).contains(height),
              maximumOutputBytes >= width * height * 4 else { return nil }
        let target = ToneMapPass.DisplayTarget.select(availableHeadroom:
            observation.extendedLayerConfirmed && extended != nil && maximumOutputBytes >= width * height * 8
                ? observation.availableHeadroom : nil)
        let isExtended = target.format == ToneMapPass.sceneFormat
        return Plan(generation: observation.generation, width: width, height: height, target: target,
            color: isExtended ? .extendedLinearSRGB : .sRGB,
            logicalOutputBytes: width * height * (isExtended ? 8 : 4))
    }

    /// Revalidate against the current observation immediately before encoding;
    /// a stale format/headroom/generation must not reinterpret an old drawable.
    /// Acquire the new target or fall back on a subsequent caller-owned frame.
    public func encode(source: any MTLTexture, output: any MTLTexture,
                       command: any MTLCommandBuffer, exposure: ToneMapPass.Exposure,
                       prepared: Plan, current: Observation, maximumOutputBytes: Int) -> Bool {
        guard command.commandQueue === queue, command.retainedReferences, command.status == .notEnqueued,
              plan(observation: current, width: prepared.width, height: prepared.height,
                   maximumOutputBytes: maximumOutputBytes) == prepared,
              output.width == prepared.width, output.height == prepared.height,
              output.pixelFormat == prepared.target.format, output.allocatedSize <= maximumOutputBytes,
              output.hazardTrackingMode != .untracked, source.hazardTrackingMode != .untracked
        else { return false }
        if prepared.color == .extendedLinearSRGB {
            return extended?.encodeDisplay(source: source, output: output, command: command,
                exposure: exposure, target: prepared.target) ?? false
        }
        return sdr.encodeDisplay(source: source, output: output, command: command,
                                 exposure: exposure, target: prepared.target)
    }
}
