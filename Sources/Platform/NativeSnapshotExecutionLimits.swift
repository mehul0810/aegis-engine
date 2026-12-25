import AegisCore
import Foundation

/// Optional game-owned limits for one generic native snapshot host session.
/// The existing EngineConfiguration still owns simulation and resource-count
/// policy; these limits cover its executor and native frame admission only.
public struct NativeSnapshotExecutionLimits: Equatable, Sendable {
    public static var maximumFrameLimit: Int { NativeFrameSubmissions.capacity }
    public let jobs: EngineJobSystemConfiguration
    public let maximumFramesInFlight: Int

    /// Reject invalid/excessive frame counts and worker counts incompatible
    /// with this host before creating a window or renderer. The native host
    /// checks the processor count again at runtime construction.
    public init?(jobs: EngineJobSystemConfiguration, maximumFramesInFlight: Int) {
        guard (1...Self.maximumFrameLimit).contains(maximumFramesInFlight),
              jobs.maximumConcurrentJobs <= ProcessInfo.processInfo.activeProcessorCount else { return nil }
        self.jobs = jobs
        self.maximumFramesInFlight = maximumFramesInFlight
    }
}
