import AegisMetal
import Foundation
import Metal

// Main-actor callers sample around the presentation capture. Keep only the
// aggregates and query OS counters at most once per second during submission.
struct PresentationResourceSamples {
    struct Reading {
        let processBytes: UInt64?
        let metalBytes: Int
        let thermalState: ProcessInfo.ThermalState

        init(processBytes: UInt64?, metalBytes: Int, thermalState: ProcessInfo.ThermalState) {
            self.processBytes = processBytes
            self.metalBytes = metalBytes
            self.thermalState = thermalState
        }

        init(device: any MTLDevice) {
            let memory = MetalMemorySample(device: device)
            self.init(processBytes: memory.processPhysicalFootprintBytes,
                      metalBytes: memory.metalAllocatedBytes,
                      thermalState: ProcessInfo.processInfo.thermalState)
        }
    }

    private var lastSampleTime: Double?
    private(set) var count = 0
    private(set) var missingProcessReadings = 0
    private(set) var peakProcessBytes: UInt64?
    private(set) var peakMetalBytes: Int?
    private(set) var initialThermalState: ProcessInfo.ThermalState?
    private(set) var latestThermalState: ProcessInfo.ThermalState?
    private(set) var highestThermalState: ProcessInfo.ThermalState?

    mutating func record(at time: Double, final: Bool = false, read: () -> Reading) {
        guard time.isFinite else { return }
        if let lastSampleTime {
            guard time >= lastSampleTime, final || time - lastSampleTime >= 1 else { return }
        }

        let reading = read()
        lastSampleTime = time
        count += 1
        if let processBytes = reading.processBytes {
            peakProcessBytes = max(peakProcessBytes ?? 0, processBytes)
        } else {
            missingProcessReadings += 1
        }
        peakMetalBytes = max(peakMetalBytes ?? 0, reading.metalBytes)
        if initialThermalState == nil { initialThermalState = reading.thermalState }
        latestThermalState = reading.thermalState
        if highestThermalState.map({ reading.thermalState.rawValue > $0.rawValue }) ?? true {
            highestThermalState = reading.thermalState
        }
    }

    var description: String {
        func label(_ state: ProcessInfo.ThermalState?) -> String {
            guard let state else { return "unavailable" }
            switch state {
            case .nominal: return "nominal"
            case .fair: return "fair"
            case .serious: return "serious"
            case .critical: return "critical"
            @unknown default: return "unknown"
            }
        }
        let process = peakProcessBytes.map { String($0) } ?? "unavailable"
        let metal = peakMetalBytes.map { String($0) } ?? "unavailable"
        return """
        Presentation resource samples: \(count), \(missingProcessReadings) missing process footprint readings.
        Highest sampled process physical footprint (bytes): \(process)
        Highest sampled Metal device allocation (bytes): \(metal)
        Sampled thermal state: start \(label(initialThermalState)), highest \(label(highestThermalState)), finish \(label(latestThermalState)).
        """
    }
}
