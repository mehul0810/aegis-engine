import Metal

/// A physical device snapshot for diagnostics. Neither value is a guarantee of free memory.
public struct RenderDeviceProfile: Equatable, Sendable {
    public let name: String
    public let maximumBufferBytes: Int
    public let recommendedWorkingSetBytes: UInt64

    public init(device: any MTLDevice) {
        name = device.name
        maximumBufferBytes = device.maxBufferLength
        recommendedWorkingSetBytes = device.recommendedMaxWorkingSetSize
    }
}

/// Checked logical size for the lab's two 32-bit render targets, optional HDR target and readback.
/// Driver padding and other GPU allocations are outside this estimate.
public struct OffscreenFramePlan: Equatable, Sendable {
    public let readbackStride: Int
    public let readbackBytes: Int
    public let estimatedTotalBytes: Int

    public init?(width: Int, height: Int, maximumBufferBytes: Int, budgetBytes: Int, hdr: Bool = false) {
        guard width > 0, height > 0, maximumBufferBytes > 0, budgetBytes > 0 else { return nil }
        let (row, overflowRow) = width.multipliedReportingOverflow(by: 4)
        let (padded, overflowPad) = row.addingReportingOverflow(255)
        guard !overflowRow, !overflowPad else { return nil }
        let stride = padded & ~255
        let (readback, overflowReadback) = stride.multipliedReportingOverflow(by: height)
        let (targetRows, overflowTargetRows) = row.multipliedReportingOverflow(by: height)
        let (targets, overflowTargets) = targetRows.multipliedReportingOverflow(by: hdr ? 4 : 2)
        let (total, overflowTotal) = readback.addingReportingOverflow(targets)
        guard !overflowReadback, !overflowTargetRows, !overflowTargets, !overflowTotal,
              readback <= maximumBufferBytes, total <= budgetBytes else { return nil }
        readbackStride = stride
        readbackBytes = readback
        estimatedTotalBytes = total
    }
}
