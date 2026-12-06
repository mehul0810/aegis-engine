import AegisMetal4Support
import Foundation
import Metal

/// Holds an exact device object alive so a bound diagnostic cannot be confused with a later object
/// that happens to reuse the same address.
final class NativeMetalDeviceIdentity: @unchecked Sendable {
    private let object: AnyObject

    init(device: any MTLDevice) {
        object = device as AnyObject
    }

    init(object: AnyObject) {
        self.object = object
    }

    func matches(_ other: NativeMetalDeviceIdentity) -> Bool {
        object === other.object
    }
}

/// Serializes diagnostics and keeps a timed-out submission's slot until GPU completion.
final class NativeMetal4DiagnosticAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var isOccupied = false

    func acquire() -> Permit? {
        lock.lock()
        guard !isOccupied else {
            lock.unlock()
            return nil
        }
        isOccupied = true
        lock.unlock()
        return Permit(admission: self)
    }

    private func release() {
        lock.lock()
        isOccupied = false
        lock.unlock()
    }

    final class Permit: @unchecked Sendable {
        private let admission: NativeMetal4DiagnosticAdmission
        private let lock = NSLock()
        private var isReleased = false

        fileprivate init(admission: NativeMetal4DiagnosticAdmission) {
            self.admission = admission
        }

        func release() {
            lock.lock()
            guard !isReleased else {
                lock.unlock()
                return
            }
            isReleased = true
            lock.unlock()
            admission.release()
        }

        deinit {
            release()
        }
    }
}

/// A one-shot, opt-in Metal 4 smoke diagnostic. Passing this check is not platform qualification.
public enum NativeMetal4Diagnostic {
    private static let admission = NativeMetal4DiagnosticAdmission()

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

    /// A live diagnostic bound to the exact MTLDevice instance that produced it.
    /// This wrapper is deliberately not Codable: persisted diagnostic JSON cannot authorize a device path.
    public struct DeviceBoundReport: Sendable {
        public let report: Report
        let deviceIdentity: NativeMetalDeviceIdentity?

        init(report: Report, deviceIdentity: NativeMetalDeviceIdentity?) {
            self.report = report
            self.deviceIdentity = deviceIdentity
        }

        func matches(deviceIdentity: NativeMetalDeviceIdentity?) -> Bool {
            guard let boundIdentity = self.deviceIdentity, let deviceIdentity else { return false }
            return boundIdentity.matches(deviceIdentity)
        }
    }

    /// Maximum CPU wait after signaling GPU work, excluding device/resource setup time.
    public static let completionTimeoutMilliseconds: UInt64 = 3_000
    public static let bufferByteCount = 4_096

    /// Runs only when explicitly requested by a caller. The default device is queried at call time.
    public static func run(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) -> Report {
        run(device: device, admission: admission)
    }

    /// Runs the opt-in diagnostic and binds its result to the same live device handle.
    /// Only this bound value may contribute diagnostic facts to a hardware report.
    public static func runBound(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) -> DeviceBoundReport {
        let report = run(device: device)
        let identity = device.map { NativeMetalDeviceIdentity(device: $0) }
        return DeviceBoundReport(report: report, deviceIdentity: identity)
    }

    static func run(device: (any MTLDevice)?, admission: NativeMetal4DiagnosticAdmission) -> Report {
        guard let permit = admission.acquire() else {
            return Report(status: .unavailable, sdkAPI: .notChecked, osAPI: .notChecked,
                          failureCode: "diagnostic_in_flight")
        }

        let payload = AegisMetal4DiagnosticRun(device, completionHandler: {
            permit.release()
        })
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let report = try? JSONDecoder().decode(Report.self, from: data) else {
            return Report(status: .failed, sdkAPI: .notChecked, osAPI: .notChecked,
                          failureCode: "invalid_diagnostic_result")
        }
        return report
    }
}
