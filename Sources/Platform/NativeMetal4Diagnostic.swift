import AegisMetal4Support
import Foundation
import Metal

/// A one-shot, opt-in Metal 4 smoke diagnostic. Passing this check is not platform qualification.
public enum NativeMetal4Diagnostic {
    public enum Status: String, Codable, Sendable {
        case unavailable
        case unsupported
        case failed
        case passed
    }

    public enum CheckStatus: String, Codable, Sendable {
        case notChecked = "not_checked"
        case available
        case unavailable
        case supported
        case unsupported
        case passed
        case failed
        case timedOut = "timed_out"
    }

    public struct Report: Codable, Sendable {
        public let schemaVersion: Int
        public let backend: String
        public let status: Status
        public let scope: String
        public let qualification: String
        public let completionTimeoutMilliseconds: UInt64
        public let sdkAPI: CheckStatus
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
                         sdkAPI: CheckStatus,
                         osAPI: CheckStatus,
                         device: CheckStatus = .notChecked,
                         metal4Family: CheckStatus = .notChecked,
                         commandQueue: CheckStatus = .notChecked,
                         explicitResidency: CheckStatus = .notChecked,
                         sharedEventCompletion: CheckStatus = .notChecked,
                         gpuReadback: CheckStatus = .notChecked,
                         matchedByteCount: Int? = nil,
                         failureCode: String? = nil) {
            self.schemaVersion = 1
            self.backend = "metal4"
            self.status = status
            self.scope = "one_shot_4kib_fill"
            self.qualification = "not_qualified"
            self.completionTimeoutMilliseconds = 3_000
            self.sdkAPI = sdkAPI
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
        let payload = AegisMetal4DiagnosticRun(device)
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let report = try? JSONDecoder().decode(Report.self, from: data) else {
            return Report(status: .failed, sdkAPI: .notChecked, osAPI: .notChecked,
                          failureCode: "invalid_diagnostic_result")
        }
        return report
    }
}
