import Darwin
import Metal

/// Separate process footprint and device allocation readings. On unified memory
/// these values can overlap. Callers should report them independently.
package struct MetalMemorySample: Encodable {
    package let processPhysicalFootprintBytes: UInt64?
    package let metalAllocatedBytes: Int

    package init(device: any MTLDevice) {
        processPhysicalFootprintBytes = Self.processUsage()?.ri_phys_footprint
        metalAllocatedBytes = device.currentAllocatedSize
    }

    /// The drained RSS baseline is compared with process maximum RSS, not footprint.
    package static func currentResidentBytes() -> UInt64? {
        processUsage()?.ri_resident_size
    }

    private static func processUsage() -> rusage_info_v0? {
        var usage = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V0, $0)
            }
        }
        return status == 0 ? usage : nil
    }
}
